#!/usr/bin/env bash
# Record the top-centre of the screen at 60 fps while the pointer enters and leaves the notch three times,
# then report how many distinct frames each expand/collapse animation produced.
# Usage: bench/hover_record.sh <probe> <out.mov>   (the app under test must already be running)
# CROP (ffmpeg crop=w:h:x:y, default the notch area) picks the region; OPEN_CMD / CLOSE_CMD replace the pointer moves, e.g. an accessibility press when something swallows mouse events.
set -uo pipefail
PROBE="$1"; OUT="$2"
"$PROBE" move 960 600
ffmpeg -hide_banner -loglevel error -y -f avfoundation -capture_cursor 0 -framerate 60 -pixel_format uyvy422 -i "1:none" -t ${SECONDS_REC:-9} \
    -vf "crop=${CROP:-960:740:480:0}" -c:v libx264 -preset ultrafast -qp 0 "$OUT" &
REC=$!
sleep 1.5
OPEN_CMD="${OPEN_CMD:-$PROBE move 960 12}"; CLOSE_CMD="${CLOSE_CMD:-$PROBE move 960 600}"
for i in 1 2 3; do eval "$OPEN_CMD"; sleep 1.2; eval "$CLOSE_CMD"; sleep 1.2; done
wait $REC
# A frame counts as distinct when it differs from the previous one. Bursts of distinct frames are the animations.
ffmpeg -hide_banner -i "$OUT" -vf "mpdecimate=hi=64*4:lo=64*2:frac=0.05,showinfo" -f null - 2>&1 | grep -o 'pts_time:[0-9.]*' | cut -d: -f2 | python3 -c '
import sys
t = [float(x) for x in sys.stdin]
bursts, cur = [], [t[0]] if t else []
for a, b in zip(t, t[1:]):
    if b - a > 0.15: bursts.append(cur); cur = [b]
    else: cur.append(b)
if cur: bursts.append(cur)
for b in bursts[1:]:
    gaps = [round((y - x) * 1000) for x, y in zip(b, b[1:])] or [0]
    print(f"burst at {b[0]:.2f}s: {len(b)} distinct frames over {round((b[-1]-b[0])*1000)} ms, worst gap {max(gaps)} ms")
'
