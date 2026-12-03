#!/usr/bin/env bash
# E2E harness for Lekon. `up` builds the debug app through scripts/build-app.sh and launches it
# through LaunchServices without activation (open -g), so a run never takes focus from the user.
#
#   harness.sh up [--force]   last stdout line: READY inst=<inst> label=<label> SOCK=<socket path>
#   harness.sh down
#   harness.sh status
#
# LEKON_DATABASE_PATH is passed through to the app. When unset the app gets a throwaway database
# in the instance state dir, never the real Lekon database.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/.." && pwd)"

APP_NAME="lekon"
BUNDLE_ID="app.lekon.mac.dev"

KIT_ROOT="${E2E_KIT_ROOT:-$HOME/.claude/plugins/cache/macos-e2e-kit/macos-e2e-kit/0.2.0}"

if [ ! -f "$KIT_ROOT/templates/harness-lib.sh" ] || [ ! -f "$KIT_ROOT/swift/Package.swift" ]; then
  echo "✗ KIT_ROOT ('$KIT_ROOT') lacks templates/harness-lib.sh or swift/Package.swift — set E2E_KIT_ROOT to a macos-e2e-kit checkout" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$KIT_ROOT/templates/harness-lib.sh"

build_dir="${TMPDIR:-/tmp}/e2e-${APP_NAME}-build/${inst}"
app_path="$build_dir/Lekon.app"

build_app() {
  mkdir -p "$build_dir"
  LEKON_E2E_BRIDGE=1 E2E_KIT_SWIFT="$KIT_ROOT/swift" SCRATCH_PATH="${SCRATCH_PATH:-/tmp/lekon-build-e2e-$inst}" APP_PATH="$app_path" CONFIGURATION=debug \
    "$repo/scripts/build-app.sh" >"$state/build.log" 2>&1 || { tail -20 "$state/build.log" >&2; return 1; }
}

# The app is a real bundle, so it launches in place: a labeled_launcher symlink outside the bundle would
# hide Info.plist and change the bundle id that derives the socket path. LaunchServices starts it with
# -g so it is never activated: AppKit activates a directly exec'd app at the end of launch, even an
# accessory one, and that takes focus from whatever the user is typing in.
launch_app() {
  local bin="$app_path/Contents/MacOS/LekonApp" db real_bin pid="" candidate seen nonce
  db="${LEKON_DATABASE_PATH:-$state/lekon.sqlite}"
  echo "  database: $db"
  # An explicit allowlist, each value its own argument, and no value that could span lines.
  local label="${E2E_LABEL:-}"
  case "$inst$db$label" in *$'\n'*|*$'\r'*) echo "  ✗ refusing a newline in E2E_INSTANCE, LEKON_DATABASE_PATH or E2E_LABEL" >&2; return 1 ;; esac
  nonce="$(uuidgen)"
  local env_args=(--env "E2E_INSTANCE=$inst" --env "LEKON_DATABASE_PATH=$db" --env "E2E_APP_PID_FILE=$state/app.self.pid" --env "E2E_LAUNCH_NONCE=$nonce")
  [ -n "$label" ] && env_args+=(--env "E2E_LABEL=$label")
  # The local Supabase stack for the sync e2e run (e2e/sync-two-macs.sh); a debug build only reads them for a loopback URL.
  local key
  for key in LEKON_SUPABASE_URL LEKON_SUPABASE_ANON_KEY LEKON_SYNC_POLL_SECONDS; do
    local value="${!key:-}"
    case "$value" in *$'\n'*|*$'\r'*) echo "  ✗ refusing a newline in $key" >&2; return 1 ;; esac
    [ -n "$value" ] && env_args+=(--env "$key=$value")
  done
  rm -f "$state/app.pid" "$state/app.self.pid"
  open -g -n --stdout "$state/app.log" --stderr "$state/app.log" "${env_args[@]}" "$app_path" || return 1
  # The app writes its pid with this launch's nonce, so a stale file from an earlier launch never matches. It is accepted only when that process runs this instance's executable.
  real_bin="$(cd "$(dirname "$bin")" && pwd -P)/$(basename "$bin")"
  for _ in $(seq 1 100); do
    if [ -s "$state/app.self.pid" ]; then
      read -r candidate seen <"$state/app.self.pid" || true
      if [ "$seen" = "$nonce" ] && [[ "$candidate" =~ ^[0-9]+$ ]] && [ "$(ps -p "$candidate" -o comm= 2>/dev/null)" = "$real_bin" ]; then pid="$candidate"; break; fi
    fi
    sleep 0.1
  done
  [ -n "$pid" ] || { echo "  ✗ the app did not report a pid that matches $real_bin" >&2; return 1; }
  echo "$pid" >"$state/app.pid"
}

harness_main "$@"
