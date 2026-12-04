#!/bin/bash
# Builds a Lekon release: the app in a disk image, with a Sparkle signature for the update feed,
# and the MCP bundle (Lekon-<version>.mcpb) that connects Claude Desktop to the installed app.
#
#   scripts/release.sh             build, sign, disk image, MCP bundle, Sparkle signature
#   scripts/release.sh --dry-run   build, sign, disk image, MCP bundle, verify. No Sparkle
#                                  signature or upload, and the signer (if any) is told not to
#                                  submit anything to Apple. Needs no credentials.
#   scripts/release.sh --publish   the full release, then create the GitHub release with the
#                                  disk image (as Lekon-<version>.dmg and as Lekon.dmg) and the
#                                  MCP bundle and add the disk image to the update feed
#
# Distribution signing is not in this repository. A real release needs LEKON_RELEASE_SIGNER,
# an executable kept outside the repository that signs with a Developer ID and gets Apple's
# approval for the app and the disk image. docs/RELEASING.md describes what it must do. Without
# it, --dry-run signs ad hoc, which is enough to check the build but not to distribute it.
#
# Sync (beta) is configured only in official releases: the Supabase project URL and publishable key
# come from the maintainer's private configuration, a file outside the repository named by
# LEKON_RELEASE_CONFIG (docs/SYNC_OPERATIONS.md, "Release configuration"). Without it a dry run
# builds local-only, exactly like a build from source. A real release needs it, or
# LEKON_RELEASE_LOCAL_ONLY=1 to ship without sync on purpose. Every build is scanned for secrets
# (the service role key, the database password, the Turnstile secret) before signing and again
# in the disk image.
#
# The version comes from the VERSION file. The build number is the UTC time of the run, so a
# later release always has a higher one. docs/RELEASING.md covers the one-time setup.
#
# Environment:
#   LEKON_RELEASE_SIGNER      executable that signs the app and the disk image for distribution
#   LEKON_TEAM_ID             Apple team id the signer signs with. Required for a real release: the
#                             signatures are checked against it, and the MCP bundle's launcher
#                             accepts only that team's helper
#   LEKON_BUILD_NUMBER        build number (default: UTC date and time, YYYYMMDDHHMMSS)
#   LEKON_RELEASES_REPO       repository the GitHub release is created in (default: psycoder-sup/Lekon)
#   LEKON_FEED_BRANCH         branch of that repository the feed is served from (default: appcast)
#   LEKON_APPCAST_PATH        path of the feed on that branch (default: appcast.xml)
#   LEKON_LEGACY_FEED_REPO    repository of the feed that copies up to 0.1.3 read; each release is
#                             added there too (default: psycoder-sup/lekon-releases; empty to stop)
#   LEKON_SPARKLE_PUBLIC_KEY  public EdDSA key written into the app (default: the value below)
#   LEKON_SPARKLE_ACCOUNT     keychain account of the Sparkle private key (default: the bundle id)
#   LEKON_RELEASE_CONFIG      the private sync configuration file (outside the repository)
#   LEKON_RELEASE_LOCAL_ONLY=1  a real release without sync, on purpose (no LEKON_RELEASE_CONFIG)
#   LEKON_ALLOW_DIRTY=1       allow a release without --publish from a tree with uncommitted changes
#   SCRATCH_PATH              SwiftPM scratch path (default: /tmp/lekon-build)
set -euo pipefail
cd "$(dirname "$0")/.."

SIGNER="${LEKON_RELEASE_SIGNER:-}"
RELEASES_REPO="${LEKON_RELEASES_REPO:-psycoder-sup/Lekon}"
FEED_BRANCH="${LEKON_FEED_BRANCH:-appcast}"
APPCAST_PATH="${LEKON_APPCAST_PATH:-appcast.xml}"
# Released copies up to 0.1.3 read this feed, baked into them as SUFeedURL. Keep adding releases to
# it until those copies have updated past 0.1.3. ${VAR-default}: an empty value turns it off.
LEGACY_FEED_REPO="${LEKON_LEGACY_FEED_REPO-psycoder-sup/lekon-releases}"
LEGACY_FEED_BRANCH="main"
LEGACY_APPCAST_PATH="app.lekon.mac/appcast.xml"
# The release identity. The data folder and the Sparkle keychain account follow it.
# StoreLocation.releaseDataFolder in Sources/LekonCore/Domain.swift must be the same value.
BUNDLE_ID="app.lekon.mac"
DATA_FOLDER="$BUNDLE_ID"
# Public half of Lekon's Sparkle key (keychain account app.lekon.mac). Every installed copy trusts only
# this key, so it must never change. See docs/RELEASING.md.
SPARKLE_PUBLIC_KEY="${LEKON_SPARKLE_PUBLIC_KEY:-Qdy4lkq3XTWTYTWNFf1ftcIPYzg4P/FlOAK2gsYo6OQ=}"
SPARKLE_ACCOUNT="${LEKON_SPARKLE_ACCOUNT:-$BUNDLE_ID}"
MINIMUM_SYSTEM="14.0"
export SCRATCH_PATH="${SCRATCH_PATH:-/tmp/lekon-build}"
OUT="$PWD/build/release"
APP="$OUT/stage/Lekon.app"
FEED_URL="https://raw.githubusercontent.com/$RELEASES_REPO/$FEED_BRANCH/$APPCAST_PATH"

