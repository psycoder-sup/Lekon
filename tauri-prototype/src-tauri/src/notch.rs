use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, LogicalPosition, LogicalSize, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder};

/// Matches TodayNotchView: the panel never resizes, so the CSS animation never fights a window resize.
const EXPANDED_WIDTH: f64 = 420.0;
const MAX_LIST_HEIGHT: f64 = 320.0;
/// Matches GlanceView: sheet width, gap to the screen edge, transparent room for the shadow (left and below).
const GLANCE_WIDTH: f64 = 380.0;
const GLANCE_EDGE: f64 = 10.0;
const GLANCE_SHADOW: f64 = 40.0;
/// GlanceView.slideOutDuration plus a little, before the hidden panel leaves the screen.
const GLANCE_ORDER_OUT: Duration = Duration::from_millis(320);

pub struct StartedAt(pub Instant);

/// A rect inside a window, top-left origin, in points.
#[derive(Default, Clone, Copy)]
pub struct Rect {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
}
impl Rect {
    fn contains(&self, x: f64, y: f64) -> bool {
        x >= self.x && x <= self.x + self.w && y >= self.y.min(0.0) && y <= self.y + self.h
    }
}

/// What the notch and Glance share. The pointer tracking reads it; the commands and pages write it.
#[derive(Default)]
pub struct Overlay {
    /// The notch's black shape, as its page last reported it.
    shape: Rect,
    hovering: bool,
    glance_open: bool,
    /// Bumped on every open and close, so a delayed order-out only hides the panel it was meant for.
    glance_generation: u64,
}
pub struct OverlayState(pub Mutex<Overlay>);

fn with_overlay<T>(app: &AppHandle, f: impl FnOnce(&mut Overlay) -> T) -> T {
    let state = app.state::<OverlayState>();
    let mut overlay = state.0.lock().unwrap();
    f(&mut overlay)
}

/// The hardware notch (or a stand-in) on the screen the panel sits on, in points.
#[derive(Clone, Copy, serde::Serialize)]
pub struct Notch {
    width: f64,
    height: f64,
    hardware: bool,
    native: bool,
}
pub struct NotchState(Mutex<Notch>);

/// LEKON_PURE_TAURI=1 skips every AppKit call, so you can feel what Tauri's own window API gets you.
pub fn native() -> bool {
    cfg!(target_os = "macos") && std::env::var("LEKON_PURE_TAURI").ok().as_deref() != Some("1")
}

#[tauri::command]
pub fn notch_geometry(state: tauri::State<NotchState>) -> Notch {
    *state.0.lock().unwrap()
}

#[tauri::command]
pub fn notch_shape(state: tauri::State<OverlayState>, x: f64, y: f64, w: f64, h: f64) {
    state.0.lock().unwrap().shape = Rect { x, y, w, h };
}

/// The pages call this after their first paint, so cold start is measured to pixels, not to process launch.
#[tauri::command]
pub fn notch_ready(started: tauri::State<StartedAt>, label: String) {
    eprintln!("[lekon-tauri] {label} painted {} ms after process start", started.0.elapsed().as_millis());
}

#[tauri::command]
pub fn toggle_glance(app: AppHandle) {
    let open = with_overlay(&app, |overlay| overlay.glance_open);
    set_glance(&app, !open);
}

#[tauri::command]
pub fn close_glance(app: AppHandle) {
    set_glance(&app, false);
}

/// Open: place on the notch's screen, put on screen, then tell the pages so the sheet slides in.
/// Close: tell the pages so it slides out, then take the window off screen once the slide is over.
pub fn set_glance(app: &AppHandle, open: bool) {
    let changed = with_overlay(app, |overlay| {
        (overlay.glance_open != open).then(|| {
            overlay.glance_open = open;
            overlay.glance_generation += 1;
            overlay.glance_generation
        })
    });
    let Some(generation) = changed else { return };
    let (Some(glance), Some(notch)) = (app.get_webview_window("glance"), app.get_webview_window("notch")) else { return };
    if open {
        place_glance(&notch, &glance);
        #[cfg(target_os = "macos")]
        if native() {
            mac::show_glance(app);
        } else {
            let _ = glance.show();
        }
        #[cfg(not(target_os = "macos"))]
        let _ = glance.show();
    }
    let _ = app.emit("glance-open", open);
    if !open {
        let app = app.clone();
        std::thread::spawn(move || {
            std::thread::sleep(GLANCE_ORDER_OUT);
            let still = with_overlay(&app, |overlay| overlay.glance_generation == generation);
            if still {
                let _ = glance.hide();
            }
        });
    }
}

