use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, LogicalPosition, LogicalSize, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder};

/// Matches TodayNotchView: the panel never resizes, so the CSS animation never fights a window resize.
const EXPANDED_WIDTH: f64 = 420.0;
const MAX_LIST_HEIGHT: f64 = 320.0;

pub struct StartedAt(pub Instant);

/// The black shape's rect inside the notch window, in CSS px, as the page last reported it.
#[derive(Default, Clone, Copy)]
struct Shape {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
}
pub struct ShapeState(Mutex<Shape>);
pub struct NotchState(Mutex<Notch>);

/// The hardware notch (or a stand-in) on the screen the panel sits on, in points.
#[derive(Clone, Copy, serde::Serialize)]
pub struct Notch {
    width: f64,
    height: f64,
    hardware: bool,
    native: bool,
}

/// LEKON_PURE_TAURI=1 skips every AppKit call, so you can feel what Tauri's own window API gets you.
fn native() -> bool {
    cfg!(target_os = "macos") && std::env::var("LEKON_PURE_TAURI").ok().as_deref() != Some("1")
}

#[tauri::command]
pub fn notch_geometry(state: tauri::State<NotchState>) -> Notch {
    *state.0.lock().unwrap()
}

#[tauri::command]
pub fn notch_shape(state: tauri::State<ShapeState>, x: f64, y: f64, w: f64, h: f64) {
    *state.0.lock().unwrap() = Shape { x, y, w, h };
}

/// The page calls this after its first paint, so cold start is measured to pixels, not to process launch.
#[tauri::command]
pub fn notch_ready(started: tauri::State<StartedAt>, label: String) {
    eprintln!("[lekon-tauri] {label} painted {} ms after process start", started.0.elapsed().as_millis());
}

pub fn create(app: &AppHandle) -> tauri::Result<()> {
    app.manage(ShapeState(Mutex::new(Shape::default())));
    let window = WebviewWindowBuilder::new(app, "notch", WebviewUrl::App("notch.html".into()))
        .title("Lekon notch")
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
        .build()?;
    let notch = place(&window);
    app.manage(NotchState(Mutex::new(notch)));
    window.set_ignore_cursor_events(true)?;
    window.show()?;
    track_pointer(app.clone(), window);
    Ok(())
}

/// Centre the panel on the top edge of the notched screen, else the primary one.
fn place(window: &WebviewWindow) -> Notch {
    #[cfg(target_os = "macos")]
    if native() {
        return mac::place(window);
    }
    // Tauri alone: no notch size, no level above the menu bar. The menu bar height comes from the work area.
    let monitor = window.primary_monitor().ok().flatten();
    let (x, y, width, menu_bar) = monitor
        .map(|m| {
            let scale = m.scale_factor();
            let pos = m.position().to_logical::<f64>(scale);
            let size = m.size().to_logical::<f64>(scale);
            let work = m.work_area().position.to_logical::<f64>(scale);
            (pos.x, pos.y, size.width, (work.y - pos.y).max(24.0))
        })
        .unwrap_or((0.0, 0.0, 1440.0, 24.0));
    let notch = Notch { width: 180.0, height: menu_bar, hardware: false, native: false };
    let (w, h) = panel_size(notch);
    let _ = window.set_size(LogicalSize::new(w, h));
    let _ = window.set_position(LogicalPosition::new(x + (width - w) / 2.0, y));
    notch
}

fn panel_size(notch: Notch) -> (f64, f64) {
    (EXPANDED_WIDTH + 60.0, notch.height + MAX_LIST_HEIGHT + 20.0)
}

/// A WKWebView in a background app gets no hover events, so the pointer is polled, like the Swift
/// app's global mouse monitor. Outside the shape the window ignores the mouse so clicks reach the menu bar.
fn track_pointer(app: AppHandle, window: WebviewWindow) {
    std::thread::spawn(move || {
        let mut inside = false;
        let mut monitors = monitor_signature(&window);
        let mut tick = 0u32;
        loop {
            std::thread::sleep(Duration::from_millis(16));
            tick += 1;
            if tick % 120 == 0 {
                let now = monitor_signature(&window);
                if now != monitors {
                    monitors = now;
                    let handle = window.clone();
                    let _ = window.run_on_main_thread(move || {
                        let notch = place(&handle);
                        *handle.state::<NotchState>().0.lock().unwrap() = notch;
                        let _ = handle.emit("notch-geometry", notch);
                    });
                }
            }
            let (Ok(cursor), Ok(origin), Ok(scale)) = (app.cursor_position(), window.outer_position(), window.scale_factor()) else { continue };
            let shape = *app.state::<ShapeState>().0.lock().unwrap();
            let x = (cursor.x - origin.x as f64) / scale;
            let y = (cursor.y - origin.y as f64) / scale;
            let now = x >= shape.x && x <= shape.x + shape.w && y >= shape.y.min(0.0) && y <= shape.y + shape.h;
            if now != inside {
                inside = now;
                let _ = window.set_ignore_cursor_events(!inside);
                let _ = window.emit("notch-hover", inside);
            }
        }
    });
}

fn monitor_signature(window: &WebviewWindow) -> Vec<(i32, i32, u32, u32)> {
    window
        .available_monitors()
        .unwrap_or_default()
        .iter()
        .map(|m| (m.position().x, m.position().y, m.size().width, m.size().height))
        .collect()
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{panel_size, Notch};
    use objc2::MainThreadMarker;
    use objc2_app_kit::{NSMainMenuWindowLevel, NSScreen, NSWindow, NSWindowCollectionBehavior};
    use objc2_foundation::{NSPoint, NSRect, NSSize};
    use tauri::WebviewWindow;

    /// What Tauri can't express: a level above the menu bar, the hardware notch's size, and the notched screen.
    pub fn place(window: &WebviewWindow) -> Notch {
        let mtm = MainThreadMarker::new().expect("placement runs on the main thread");
        let ns_window: &NSWindow = unsafe { &*(window.ns_window().unwrap() as *const NSWindow) };
        ns_window.setLevel(NSMainMenuWindowLevel + 3);
        ns_window.setCollectionBehavior(
            NSWindowCollectionBehavior::CanJoinAllSpaces
                | NSWindowCollectionBehavior::Stationary
                | NSWindowCollectionBehavior::FullScreenAuxiliary
                | NSWindowCollectionBehavior::IgnoresCycle,
        );
        ns_window.setHasShadow(false);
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
        ns_window.setFrame_display(NSRect::new(NSPoint::new(x, y), NSSize::new(w, h)), true);
        notch
    }
}