step() { printf '\n== %s\n' "$*"; }
die() { printf '\nrelease.sh: %s\n' "$*" >&2; exit 1; }

dry_run=0
publish=0
for argument in "$@"; do
    case "$argument" in
        --dry-run) dry_run=1 ;;
        --publish) publish=1 ;;
        -h|--help) sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown argument $argument. Use --dry-run, --publish or --help." ;;
    esac
done
[ "$dry_run" -eq 0 ] || [ "$publish" -eq 0 ] || die "--dry-run and --publish cannot be combined."
# A published release must be built from exactly the commit its tag names.
[ "$publish" -eq 0 ] || [ "${LEKON_ALLOW_DIRTY:-0}" != "1" ] || die "LEKON_ALLOW_DIRTY cannot be used with --publish."
export LEKON_DRY_RUN="$dry_run"

# Everything that can fail in seconds is checked before the build and the signer's wait.
step "Preflight"
for tool in swift codesign hdiutil ditto plutil nm python3 security npx sips unzip spctl; do
    command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"
done
if [ -n "${LEKON_E2E_BRIDGE:-}" ] && [ "${LEKON_E2E_BRIDGE}" != "0" ]; then
    die "LEKON_E2E_BRIDGE is set, which would link the e2e bridge into the release. Unset it."
fi
[ -f VERSION ] || die "no VERSION file."
VERSION="$(tr -d '[:space:]' < VERSION)"
grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' <<<"$VERSION" || die "VERSION must be MAJOR.MINOR.PATCH, found '$VERSION'."
BUILD_NUMBER="${LEKON_BUILD_NUMBER:-$(date -u +%Y%m%d%H%M%S)}"
grep -qE '^[0-9]+$' <<<"$BUILD_NUMBER" || die "the build number must be digits only, found '$BUILD_NUMBER'."
DMG="$OUT/Lekon-$VERSION.dmg"
MCPB="$OUT/Lekon-$VERSION.mcpb"
# The same disk image under a name that does not change, so releases/latest/download/Lekon.dmg
# always serves the newest release. The feed keeps the versioned name.
LATEST_DMG="$OUT/Lekon.dmg"
LATEST_URL="https://github.com/$RELEASES_REPO/releases/latest/download/Lekon.dmg"
DOWNLOAD_URL="https://github.com/$RELEASES_REPO/releases/download/v$VERSION/Lekon-$VERSION.dmg"
printf 'Lekon %s (build %s)\n' "$VERSION" "$BUILD_NUMBER"

if [ -n "$SIGNER" ]; then
    [ -x "$SIGNER" ] || die "LEKON_RELEASE_SIGNER is not an executable file: $SIGNER"
    "$SIGNER" check || die "the release signer is not ready: $SIGNER check failed."
    printf 'Signer: %s\n' "$SIGNER"
    if [ "$dry_run" -eq 0 ] && [ -z "${LEKON_TEAM_ID:-}" ]; then
        die "a release needs LEKON_TEAM_ID, the team id the signer signs with. See docs/RELEASING.md."
    fi
elif [ "$dry_run" -eq 1 ]; then
    printf 'No LEKON_RELEASE_SIGNER: signing ad hoc. The result runs only on this Mac.\n'
else
    die "a release needs LEKON_RELEASE_SIGNER. See docs/RELEASING.md, or use --dry-run."
fi

