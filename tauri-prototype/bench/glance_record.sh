#!/usr/bin/env bash
# Records the Glance slide three times (hover the notch, click the sun, then click the notch to close) and
# prints the frame gaps of each burst. Usage: bench/glance_record.sh <probe> <out.mov>  (app already running)
HERE="$(cd "$(dirname "$0")" && pwd)"; P="$1"
export CROP=480:1080:1440:0 SECONDS_REC=14
export OPEN_CMD="$P move 960 12; sleep 0.9; $P move 772 15; sleep 0.2; $P click 772 15"
export CLOSE_CMD="$P move 860 15; sleep 0.2; $P click 860 15; sleep 0.3; $P move 960 600"
[ -n "${ANALYZE_ONLY:-}" ] || "$HERE/hover_record.sh" "$P" "$2" >/dev/null 2>&1
# The top 200 px hold the menu bar's status items, which repaint on their own; the sheet still crosses the rest.
ffmpeg -hide_banner -i "$2" -vf "crop=480:880:0:200,mpdecimate=hi=64*4:lo=64*2:frac=0.05,showinfo" -f null - 2>&1 | grep -o 'pts_time:[0-9.]*' | cut -d: -f2 | python3 -c '
import sys
t = [float(x) for x in sys.stdin]
bursts, cur = [], [t[0]]
for a, b in zip(t, t[1:]):
    if b - a > 0.15: bursts.append(cur); cur = [b]
    else: cur.append(b)
bursts.append(cur)
for b in bursts:
    gaps = [round((y - x) * 1000) for x, y in zip(b, b[1:])]
    # Bursts with no 17 ms frame at all are the windows behind repainting, not the slide.
    if len(b) > 4 and 17 in gaps: print(f"{b[0]:.2f}s {len(b)} frames:", gaps)
'