pub fn create(app: &AppHandle) -> Result<(), Box<dyn std::error::Error>> {
    app.manage(OverlayState(Mutex::new(Overlay::default())));
    let notch = overlay_window(app, "notch", "notch.html")?;
    let glance = overlay_window(app, "glance", "glance.html")?;
    let geometry = place(&notch);
    app.manage(NotchState(Mutex::new(geometry)));
    notch.set_ignore_cursor_events(true)?;
    glance.set_ignore_cursor_events(true)?;
    #[cfg(target_os = "macos")]
    if native() {
        mac::make_panels(app)?;
        mac::install_monitors(app.clone());
        return Ok(());
    }
    notch.show()?;
    poll_pointer(app.clone(), notch);
    Ok(())
}

fn overlay_window(app: &AppHandle, label: &str, page: &str) -> tauri::Result<WebviewWindow> {
    WebviewWindowBuilder::new(app, label, WebviewUrl::App(page.into()))
        .title(format!("Lekon {label}"))
        .decorations(false)
        .transparent(true)
        .shadow(false)
        .resizable(false)
        .always_on_top(true)
        .visible_on_all_workspaces(true)
        .skip_taskbar(true)
        .focused(false)
        .accept_first_mouse(true)
        .visible(false)
        .build()
}

/// Centre the notch on the top edge of the notched screen, else the primary one.
fn place(window: &WebviewWindow) -> Notch {
    #[cfg(target_os = "macos")]
    if native() {
        return mac::place(window);
    }
    // Tauri alone: no notch size, no level above the menu bar. The menu bar height comes from the work area.
    let (x, y, width, menu_bar) = monitor_box(window);
    let notch = Notch { width: 180.0, height: menu_bar, hardware: false, native: false };
    let (w, h) = panel_size(notch);
    let _ = window.set_size(LogicalSize::new(w, h));
    let _ = window.set_position(LogicalPosition::new(x + (width - w) / 2.0, y));
    notch
}

/// GlanceController.frame: 380 pt wide, 10 pt from the right edge, from just under the menu bar to 10 pt
/// above the bottom of the visible frame, plus the shadow margin on the left and below.
fn place_glance(notch: &WebviewWindow, glance: &WebviewWindow) {
    #[cfg(target_os = "macos")]
    if native() {
        return mac::place_glance(notch, glance);
    }
    let monitor = notch.current_monitor().ok().flatten().or_else(|| notch.primary_monitor().ok().flatten());
    let Some(m) = monitor else { return };
    let scale = m.scale_factor();
    let pos = m.position().to_logical::<f64>(scale);
    let size = m.size().to_logical::<f64>(scale);
    let work = m.work_area();
    let work_pos = work.position.to_logical::<f64>(scale);
    let work_size = work.size.to_logical::<f64>(scale);
    let top = work_pos.y.max(pos.y + 24.0) + 8.0;
    let height = (work_pos.y + work_size.height - GLANCE_EDGE - top).max(320.0);
    let width = GLANCE_WIDTH + GLANCE_EDGE + GLANCE_SHADOW;
    let _ = glance.set_size(LogicalSize::new(width, height + GLANCE_SHADOW));
    let _ = glance.set_position(LogicalPosition::new(pos.x + size.width - width, top));
}