# Sync: the private configuration, checked now; it is written into the app after the build.
RELEASE_CONFIG="${LEKON_RELEASE_CONFIG:-}"
if [ -n "$RELEASE_CONFIG" ]; then
    [ "${LEKON_RELEASE_LOCAL_ONLY:-0}" != "1" ] || die "LEKON_RELEASE_CONFIG and LEKON_RELEASE_LOCAL_ONLY=1 contradict each other. Unset one."
    SYNC_HOST="$(python3 scripts/release_sync.py check "$RELEASE_CONFIG")" || die "the release configuration is not usable. See docs/SYNC_OPERATIONS.md."
    printf 'Sync: official release configuration for %s\n' "$SYNC_HOST"
elif [ "$dry_run" -eq 1 ] || [ "${LEKON_RELEASE_LOCAL_ONLY:-0}" = "1" ]; then
    printf 'Sync: local-only. No LEKON_RELEASE_CONFIG, so this build has no sync server, like a build from source.\n'
else
    die "a release needs LEKON_RELEASE_CONFIG (the private sync configuration), or LEKON_RELEASE_LOCAL_ONLY=1 to ship without sync. See docs/SYNC_OPERATIONS.md."
fi
# --local-only also refuses any project URL or key in the bundle.
scan_flags=()
[ -n "$RELEASE_CONFIG" ] || scan_flags=(--local-only)

if [ "$dry_run" -eq 1 ]; then
    printf 'Dry run: no Sparkle signature or upload.\n'
    case "$SPARKLE_PUBLIC_KEY" in REPLACE_*) printf 'Sparkle public key is a placeholder, so this build never checks for updates.\n' ;; esac
else
    if [ -n "$(git status --porcelain)" ] && [ "${LEKON_ALLOW_DIRTY:-0}" != "1" ]; then
        die "the working tree has uncommitted changes. Commit them, or set LEKON_ALLOW_DIRTY=1 (not with --publish)."
    fi
    case "$SPARKLE_PUBLIC_KEY" in
        REPLACE_*) die "SPARKLE_PUBLIC_KEY is still a placeholder. An app released with it could never verify an update. See docs/RELEASING.md." ;;
    esac
    security find-generic-password -s "https://sparkle-project.org" -a "$SPARKLE_ACCOUNT" >/dev/null 2>&1 \
        || die "no Sparkle private key for account '$SPARKLE_ACCOUNT' in the login keychain. See docs/RELEASING.md."
fi

# Exits unless gh can push to the branch of the repository and the feed there, if any, is this app's.
check_feed() {
    local repo="$1" branch="$2" path="$3" permission existing
    permission="$(gh repo view "$repo" --json viewerPermission --jq .viewerPermission 2>/dev/null)" \
        || die "gh cannot see $repo. Check 'gh auth status'."
    case "$permission" in
        ADMIN|MAINTAIN|WRITE) ;;
        *) die "the active gh account has $permission access to $repo and cannot publish there." ;;
    esac
    gh api "repos/$repo/branches/$branch" >/dev/null 2>&1 \
        || die "$repo has no branch $branch for the feed. Create it once as docs/RELEASING.md describes."
    # A feed that belongs to another app must not be handed this one's updates.
    existing="$(mktemp -t lekon-appcast)"
    if gh api "repos/$repo/contents/$path?ref=$branch" -H "Accept: application/vnd.github.raw" > "$existing" 2>/dev/null; then
        python3 scripts/appcast.py check --feed "$existing" --bundle-id "$BUNDLE_ID" || die "$repo/$path is not this app's feed."
    fi
    rm -f "$existing"
}

# Prints the commit the tag v<version> names in the releases repository, or nothing if there is no such tag.
remote_tag_commit() {
    local kind sha
    read -r kind sha < <(gh api "repos/$RELEASES_REPO/git/ref/tags/v$VERSION" --jq '"\(.object.type) \(.object.sha)"' 2>/dev/null) || return 0
    # An annotated tag points at a tag object; peel it to the commit.
    while [ "$kind" = "tag" ]; do
        read -r kind sha < <(gh api "repos/$RELEASES_REPO/git/tags/$sha" --jq '"\(.object.type) \(.object.sha)"') || die "could not read tag v$VERSION."
    done
    [ "$kind" = "commit" ] || die "tag v$VERSION in $RELEASES_REPO points at a $kind, not a commit."
    printf '%s\n' "$sha"
}

