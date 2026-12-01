#!/usr/bin/env bash
# Side-by-side numbers for the Swift app and the Tauri prototype. Both run on scratch data.
# Usage: bench/measure.sh <scratch dir holding probe, Lekon.app and sdata/> [runs]
set -uo pipefail
S="$1"; RUNS="${2:-5}"
HERE="$(cd "$(dirname "$0")" && pwd)"
TAURI_APP="$HERE/../src-tauri/target/release/bundle/macos/Lekon Tauri.app"
SWIFT_APP="$S/Lekon.app"
declare -A EXE=( [swift]="$SWIFT_APP/Contents/MacOS/LekonApp" [tauri]="$TAURI_APP/Contents/MacOS/lekon-tauri" )
declare -A PROC=( [swift]=LekonApp [tauri]=lekon-tauri )
declare -A ENVS=( [swift]="LEKON_DATABASE_PATH=$S/sdata/lekon.sqlite" [tauri]="LEKON_TAURI_DATA=$S/tdata" )

echo "== size"
for app in "$SWIFT_APP" "$TAURI_APP"; do printf '%s\t%s\n' "$(du -sk "$app" | cut -f1)KB" "$(basename "$app")"; done

webkit() { pgrep -f 'com.apple.WebKit' | sort; }

for name in swift tauri; do
    pkill -x "${PROC[$name]}"; sleep 1
    echo "== launch to first window ($name, $RUNS runs, ms)"
    for i in $(seq "$RUNS"); do
        before="$(webkit)"
        out="$("$S/probe" launch "${EXE[$name]}" ${ENVS[$name]} PROBE_STDERR="$S/$name.log")"
        echo "$out"
        pid="${out##*pid=}"
        if [ "$i" -eq "$RUNS" ]; then
            sleep 20
            extra="$(comm -13 <(echo "$before") <(webkit) | tr '\n' ' ')"
            echo "== idle footprint after 20 s ($name): app pid $pid, WebKit helpers: ${extra:-none}"
            total=0
            for p in $pid $extra; do
                kb="$(footprint -f bytes "$p" 2>/dev/null | awk '/phys_footprint:/ {print int($2/1024); exit}')"
                printf '  %-28s %6s KB\n' "$(ps -o comm= -p "$p" | xargs basename)" "$kb"
                total=$((total + ${kb:-0}))
            done
            echo "  total                        $total KB"
            pkill -x "${PROC[$name]}"
        else
            sleep 2; pkill -x "${PROC[$name]}"; sleep 2
        fi
    done
    grep painted "$S/$name.log" 2>/dev/null | tail -2
done
