#!/bin/bash
# Builds Lekon-<version>.mcpb, the MCP Bundle that installs Lekon's MCP server into Claude
# Desktop with a double-click.
#
#   scripts/build-mcpb.sh [output-directory]     default: build/mcpb
#
# The bundle holds mcpb/manifest.json, the launcher mcpb/server/lekon-mcp and an icon. It holds
# no copy of the LekonMCP helper: the launcher starts the helper of the installed app. The
# version comes from the VERSION file. Needs npx (Node.js); the mcpb CLI is pinned below and
# fetched by npx, so it is not a dependency of the repository.
set -euo pipefail
cd "$(dirname "$0")/.."

MCPB_CLI="@anthropic-ai/mcpb@2.1.2"
OUT="${1:-$PWD/build/mcpb}"

die() { printf '\nbuild-mcpb.sh: %s\n' "$*" >&2; exit 1; }
mcpb() { npx --yes "$MCPB_CLI" "$@"; }

for tool in npx sips python3 unzip; do
    command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"
done
VERSION="$(tr -d '[:space:]' < VERSION)"
grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' <<<"$VERSION" || die "VERSION must be MAJOR.MINOR.PATCH, found '$VERSION'."

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
# Not "stage": release.sh keeps the app in build/release/stage.
STAGE="$OUT/mcpb-stage"
BUNDLE="$OUT/Lekon-$VERSION.mcpb"
rm -rf "$STAGE" "$BUNDLE"
mkdir -p "$STAGE/server"

# A release stamps its team id into the launcher, which then accepts only that team's helper.
if [ -n "${LEKON_TEAM_ID:-}" ]; then
    grep -qE '^[A-Z0-9]{10}$' <<<"$LEKON_TEAM_ID" || die "LEKON_TEAM_ID must be a 10-character Apple team id."
    sed "s/@LEKON_TEAM_ID@/$LEKON_TEAM_ID/" mcpb/server/lekon-mcp > "$STAGE/server/lekon-mcp"
else
    cp mcpb/server/lekon-mcp "$STAGE/server/lekon-mcp"
fi
chmod 755 "$STAGE/server/lekon-mcp"
sips -s format png -z 512 512 Resources/AppIcon.icns --out "$STAGE/icon.png" >/dev/null
python3 - "$VERSION" mcpb/manifest.json "$STAGE/manifest.json" <<'PY'
import json, sys
version, source, target = sys.argv[1:]
manifest = json.load(open(source))
manifest["version"] = version
with open(target, "w") as file:
    json.dump(manifest, file, indent=2, ensure_ascii=False)
    file.write("\n")
PY

mcpb validate "$STAGE/manifest.json"
mcpb pack "$STAGE" "$BUNDLE"

# The bundle must never carry the helper, and the launcher must stay the one from this tree.
listing="$(unzip -Z1 "$BUNDLE")"
expected="$(printf 'icon.png\nmanifest.json\nserver/lekon-mcp')"
[ "$(grep -v '/$' <<<"$listing" | sort)" = "$expected" ] || die "unexpected files in the bundle: $listing"
unzip -p "$BUNDLE" server/lekon-mcp | cmp -s - "$STAGE/server/lekon-mcp" || die "the launcher in the bundle differs from the one staged from mcpb/server/lekon-mcp."

rm -rf "$STAGE"
printf 'MCP bundle: %s\n' "$BUNDLE"