if [ "$publish" -eq 1 ]; then
    for tool in gh git xmllint; do
        command -v "$tool" >/dev/null 2>&1 || die "missing tool for --publish: $tool"
    done
    COMMIT="$(git rev-parse HEAD)"
    # The release tag points at the commit that was built, so that commit must be on GitHub.
    gh api "repos/$RELEASES_REPO/commits/$COMMIT" >/dev/null 2>&1 || die "$COMMIT is not on $RELEASES_REPO. Push it first."
    if gh release view "v$VERSION" --repo "$RELEASES_REPO" >/dev/null 2>&1; then
        die "$RELEASES_REPO already has a release v$VERSION. Raise VERSION."
    fi
    # A tag left from an earlier attempt is reused only when it names this commit.
    tag_commit="$(remote_tag_commit)"
    if [ -n "$tag_commit" ] && [ "$tag_commit" != "$COMMIT" ]; then
        die "$RELEASES_REPO already has a tag v$VERSION on $tag_commit, not on $COMMIT. Raise VERSION or delete that tag."
    fi
    check_feed "$RELEASES_REPO" "$FEED_BRANCH" "$APPCAST_PATH"
    [ -z "$LEGACY_FEED_REPO" ] || check_feed "$LEGACY_FEED_REPO" "$LEGACY_FEED_BRANCH" "$LEGACY_APPCAST_PATH"
    printf 'Publish to: %s (feed %s)\n' "$RELEASES_REPO" "$FEED_URL"
    [ -z "$LEGACY_FEED_REPO" ] || printf 'Also adding it to the feed of copies up to 0.1.3: %s/%s\n' "$LEGACY_FEED_REPO" "$LEGACY_APPCAST_PATH"
fi

step "Build"
rm -rf "$OUT"
mkdir -p "$OUT/stage"
CONFIGURATION=release APP_PATH="$APP" ./scripts/build-app.sh
SPARKLE_BIN="$SCRATCH_PATH/artifacts/sparkle/Sparkle/bin"
HELPER="$APP/Contents/Helpers/LekonMCP"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
[ -x "$HELPER" ] || die "the build has no MCP helper at $HELPER."
[ -d "$SPARKLE/Versions/B" ] || die "the build has no Sparkle.framework at $SPARKLE."
if nm "$APP/Contents/MacOS/LekonApp" 2>/dev/null | grep "E2EBridge" >/dev/null; then
    die "the app binary contains the e2e bridge."
fi

if [ "$dry_run" -eq 0 ]; then
    # The app can only verify updates signed by the private half of the key it carries.
    keychain_key="$("$SPARKLE_BIN/generate_keys" --account "$SPARKLE_ACCOUNT" -p)" || die "could not read the Sparkle public key from the keychain."
    [ "$keychain_key" = "$SPARKLE_PUBLIC_KEY" ] || die "SPARKLE_PUBLIC_KEY does not match the keychain key for account '$SPARKLE_ACCOUNT' ($keychain_key)."
fi

step "Release identity"
PLIST="$APP/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$PLIST"
plutil -replace LSMinimumSystemVersion -string "$MINIMUM_SYSTEM" "$PLIST"
plutil -replace LekonDataFolder -string "$DATA_FOLDER" "$PLIST"
plutil -replace SUFeedURL -string "$FEED_URL" "$PLIST"
plutil -replace SUPublicEDKey -string "$SPARKLE_PUBLIC_KEY" "$PLIST"
if [ -n "$RELEASE_CONFIG" ]; then
    python3 scripts/release_sync.py apply "$RELEASE_CONFIG" "$PLIST" || die "could not write the sync configuration."
else
    python3 scripts/release_sync.py clear "$PLIST"
fi
plutil -lint "$PLIST" >/dev/null
printf 'Bundle id %s, data in ~/Library/Application Support/%s, feed %s\n' "$BUNDLE_ID" "$DATA_FOLDER" "$FEED_URL"
# Lekon is not sandboxed, so Sparkle's XPC services are never used.
rm -rf "$SPARKLE/Versions/B/XPCServices" "$SPARKLE/XPCServices"

step "MCP bundle"
# The bundle carries a launcher, not the helper: the launcher starts the installed app's helper.
# It is not signed with mcpb sign. The copy inside the app is covered by the app's signature, so
# it goes in before signing. Built this early so a failure does not cost the signer's wait.
./scripts/build-mcpb.sh "$OUT"
[ -f "$MCPB" ] || die "build-mcpb.sh did not produce $MCPB."
python3 scripts/mcpb_smoke.py "$HELPER" --bundle "$MCPB"
# Settings > Assistant > Connect to Claude Desktop opens this copy.
cp "$MCPB" "$APP/Contents/Resources/Lekon.mcpb"

