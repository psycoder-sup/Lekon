mod notch;
mod store;

use std::sync::Mutex;
use store::{Edit, GlanceCounts, Snapshot, Store};
use tauri::{Emitter, Manager, State};

struct Db(Mutex<Store>);

/// Every write tells both windows to reload, the way the Swift app's model republishes.
fn mutate(app: &tauri::AppHandle, db: &State<Db>, change: impl FnOnce(&Store) -> Result<(), String>) -> Result<(), String> {
    change(&db.0.lock().unwrap())?;
    app.emit("changed", ()).map_err(|e| e.to_string())
}

#[tauri::command]
fn snapshot(db: State<Db>) -> Result<Snapshot, String> {
    db.0.lock().unwrap().snapshot()
}
#[tauri::command]
fn capture(app: tauri::AppHandle, db: State<Db>, title: String) -> Result<(), String> {
    mutate(&app, &db, |s| s.capture(&title))
}
#[tauri::command]
fn complete(app: tauri::AppHandle, db: State<Db>, id: String) -> Result<(), String> {
    mutate(&app, &db, |s| s.complete(&id))
}
#[tauri::command]
fn glance_counts(db: State<Db>) -> Result<GlanceCounts, String> {
    db.0.lock().unwrap().glance()
}
#[tauri::command]
fn reopen(app: tauri::AppHandle, db: State<Db>, id: String) -> Result<(), String> {
    mutate(&app, &db, |s| s.reopen(&id))
}
#[tauri::command]
fn set_today(app: tauri::AppHandle, db: State<Db>, id: String, on: bool) -> Result<(), String> {
    mutate(&app, &db, |s| s.set_today(&id, on))
}
#[tauri::command]
fn update_task(app: tauri::AppHandle, db: State<Db>, id: String, edit: Edit) -> Result<(), String> {
    mutate(&app, &db, |s| s.update(&id, edit))
}
#[tauri::command]
fn add_project(app: tauri::AppHandle, db: State<Db>, title: String) -> Result<(), String> {
    mutate(&app, &db, |s| s.add_project(&title))
}
#[tauri::command]
fn selftest_log(line: String) {
    eprintln!("[selftest] {line}");
}

#[tauri::command]
fn show_main(app: tauri::AppHandle) {
    if let Some(main) = app.get_webview_window("main") {
        let _ = main.show();
        let _ = main.set_focus();
    }
}
/// Glance's tiles and footer: bring the main window forward at a list, or with the capture sheet open.
#[tauri::command]
fn open_main(app: tauri::AppHandle, view: Option<String>, capture: bool) {
    notch::set_glance(&app, false);
    show_main(app.clone());
    let _ = app.emit_to("main", "navigate", serde_json::json!({ "view": view, "capture": capture }));
}

pub fn run() {
    let started = std::time::Instant::now();
    let builder = tauri::Builder::default();
    #[cfg(target_os = "macos")]
    let builder = builder.plugin(tauri_nspanel::init());
    builder
        .invoke_handler(tauri::generate_handler![snapshot, capture, complete, set_today, update_task, add_project, show_main, open_main, glance_counts, reopen, selftest_log, notch::notch_shape, notch::notch_ready, notch::notch_geometry, notch::toggle_glance, notch::close_glance])
        .setup(move |app| {
            let folder = match std::env::var_os("LEKON_TAURI_DATA") {
                Some(path) => path.into(),
                None => app.path().app_data_dir()?,
            };
            app.manage(Db(Mutex::new(Store::open(&folder)?)));
            app.manage(notch::StartedAt(started));
            notch::create(app.handle())?;
            if std::env::var("LEKON_TAURI_SELFTEST").ok().as_deref() == Some("1") {
                if let Some(main) = app.get_webview_window("main") {
                    main.eval(include_str!("../../ui/selftest.js"))?;
                }
            }
            Ok(())
        })
        .on_window_event(|window, event| {
            // Closing the main window keeps the app and its notch running, like the Swift app.
            if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                if window.label() == "main" {
                    api.prevent_close();
                    let _ = window.hide();
                }
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building Lekon Tauri")
        .run(|app, event| {
            if let tauri::RunEvent::Reopen { .. } = event {
                show_main(app.clone());
            }
        });
}