/// The sheet inside the Glance window, top-left origin.
fn glance_sheet(window_width: f64, window_height: f64) -> Rect {
    Rect { x: window_width - GLANCE_EDGE - GLANCE_WIDTH, y: 0.0, w: GLANCE_WIDTH, h: window_height - GLANCE_SHADOW }
}

fn monitor_box(window: &WebviewWindow) -> (f64, f64, f64, f64) {
    window
        .primary_monitor()
        .ok()
        .flatten()
        .map(|m| {
            let scale = m.scale_factor();
            let pos = m.position().to_logical::<f64>(scale);
            let size = m.size().to_logical::<f64>(scale);
            let work = m.work_area().position.to_logical::<f64>(scale);
            (pos.x, pos.y, size.width, (work.y - pos.y).max(24.0))
        })
        .unwrap_or((0.0, 0.0, 1440.0, 24.0))
}

fn panel_size(notch: Notch) -> (f64, f64) {
    (EXPANDED_WIDTH + 60.0, notch.height + MAX_LIST_HEIGHT + 20.0)
}

/// The notch's hover changed: let clicks reach the shape, or pass through to the menu bar.
fn set_hover(app: &AppHandle, notch: &WebviewWindow, inside: bool) {
    if !with_overlay(app, |overlay| std::mem::replace(&mut overlay.hovering, inside) != inside) {
        return;
    }
    let _ = notch.set_ignore_cursor_events(!inside);
    let _ = notch.emit("notch-hover", inside);
}