step "Secret scan"
# Before signing, so a secret never reaches the signer or Apple. Repeated on the app in the disk image.
python3 scripts/release_sync.py scan "$APP" ${scan_flags[@]+"${scan_flags[@]}"} || die "the build holds a secret or, for a local-only build, a project URL or key."

# Checks the signature of the app and of each piece of code in it. A distribution build must be
# signed by one Developer ID team, with the hardened runtime and a secure timestamp throughout.
verify_app() {
    local app="$1" code details team="" code_team
    codesign --verify --deep --strict --verbose=2 "$app"
    [ -n "$SIGNER" ] || return 0
    for code in "$app" "$app/Contents/Helpers/LekonMCP" "$app/Contents/Frameworks/Sparkle.framework" \
        "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"; do
        details="$(codesign --display --verbose=4 "$code" 2>&1)"
        grep -q '^Authority=Developer ID Application: ' <<<"$details" || die "$code is not signed with a Developer ID."
        code_team="$(sed -n 's/^TeamIdentifier=//p' <<<"$details")"
        [ -n "$team" ] || team="${LEKON_TEAM_ID:-$code_team}"
        [ "$code_team" = "$team" ] || die "$code is signed by team $code_team, expected $team."
        grep -qE '^CodeDirectory .*flags=0x[0-9a-f]+\(.*runtime.*\)' <<<"$details" || die "$code is signed without the hardened runtime."
        grep -q '^Timestamp=' <<<"$details" || die "$code has no secure timestamp."
    done
}

step "Sign the app"
if [ -n "$SIGNER" ]; then
    "$SIGNER" app "$APP" || die "the signer failed on $APP."
else
    codesign --force --sign - "$HELPER"
    codesign --force --deep --sign - "$APP"
fi
verify_app "$APP"
if [ "$dry_run" -eq 0 ]; then
    spctl --assess --type execute --verbose=2 "$APP" || die "Gatekeeper rejects $APP."
fi

step "Disk image"
DMG_ROOT="$OUT/dmg"
mkdir -p "$DMG_ROOT"
ditto "$APP" "$DMG_ROOT/Lekon.app"
ln -s /Applications "$DMG_ROOT/Applications"
hdiutil create -volname "Lekon" -srcfolder "$DMG_ROOT" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$DMG_ROOT"
if [ -n "$SIGNER" ]; then
    "$SIGNER" dmg "$DMG" || die "the signer failed on $DMG."
    codesign --verify --strict --verbose=2 "$DMG"
fi
if [ "$dry_run" -eq 0 ]; then
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG" || die "Gatekeeper rejects $DMG."
fi

step "Verify the disk image"
MOUNT="$(mktemp -d -t lekon-dmg)"
detach() { hdiutil detach "$MOUNT" -quiet 2>/dev/null || true; rmdir "$MOUNT" 2>/dev/null || true; }
trap detach EXIT
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MOUNT" >/dev/null
[ "$(readlink "$MOUNT/Applications")" = "/Applications" ] || die "the disk image has no Applications shortcut."
verify_app "$MOUNT/Lekon.app"
[ "$(plutil -extract CFBundleVersion raw "$MOUNT/Lekon.app/Contents/Info.plist")" = "$BUILD_NUMBER" ] || die "the disk image holds a different build."
cmp -s "$MCPB" "$MOUNT/Lekon.app/Contents/Resources/Lekon.mcpb" || die "the app in the disk image does not hold this release's MCP bundle."
python3 scripts/release_sync.py scan "$MOUNT/Lekon.app" ${scan_flags[@]+"${scan_flags[@]}"} || die "the app in the disk image holds a secret."
if [ -z "$RELEASE_CONFIG" ]; then
    ! plutil -extract LekonSupabaseURL raw "$MOUNT/Lekon.app/Contents/Info.plist" >/dev/null 2>&1 || die "a local-only build carries a sync configuration."
    printf 'Local-only: the app has no sync server and shows "Sync is available in official Lekon releases."\n'
else
    plutil -extract LekonSupabaseURL raw "$MOUNT/Lekon.app/Contents/Info.plist" >/dev/null || die "the app in the disk image lost its sync configuration."
fi
if [ "$dry_run" -eq 0 ]; then
    spctl --assess --type execute --verbose=2 "$MOUNT/Lekon.app" || die "Gatekeeper rejects the app in the disk image."
fi
detach
trap - EXIT

