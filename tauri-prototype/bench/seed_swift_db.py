#!/usr/bin/env python3
"""Fill a scratch Swift-Lekon database with the Tauri prototype's sample data, so both apps show the same day.
Usage: seed_swift_db.py <scratch lekon.sqlite created by a Swift launch with LEKON_DATABASE_PATH>"""
import datetime
import os
import sqlite3
import sys
import time

path = os.path.realpath(sys.argv[1])
support = os.path.expanduser("~/Library/Application Support")
if any(path.startswith(os.path.join(support, folder) + "/") for folder in ("Lekon", "app.lekon.mac")):
    sys.exit("refusing to touch the real Lekon database")

day = datetime.date.today().isoformat()
zone = "/".join(os.path.realpath("/etc/localtime").split("/")[-2:])
now = time.time()
projects = [("p-launch", "Lekon 0.2 launch"), ("p-home", "Home"), ("p-taxes", "2026 taxes")]
tasks = [
    ("Draft release notes for 0.2", "next_action", "p-launch", None, 30, True),
    ("Record a 60-second demo of the notch", "next_action", "p-launch", None, 45, True),
    ("Reply to Sora about the beta invite", "next_action", None, None, 10, True),
    ("Renew passport", "next_action", "p-home", day, 20, False),
    ("Book the plumber for the kitchen tap", "next_action", "p-home", None, 5, False),
    ("Collect 1099s into one folder", "next_action", "p-taxes", None, 25, False),
    ("Review Windows signing options", "next_action", "p-launch", None, 40, False),
    ("Accountant to confirm quarterly estimate", "waiting_for", "p-taxes", None, None, False),
    ("Read the Tauri v2 window docs", "someday", None, None, None, False),
    ("Idea: weekly review reminder in the notch", "inbox", None, None, None, False),
    ("Buy a USB-C hub", "inbox", None, None, None, False),
    ("Pick a font for the website", "inbox", "p-launch", None, None, False),
]
db = sqlite3.connect(path)
db.executemany("INSERT OR IGNORE INTO projects(id,title) VALUES (?,?)", projects)
for i, (title, status, project, due, estimate, commit) in enumerate(tasks):
    tid = f"seed{i}"
    db.execute(
        "INSERT OR IGNORE INTO tasks(id,title,status,project,due_day,due_timezone,waiting_on,waiting_since,estimate_minutes,source,created_at,updated_at)"
        " VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
        (tid, title, status, project, due, zone if due else None, "Accountant" if status == "waiting_for" else None,
         now if status == "waiting_for" else None, estimate, "mac_app", now, now))
    if commit:
        db.execute("INSERT OR IGNORE INTO commitments(task_id,local_day,time_zone,committed_at) VALUES (?,?,?,?)", (tid, day, zone, now))
db.commit()
print("seeded", path)
