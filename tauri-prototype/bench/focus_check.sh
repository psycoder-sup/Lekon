#!/usr/bin/env bash
# Clicks the notch and the Glance panel of a running Lekon Tauri (fresh sample data, notch on a 1920-wide
# main display) and checks after each click that the frontmost app is unchanged and the click did its job.
# Usage: bench/focus_check.sh <probe> <data dir of the running app> [empty menu-bar x]
# The last click lands on the menu bar at (x, 12) to test that an outside click closes Glance: pick a spot
# with no menu or status item (probe hit x 12 names what is there).
set -uo pipefail
PROBE="$1"; DB="$2/lekon-prototype.sqlite"; EMPTY_X="${3:-600}"
pid="$(pgrep -x lekon-tauri)" || { echo "Lekon Tauri is not running"; exit 1; }
front() { lsappinfo info -only name "$(lsappinfo front)" | cut -d'"' -f4; }
glance_on() { "$PROBE" windows "$pid" | grep -c 'name=Lekon glance'; }
status() { sqlite3 "$DB" "select status from tasks where id='$1'"; }
committed() { sqlite3 "$DB" "select count(*) from commitments where task_id='$1' and withdrawn_at is null"; }
read -r nx _ < <("$PROBE" windows "$pid" | sed -n 's/.*bounds=(\([0-9.]*\), \([0-9.]*\).*name=Lekon notch/\1 \2/p')
nx=${nx%.*}
start="$(front)"; failures=0
check() { # name, condition
    local now; now="$(front)"
    if [ "$now" = "$start" ] && eval "$2"; then echo "PASS $1 (front: $now)"; else echo "FAIL $1 (front: $now)"; failures=$((failures + 1)); fi
}
click() { "$PROBE" move "$1" "$2"; sleep 0.25; "$PROBE" click "$1" "$2"; sleep 0.8; }

"$PROBE" move 960 12; sleep 0.9
click $((nx + 53)) 110;                  check "notch row check completes a task" '[ "$(status seed1)" = done ]'
click $((nx + 52)) 15;                   check "sun opens Glance" '[ "$(glance_on)" = 1 ]'
read -r gx gy < <("$PROBE" windows "$pid" | sed -n 's/.*bounds=(\([0-9]*\)[.0-9]*, \([0-9]*\)[.0-9]*.*name=Lekon glance/\1 \2/p')
click $((gx + 72)) $((gy + 176));        check "Glance row check completes a task" '[ "$(status seed0)" = done ]'
click $((gx + 377)) $((gy + 628));       check "Glance + Today commits" '[ "$(committed seed4)" = 1 ]'
"$PROBE" move $((gx + 20)) $((gy + 500)); sleep 0.3
hit="$("$PROBE" hit $((gx + 20)) $((gy + 500)))"; [[ "$hit" != *"Lekon Tauri"* ]] && echo "PASS Glance margin is click-through ($hit)" || { echo "FAIL Glance margin catches clicks"; failures=$((failures + 1)); }
click "$EMPTY_X" 12;                     check "outside click closes Glance" '[ "$(glance_on)" = 0 ]'
"$PROBE" move 960 12; sleep 0.9
click $((nx + 52)) 15
click $((nx + 140)) 15;                  check "notch click while Glance is open closes it" '[ "$(glance_on)" = 0 ]'
"$PROBE" move 960 600
echo "$failures failures"
exit "$failures"