if [ "$dry_run" -eq 1 ]; then
    printf '\nDry run complete: %s\nNot approved by Apple, so Gatekeeper rejects it on another Mac. Do not distribute it.\nMCP bundle: %s\n' "$DMG" "$MCPB"
    exit 0
fi

step "Sparkle signature"
# Reads the private key from the login keychain. If nothing happens here, look for a keychain prompt.
ED_SIGNATURE="$("$SPARKLE_BIN/sign_update" --account "$SPARKLE_ACCOUNT" -p "$DMG")"
[ -n "$ED_SIGNATURE" ] || die "sign_update returned no signature."
"$SPARKLE_BIN/sign_update" --account "$SPARKLE_ACCOUNT" --verify "$DMG" "$ED_SIGNATURE" || die "the Sparkle signature does not verify."
DMG_LENGTH="$(stat -f %z "$DMG")"
appcast_item() {
    python3 scripts/appcast.py add --feed "$1" --bundle-id "$BUNDLE_ID" --version "$VERSION" --build "$BUILD_NUMBER" \
        --url "$DOWNLOAD_URL" --length "$DMG_LENGTH" --signature "$ED_SIGNATURE" --minimum-system "$MINIMUM_SYSTEM"
}
# A local copy of the feed entry, for a release that is uploaded by hand.
appcast_item "$OUT/appcast.xml"
printf 'Signature: %s\nFeed entry: %s\n' "$ED_SIGNATURE" "$OUT/appcast.xml"

if [ "$publish" -eq 0 ]; then
    printf '\nRelease built: %s\nMCP bundle: %s\nNot uploaded. Run with --publish to upload them to %s.\n' "$DMG" "$MCPB" "$RELEASES_REPO"
    exit 0
fi

# Adds this release to the feed on a branch of a repository and pushes it.
push_feed() {
    local repo="$1" branch="$2" path="$3" clone
    clone="$(mktemp -d -t lekon-feed)"
    gh repo clone "$repo" "$clone" -- --depth 1 --branch "$branch" --quiet
    mkdir -p "$(dirname "$clone/$path")"
    appcast_item "$clone/$path"
    xmllint --noout "$clone/$path"
    git -C "$clone" add "$path"
    git -C "$clone" commit --quiet -m "Lekon $VERSION ($BUILD_NUMBER)"
    git -C "$clone" push --quiet origin "HEAD:$branch" \
        || die "the release v$VERSION is uploaded, but the push of $repo/$path failed. Push $clone by hand, or installed copies will not see this update."
    rm -rf "$clone"
}

step "Publish"
NOTES="docs/release-notes/$VERSION.md"
if [ -f "$NOTES" ]; then notes_arguments=(--notes-file "$NOTES"); else notes_arguments=(--notes "Lekon $VERSION"); fi
# The download exists before the feed names it, so no installed copy is offered a missing file.
# Create the tag on the built commit first, and let the release only use an existing tag, so the
# binaries can never be published under a tag that names other source.
tag_commit="$(remote_tag_commit)"
if [ -z "$tag_commit" ]; then
    gh api "repos/$RELEASES_REPO/git/refs" -f ref="refs/tags/v$VERSION" -f sha="$COMMIT" >/dev/null || die "could not create tag v$VERSION in $RELEASES_REPO."
    tag_commit="$(remote_tag_commit)"
fi
[ "$tag_commit" = "$COMMIT" ] || die "tag v$VERSION in $RELEASES_REPO names $tag_commit, not the built commit $COMMIT."
# gh uploads a file under its own name (a '#label' only sets the display label), so the stable name needs a copy.
cp "$DMG" "$LATEST_DMG"
cmp -s "$DMG" "$LATEST_DMG" || die "the copy $LATEST_DMG differs from $DMG."
gh release create "v$VERSION" "$DMG" "$LATEST_DMG" "$MCPB" --repo "$RELEASES_REPO" --verify-tag --title "Lekon $VERSION" "${notes_arguments[@]}"
push_feed "$RELEASES_REPO" "$FEED_BRANCH" "$APPCAST_PATH"
[ -z "$LEGACY_FEED_REPO" ] || push_feed "$LEGACY_FEED_REPO" "$LEGACY_FEED_BRANCH" "$LEGACY_APPCAST_PATH"
printf '\nPublished Lekon %s\nDownload: %s\nLatest download: %s\nMCP bundle: %s\nFeed: %s\n' "$VERSION" "$DOWNLOAD_URL" "$LATEST_URL" "${DOWNLOAD_URL%.dmg}.mcpb" "$FEED_URL"
