use chrono::Local;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// Same statuses and wire names as LekonCore's TaskStatus.
const STATUSES: [&str; 7] = ["inbox", "next_action", "waiting_for", "scheduled", "someday", "done", "dropped"];

#[derive(Serialize, Clone)]
pub struct Task {
    id: String,
    title: String,
    notes: Option<String>,
    status: String,
    project: Option<String>,
    due_day: Option<String>,
    waiting_on: Option<String>,
    estimate_minutes: Option<i64>,
}

#[derive(Serialize)]
pub struct Project {
    id: String,
    title: String,
}

#[derive(Serialize)]
pub struct Snapshot {
    day: String,
    projects: Vec<Project>,
    tasks: Vec<Task>,
    must: Vec<Task>,
    committed: Vec<Task>,
    available: Vec<Task>,
    committed_ids: Vec<String>,
    committed_total: i64,
    committed_done: i64,
    remaining: usize,
    next_action_count: usize,
}

/// What the Glance panel shows beyond Today (GlanceCounts in the Swift app).
#[derive(Serialize)]
pub struct GlanceCounts {
    inbox: i64,
    waiting: i64,
    stale_waiting: i64,
    waiting_threshold_days: i64,
    projects: i64,
    stalled_projects: i64,
    someday: i64,
    stale_someday: i64,
    someday_threshold_days: i64,
    committed: i64,
    kept: i64,
    recommitted: Option<String>,
    recommitted_days: i64,
}

#[derive(Deserialize)]
pub struct Edit {
    title: String,
    notes: Option<String>,
    status: String,
    project: Option<String>,
    due_day: Option<String>,
    waiting_on: Option<String>,
    estimate_minutes: Option<i64>,
}

pub struct Store {
    db: Connection,
}

fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs_f64()
}
fn today() -> String {
    Local::now().format("%Y-%m-%d").to_string()
}
fn new_id() -> String {
    format!("t{:x}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos())
}
fn blank(value: Option<String>) -> Option<String> {
    value.map(|v| v.trim().to_string()).filter(|v| !v.is_empty())
}

/// The Swift app's databases. This prototype must never open either.
fn is_real_lekon_database(path: &Path) -> bool {
    let Some(home) = std::env::var_os("HOME") else { return true };
    let support = PathBuf::from(home).join("Library/Application Support");
    ["Lekon", "app.lekon.mac"].iter().any(|folder| path.starts_with(support.join(folder)))
}

impl Store {
    pub fn open(folder: &Path) -> Result<Store, String> {
        if is_real_lekon_database(folder) {
            return Err(format!("refusing to open the Swift app's data folder {}", folder.display()));
        }
        std::fs::create_dir_all(folder).map_err(|e| e.to_string())?;
        let db = Connection::open(folder.join("lekon-prototype.sqlite")).map_err(|e| e.to_string())?;
        db.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE IF NOT EXISTS projects (id TEXT PRIMARY KEY, title TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0);
             CREATE TABLE IF NOT EXISTS tasks (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, title TEXT NOT NULL,
               notes TEXT, status TEXT NOT NULL, project TEXT REFERENCES projects(id), due_day TEXT, waiting_on TEXT,
               estimate_minutes INTEGER, created_at REAL NOT NULL, updated_at REAL NOT NULL, completed_at REAL);
             CREATE TABLE IF NOT EXISTS commitments (task_id TEXT, local_day TEXT, committed_at REAL NOT NULL, withdrawn_at REAL,
               completed_at REAL, PRIMARY KEY(task_id, local_day));",
        )
        .map_err(|e| e.to_string())?;
        let store = Store { db };
        let empty: i64 = store.db.query_row("SELECT COUNT(*) FROM tasks", [], |r| r.get(0)).map_err(|e| e.to_string())?;
        if empty == 0 {
            store.seed().map_err(|e| e.to_string())?;
        }
        Ok(store)
    }

    fn seed(&self) -> rusqlite::Result<()> {
        let day = today();
        for (id, title) in [("p-launch", "Lekon 0.2 launch"), ("p-home", "Home"), ("p-taxes", "2026 taxes")] {
            self.db.execute("INSERT INTO projects(id,title) VALUES (?,?)", params![id, title])?;
        }
        let tasks: [(&str, &str, Option<&str>, Option<&str>, Option<i64>, bool); 12] = [
            ("Draft release notes for 0.2", "next_action", Some("p-launch"), None, Some(30), true),
            ("Record a 60-second demo of the notch", "next_action", Some("p-launch"), None, Some(45), true),
            ("Reply to Sora about the beta invite", "next_action", None, None, Some(10), true),
            ("Renew passport", "next_action", Some("p-home"), Some("due"), Some(20), false),
            ("Book the plumber for the kitchen tap", "next_action", Some("p-home"), None, Some(5), false),
            ("Collect 1099s into one folder", "next_action", Some("p-taxes"), None, Some(25), false),
            ("Review Windows signing options", "next_action", Some("p-launch"), None, Some(40), false),
            ("Accountant to confirm quarterly estimate", "waiting_for", Some("p-taxes"), None, None, false),
            ("Read the Tauri v2 window docs", "someday", None, None, None, false),
            ("Idea: weekly review reminder in the notch", "inbox", None, None, None, false),
            ("Buy a USB-C hub", "inbox", None, None, None, false),
            ("Pick a font for the website", "inbox", Some("p-launch"), None, None, false),
        ];
        let stamp = now();
        for (i, (title, status, project, due, estimate, commit)) in tasks.iter().enumerate() {
            let id = format!("seed{i}");
            let waiting = (*status == "waiting_for").then_some("Accountant");
            let due_day = due.map(|_| day.clone());
            self.db.execute(
                "INSERT INTO tasks(id,title,status,project,due_day,waiting_on,estimate_minutes,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?)",
                params![id, title, status, project, due_day, waiting, estimate, stamp, stamp],
            )?;
            if *commit {
                self.db.execute("INSERT INTO commitments(task_id,local_day,committed_at) VALUES (?,?,?)", params![id, day, stamp])?;
            }
        }
        Ok(())
    }

    fn tasks(&self) -> rusqlite::Result<Vec<Task>> {
        let mut statement = self.db.prepare("SELECT id,title,notes,status,project,due_day,waiting_on,estimate_minutes FROM tasks ORDER BY seq")?;
        let rows = statement.query_map([], |r| {
            Ok(Task {
                id: r.get(0)?,
                title: r.get(1)?,
                notes: r.get(2)?,
                status: r.get(3)?,
                project: r.get(4)?,
                due_day: r.get(5)?,
                waiting_on: r.get(6)?,
                estimate_minutes: r.get(7)?,
            })
        })?;
        rows.collect()
    }

    /// Port of LekonStore.today: Must, then Committed, then Available.
    pub fn snapshot(&self) -> Result<Snapshot, String> {
        let run = || -> rusqlite::Result<Snapshot> {
            let day = today();
            let tasks = self.tasks()?;
            let mut statement = self.db.prepare("SELECT task_id, completed_at IS NOT NULL FROM commitments WHERE local_day = ? AND withdrawn_at IS NULL")?;
            let commitments: Vec<(String, bool)> = statement.query_map([&day], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<_>>()?;
            let committed_ids: Vec<String> = commitments.iter().map(|c| c.0.clone()).collect();
            let active = |t: &Task| t.status != "done" && t.status != "dropped";
            let must: Vec<Task> = tasks.iter().filter(|t| active(t) && t.status != "inbox" && t.due_day.as_deref().is_some_and(|d| d <= day.as_str())).cloned().collect();
            let in_must = |t: &Task| must.iter().any(|m| m.id == t.id);
            let committed: Vec<Task> = tasks.iter().filter(|t| committed_ids.contains(&t.id) && !in_must(t) && t.status != "dropped").cloned().collect();
            let available: Vec<Task> = tasks.iter().filter(|t| t.status == "next_action" && !committed_ids.contains(&t.id) && !in_must(t)).cloned().collect();
            let remaining = must.iter().chain(committed.iter()).filter(|t| t.status != "done").count();
            let mut statement = self.db.prepare("SELECT id,title FROM projects WHERE archived = 0 ORDER BY title")?;
            let projects = statement.query_map([], |r| Ok(Project { id: r.get(0)?, title: r.get(1)? }))?.collect::<rusqlite::Result<_>>()?;
            Ok(Snapshot {
                next_action_count: tasks.iter().filter(|t| t.status == "next_action").count(),
                committed_total: commitments.len() as i64,
                committed_done: commitments.iter().filter(|c| c.1).count() as i64,
                day,
                projects,
                must,
                committed,
                available,
                committed_ids,
                remaining,
                tasks,
            })
        };
        run().map_err(|e| e.to_string())
    }

    pub fn capture(&self, title: &str) -> Result<(), String> {
        let title = title.trim();
        if title.is_empty() {
            return Err("Title cannot be empty.".into());
        }
        let stamp = now();
        self.db
            .execute("INSERT INTO tasks(id,title,status,created_at,updated_at) VALUES (?,?,'inbox',?,?)", params![new_id(), title, stamp, stamp])
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    pub fn complete(&self, id: &str) -> Result<(), String> {
        let stamp = now();
        self.db
            .execute("UPDATE tasks SET status='done', completed_at=?, updated_at=? WHERE id=? AND status NOT IN ('done','dropped')", params![stamp, stamp, id])
            .and_then(|_| self.db.execute("UPDATE commitments SET completed_at=? WHERE task_id=? AND local_day=? AND completed_at IS NULL", params![stamp, id, today()]))
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    /// Glance's check on a done task puts it back among next actions and clears today's completion.
    pub fn reopen(&self, id: &str) -> Result<(), String> {
        self.db
            .execute("UPDATE tasks SET status='next_action', completed_at=NULL, updated_at=? WHERE id=? AND status='done'", params![now(), id])
            .and_then(|_| self.db.execute("UPDATE commitments SET completed_at=NULL WHERE task_id=? AND local_day=?", params![id, today()]))
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    pub fn glance(&self) -> Result<GlanceCounts, String> {
        const WAITING_DAYS: i64 = 14;
        const SOMEDAY_DAYS: i64 = 30;
        let run = || -> rusqlite::Result<GlanceCounts> {
            let count = |sql: &str, args: &[&dyn rusqlite::ToSql]| self.db.query_row(sql, args, |r| r.get::<_, i64>(0));
            let stamp = now();
            let since = (Local::now() - chrono::Duration::days(6)).format("%Y-%m-%d").to_string();
            let top: Option<(String, i64)> = self
                .db
                .query_row(
                    "SELECT t.title, COUNT(DISTINCT c.local_day) d FROM commitments c JOIN tasks t ON t.id=c.task_id
                     WHERE c.local_day>=? AND c.withdrawn_at IS NULL GROUP BY c.task_id HAVING d>=3 ORDER BY d DESC LIMIT 1",
                    [&since],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            Ok(GlanceCounts {
                inbox: count("SELECT COUNT(*) FROM tasks WHERE status='inbox'", &[])?,
                waiting: count("SELECT COUNT(*) FROM tasks WHERE status='waiting_for'", &[])?,
                stale_waiting: count("SELECT COUNT(*) FROM tasks WHERE status='waiting_for' AND updated_at < ?", &[&(stamp - (WAITING_DAYS * 86400) as f64)])?,
                waiting_threshold_days: WAITING_DAYS,
                projects: count("SELECT COUNT(*) FROM projects WHERE archived=0", &[])?,
                stalled_projects: count(
                    "SELECT COUNT(*) FROM projects p WHERE archived=0 AND NOT EXISTS (SELECT 1 FROM tasks t WHERE t.project=p.id AND t.status='next_action')",
                    &[],
                )?,
                someday: count("SELECT COUNT(*) FROM tasks WHERE status='someday'", &[])?,
                stale_someday: count("SELECT COUNT(*) FROM tasks WHERE status='someday' AND updated_at < ?", &[&(stamp - (SOMEDAY_DAYS * 86400) as f64)])?,
                someday_threshold_days: SOMEDAY_DAYS,
                committed: count("SELECT COUNT(*) FROM commitments WHERE local_day>=? AND withdrawn_at IS NULL", &[&since])?,
                kept: count("SELECT COUNT(*) FROM commitments WHERE local_day>=? AND withdrawn_at IS NULL AND completed_at IS NOT NULL", &[&since])?,
                recommitted_days: top.as_ref().map_or(0, |t| t.1),
                recommitted: top.map(|t| t.0),
            })
        };
        run().map_err(|e| e.to_string())
    }

    pub fn set_today(&self, id: &str, on: bool) -> Result<(), String> {
        let stamp = now();
        let result = if on {
            let status: Option<String> = self.db.query_row("SELECT status FROM tasks WHERE id=?", [id], |r| r.get(0)).optional().map_err(|e| e.to_string())?;
            if status.as_deref() != Some("next_action") {
                return Err("Only next actions can be committed to today.".into());
            }
            self.db.execute(
                "INSERT INTO commitments(task_id,local_day,committed_at) VALUES (?,?,?) ON CONFLICT(task_id,local_day) DO UPDATE SET withdrawn_at=NULL",
                params![id, today(), stamp],
            )
        } else {
            self.db.execute("UPDATE commitments SET withdrawn_at=COALESCE(withdrawn_at,?) WHERE task_id=? AND local_day=?", params![stamp, id, today()])
        };
        result.map(|_| ()).map_err(|e| e.to_string())
    }

    pub fn update(&self, id: &str, edit: Edit) -> Result<(), String> {
        let title = edit.title.trim();
        if title.is_empty() {
            return Err("Title cannot be empty.".into());
        }
        if !STATUSES.contains(&edit.status.as_str()) {
            return Err(format!("Unknown status {}", edit.status));
        }
        let waiting = blank(edit.waiting_on);
        if edit.status == "waiting_for" && waiting.is_none() {
            return Err("Say who you are waiting on.".into());
        }
        let due = blank(edit.due_day);
        if edit.status == "scheduled" && due.is_none() {
            return Err("A scheduled task needs a due date.".into());
        }
        let stamp = now();
        let completed = (edit.status == "done").then_some(stamp);
        self.db
            .execute(
                "UPDATE tasks SET title=?,notes=?,status=?,project=?,due_day=?,waiting_on=?,estimate_minutes=?,updated_at=?,
                 completed_at=CASE WHEN ?='done' THEN COALESCE(completed_at,?) ELSE NULL END WHERE id=?",
                params![title, blank(edit.notes), edit.status, blank(edit.project), due, waiting, edit.estimate_minutes.filter(|m| *m > 0), stamp, edit.status, completed, id],
            )
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    pub fn add_project(&self, title: &str) -> Result<(), String> {
        let title = title.trim();
        if title.is_empty() {
            return Err("Project title cannot be empty.".into());
        }
        self.db.execute("INSERT INTO projects(id,title) VALUES (?,?)", params![new_id(), title]).map(|_| ()).map_err(|e| e.to_string())
    }
}