/// Without AppKit there is no mouse-moved monitor, so the pointer is polled at 60 Hz (Windows, LEKON_PURE_TAURI).
fn poll_pointer(app: AppHandle, notch: WebviewWindow) {
    std::thread::spawn(move || loop {
        std::thread::sleep(Duration::from_millis(16));
        let (Ok(cursor), Ok(origin), Ok(scale)) = (app.cursor_position(), notch.outer_position(), notch.scale_factor()) else { continue };
        let x = (cursor.x - origin.x as f64) / scale;
        let y = (cursor.y - origin.y as f64) / scale;
        let inside = with_overlay(&app, |overlay| overlay.shape.contains(x, y));
        set_hover(&app, &notch, inside);
        let Some(glance) = app.get_webview_window("glance") else { continue };
        if let (Ok(at), Ok(size)) = (glance.outer_position(), glance.outer_size()) {
            let sheet = glance_sheet(size.width as f64 / scale, size.height as f64 / scale);
            let _ = glance.set_ignore_cursor_events(!sheet.contains((cursor.x - at.x as f64) / scale, (cursor.y - at.y as f64) / scale));
        }
    });
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{glance_sheet, panel_size, set_glance, set_hover, Notch, NotchState, GLANCE_EDGE, GLANCE_SHADOW, GLANCE_WIDTH};
    use block2::RcBlock;
    use objc2::MainThreadMarker;
    use objc2_app_kit::{NSEvent, NSEventMask, NSEventType, NSMainMenuWindowLevel, NSScreen, NSStatusWindowLevel, NSWindow, NSWindowCollectionBehavior};
    use objc2_foundation::{NSPoint, NSRect, NSSize};
    use std::cell::Cell;
    use std::ptr::NonNull;
    use std::time::Instant;
    use tauri::{AppHandle, Emitter, Manager, WebviewWindow};
    use panels::{GlancePanel, NotchPanel};
    use tauri_nspanel::{ManagerExt, StyleMask, WebviewWindowExt};

    mod panels {
    tauri_nspanel::tauri_panel! {
        // Never key: clicks act at once and the frontmost app keeps the keyboard (TodayNotchPanel).
        panel!(NotchPanel {
            config: { can_become_key_window: false, can_become_main_window: false, is_floating_panel: true, hides_on_deactivate: false }
        })
        // Key without activating, so Esc reaches it while the frontmost app stays active (GlancePanelWindow).
        panel!(GlancePanel {
            config: { can_become_key_window: true, can_become_main_window: false, is_floating_panel: true, hides_on_deactivate: false }
        })
    }
    }

    fn ns(window: &WebviewWindow) -> &NSWindow {
        unsafe { &*(window.ns_window().unwrap() as *const NSWindow) }
    }

    /// Swap both windows' class for a non-activating NSPanel, the way the Swift app creates them.
    pub fn make_panels(app: &AppHandle) -> Result<(), String> {
        let notch = app.get_webview_window("notch").unwrap();
        let glance = app.get_webview_window("glance").unwrap();
        for (window, level) in [(&notch, NSMainMenuWindowLevel + 3), (&glance, NSStatusWindowLevel)] {
            let panel = if window.label() == "notch" { window.to_panel::<NotchPanel>() } else { window.to_panel::<GlancePanel>() }.map_err(|e| e.to_string())?;
            panel.add_style_mask(StyleMask::empty().nonactivating_panel().into()).map_err(|e| format!("{e:?}"))?;
            let ns = ns(window);
            ns.setLevel(level);
            ns.setCollectionBehavior(
                NSWindowCollectionBehavior::CanJoinAllSpaces
                    | NSWindowCollectionBehavior::Stationary
                    | NSWindowCollectionBehavior::FullScreenAuxiliary
                    | NSWindowCollectionBehavior::IgnoresCycle,
            );
            ns.setHasShadow(false);
            ns.setAcceptsMouseMovedEvents(true);
        }
        app.get_webview_panel("notch").map_err(|e| format!("{e:?}"))?.show();
        Ok(())
    }

    pub fn show_glance(app: &AppHandle) {
        if let Ok(panel) = app.get_webview_panel("glance") {
            panel.show_and_make_key();
            eprintln!("[lekon-tauri] glance shown, key={}", panel.as_panel().isKeyWindow());
        }
    }

    fn notch_screen(notch: &WebviewWindow) -> Option<objc2::rc::Retained<NSScreen>> {
        let mtm = MainThreadMarker::new()?;
        ns(notch).screen().or_else(|| NSScreen::mainScreen(mtm))
    }

    /// What Tauri can't express: a level above the menu bar, the hardware notch's size, and the notched screen.
    pub fn place(window: &WebviewWindow) -> Notch {
        let mtm = MainThreadMarker::new().expect("placement runs on the main thread");
        let screens = NSScreen::screens(mtm);
        let notched = screens.iter().find(|s| s.safeAreaInsets().top > 0.0);
        let Some(screen) = notched.or_else(|| NSScreen::mainScreen(mtm)) else {
            return Notch { width: 180.0, height: 24.0, hardware: false, native: true };
        };
        let frame = screen.frame();
        let notch = if screen.safeAreaInsets().top > 0.0 {
            let left = screen.auxiliaryTopLeftArea().size.width;
            let right = screen.auxiliaryTopRightArea().size.width;
            Notch { width: frame.size.width - left - right, height: screen.safeAreaInsets().top, hardware: true, native: true }
        } else {
            let menu_bar = frame.origin.y + frame.size.height - (screen.visibleFrame().origin.y + screen.visibleFrame().size.height);
            Notch { width: 180.0, height: if menu_bar > 0.0 { menu_bar } else { 24.0 }, hardware: false, native: true }
        };
        let (w, h) = panel_size(notch);
        let x = frame.origin.x + frame.size.width / 2.0 - w / 2.0;
        let y = frame.origin.y + frame.size.height - h;
        ns(window).setFrame_display(NSRect::new(NSPoint::new(x, y), NSSize::new(w, h)), true);
        notch
    }

    pub fn place_glance(notch: &WebviewWindow, glance: &WebviewWindow) {
        let Some(screen) = notch_screen(notch) else { return };
        let (frame, visible) = (screen.frame(), screen.visibleFrame());
        let max_y = frame.origin.y + frame.size.height;
        let menu_bar = screen.safeAreaInsets().top.max(max_y - (visible.origin.y + visible.size.height)).max(24.0);
        let top = max_y - menu_bar - 8.0;
        let height = (top - visible.origin.y - GLANCE_EDGE).max(320.0);
        let width = GLANCE_WIDTH + GLANCE_EDGE + GLANCE_SHADOW;
        let rect = NSRect::new(NSPoint::new(frame.origin.x + frame.size.width - width, top - height - GLANCE_SHADOW), NSSize::new(width, height + GLANCE_SHADOW));
        ns(glance).setFrame_display(rect, true);
    }

    /// The pointer in a window's own coordinates, top-left origin.
    fn local(window: &NSWindow, mouse: NSPoint) -> (f64, f64, NSRect) {
        let frame = window.frame();
        (mouse.x - frame.origin.x, frame.origin.y + frame.size.height - mouse.y, frame)
    }

    fn screens_signature(mtm: MainThreadMarker) -> Vec<(i64, i64, i64, i64)> {
        NSScreen::screens(mtm)
            .iter()
            .map(|s| {
                let f = s.frame();
                (f.origin.x as i64, f.origin.y as i64, f.size.width as i64, f.size.height as i64)
            })
            .collect()
    }

    /// Mouse-moved monitors like TodayNotchController's, instead of a poll: nothing runs while the pointer rests.
    /// Clicks in other apps, or in Lekon's own main window, close Glance (GlanceController.installMonitors).
    pub fn install_monitors(app: AppHandle) {
        let mtm = MainThreadMarker::new().expect("monitors install on the main thread");
        let screens = Cell::new(screens_signature(mtm));
        let checked = Cell::new(Instant::now());
        let notch = app.get_webview_window("notch").unwrap();
        let glance = app.get_webview_window("glance").unwrap();
        let handle = app.clone();
        let on_event = move |event: &NSEvent, global: bool| {
            let kind = event.r#type();
            if matches!(kind, NSEventType::LeftMouseDown | NSEventType::RightMouseDown | NSEventType::OtherMouseDown) {
                let own = !global && [ns(&notch).windowNumber(), ns(&glance).windowNumber()].contains(&event.windowNumber());
                if !own {
                    set_glance(&handle, false);
                }
                return;
            }
            let mouse = NSEvent::mouseLocation();
            let (shape, glance_open) = super::with_overlay(&handle, |overlay| (overlay.shape, overlay.glance_open));
            let (x, y, _) = local(ns(&notch), mouse);
            set_hover(&handle, &notch, shape.contains(x, y));
            if glance_open {
                let (gx, gy, frame) = local(ns(&glance), mouse);
                ns(&glance).setIgnoresMouseEvents(!glance_sheet(frame.size.width, frame.size.height).contains(gx, gy));
            }
            // Displays plugged in or rearranged: re-place, at most once a second and only while the pointer moves.
            if checked.get().elapsed().as_secs() >= 1 {
                checked.set(Instant::now());
                let now = screens_signature(mtm);
                if now != screens.replace(now.clone()) {
                    let geometry = place(&notch);
                    *handle.state::<NotchState>().0.lock().unwrap() = geometry;
                    let _ = notch.emit("notch-geometry", geometry);
                    if glance_open {
                        super::place_glance(&notch, &glance);
                    }
                }
            }
        };
        let on_event = std::rc::Rc::new(on_event);
        let moves = NSEventMask::MouseMoved | NSEventMask::LeftMouseDragged;
        let clicks = NSEventMask::LeftMouseDown | NSEventMask::RightMouseDown | NSEventMask::OtherMouseDown;
        let global = on_event.clone();
        let global = RcBlock::new(move |event: NonNull<NSEvent>| global(unsafe { event.as_ref() }, true));
        let local = RcBlock::new(move |event: NonNull<NSEvent>| -> *mut NSEvent {
            on_event(unsafe { event.as_ref() }, false);
            event.as_ptr()
        });
        // Monitors live as long as the app; leaking the tokens keeps them installed.
        std::mem::forget(NSEvent::addGlobalMonitorForEventsMatchingMask_handler(moves | clicks, &global));
        std::mem::forget(unsafe { NSEvent::addLocalMonitorForEventsMatchingMask_handler(moves | clicks, &local) });
    }
}
