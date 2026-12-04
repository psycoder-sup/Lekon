# Releasing Lekon

`scripts/release.sh` builds a release on the maintainer's Mac. There is no CI. Lekon is distributed outside the Mac App Store as a Developer ID signed disk image approved by Apple (see [MVP.md](MVP.md), Platform consequences), and updates itself with Sparkle. The signing step is private to the maintainer; everything else is in this repository.

## The release identity

| | Release | Development (`build-app.sh`) | Alpha (`install-alpha.sh`) |
| --- | --- | --- | --- |
| Bundle id | `app.lekon.mac` | `app.lekon.mac.dev` | `app.lekon.mac.alpha` |
| Database | `~/Library/Application Support/app.lekon.mac/lekon.sqlite` | `~/Library/Application Support/Lekon/lekon.sqlite` | same as development |
| Updates | Sparkle | never | never |
| Signature | Developer ID, hardened runtime | ad hoc | ad hoc |

The release script writes `LekonDataFolder` into the release `Info.plist`. The app and the helper both read it from the bundle they run in, so they always agree, and a development or alpha build never opens release data. `LEKON_DATABASE_PATH` still overrides it. Each build has its own bundle id, so preferences, Launch Services and Sparkle never mix. `.mac` leaves room for an iOS app later.

The bundle id is set in one place, `BUNDLE_ID` in `scripts/release.sh`; the data folder and the Sparkle keychain account follow it. `StoreLocation.releaseDataFolder` in `Sources/LekonCore/Domain.swift` must hold the same value. Do not change it after the first public release: installed copies would lose their data folder.

To move alpha data into the release app, quit both and copy `~/Library/Application Support/Lekon/lekon.sqlite` to `~/Library/Application Support/app.lekon.mac/lekon.sqlite` before the first launch.

## One-time setup

The script never sees a password or a private key.

1. **Release signer.** Distribution signing is not part of this repository. A real release needs `LEKON_RELEASE_SIGNER`, the path of an executable the maintainer keeps outside the repository, holding the signing identity and the credentials for Apple's approval. `scripts/release.sh` calls it three ways:

   | Call | Must |
   | --- | --- |
   | `<signer> check` | Exit 0 when its certificate and credentials are ready. Runs in the preflight. |
   | `<signer> app <path>/Lekon.app` | Sign every piece of code inside out with a Developer ID, the hardened runtime and a secure timestamp: Sparkle's `Autoupdate`, `Updater.app`, the framework, any dylib, `Contents/Helpers/LekonMCP`, then the app. Get the app approved by Apple and staple the ticket. |
   | `<signer> dmg <path>/Lekon-<version>.dmg` | Sign the disk image, get it approved by Apple and staple the ticket. |

   `LEKON_DRY_RUN=1` is set during `--dry-run`: the signer then signs but submits nothing to Apple. The script itself checks the result: every piece of code signed by one Developer ID team with the hardened runtime and a timestamp, and for a real release Gatekeeper (`spctl`) accepting the app and the disk image. No entitlements are used; the hardened runtime allows starting the user's `claude` program as a child process.

   A real release also needs `LEKON_TEAM_ID`, the Apple team id the signer signs with. The script checks every signature against it, and `scripts/build-mcpb.sh` writes it into the MCP bundle's launcher, which then starts only a helper signed by that team (see [The MCP bundle](#the-mcp-bundle)). The team id is not secret, since every signed copy shows it, but it is kept out of the repository with the rest of the signing setup.

   Without a signer, `--dry-run` signs ad hoc, which checks the build and the packaging but gives a disk image that runs only on the Mac that built it.

2. **Sparkle key.** Updates are signed with an EdDSA key. The private half stays in the maintainer's login keychain; the public half goes into every released app. Lekon's key lives under the keychain account `app.lekon.mac` (service `https://sparkle-project.org`). Its public half, `Qdy4lkq3XTWTYTWNFf1ftcIPYzg4P/FlOAK2gsYo6OQ=`, is `SPARKLE_PUBLIC_KEY` in `scripts/release.sh`. A real release checks that the keychain key still matches it, and the script refuses a placeholder value, because an app released with the wrong key could never accept an update.

   The first time `sign_update` signs a release, macOS may ask whether it may use the key. Choose **Always Allow**.

   Back the private key up once, and keep the file off this Mac. If the key is lost, installed copies can never be updated again and everyone must download a new disk image by hand.

   ```sh
   swift package --scratch-path /tmp/lekon-build resolve
   /tmp/lekon-build/artifacts/sparkle/Sparkle/bin/generate_keys --account app.lekon.mac -x <file>
   ```

   On another Mac, import it with `generate_keys --account app.lekon.mac -f <file>`. Do not generate a new key there: the script would stop because the public halves differ.

   A fork that releases its own build must use its own key, bundle id and feed: set `LEKON_SPARKLE_PUBLIC_KEY` and `LEKON_RELEASES_REPO`, and change `BUNDLE_ID` in the script and `StoreLocation.releaseDataFolder`.

3. **Releases and the feed.** Releases are GitHub releases of `psycoder-sup/Lekon`, tagged `v<version>` on the commit that was built. `--publish` creates that tag through the GitHub API before the release and creates the release only on that existing tag (`--verify-tag`). If the tag already exists on another commit, it stops; `LEKON_ALLOW_DIRTY` is refused with `--publish`, so the binaries always match the tagged source. The update feed is `appcast.xml` on the `appcast` branch of the same repository, which installed copies read from `https://raw.githubusercontent.com/psycoder-sup/Lekon/appcast/appcast.xml`. That URL is baked into each released app as `SUFeedURL`, so changing it later strands the copies already installed. The feed has a branch of its own so release commits never land on `main`. Create the branch once:

   ```sh
   git switch --orphan appcast && git commit --allow-empty -m "Lekon update feed" && git push origin appcast && git switch main
   ```

   Raw URLs of a private repository return 404, so the repository must be public before the first release from it.

   Copies up to 0.1.3 were released from `psycoder-sup/lekon-releases` and read `https://raw.githubusercontent.com/psycoder-sup/lekon-releases/main/app.lekon.mac/appcast.xml`. `--publish` adds every release to that feed too (`LEKON_LEGACY_FEED_REPO`), with the download in `psycoder-sup/Lekon`. An old copy updates through it once and from then on reads the new feed. Keep it on until few copies older than the first release from `psycoder-sup/Lekon` remain, then set `LEKON_LEGACY_FEED_REPO=` (empty). Never delete that feed: copies that have not updated yet still read it. `psycoder-sup/lekon-releases` also holds the releases `v0.2.1` to `v0.3.2` and the root `appcast.xml` of the earlier Lekon app (`com.lekon.app`); leave those alone.

   `scripts/appcast.py` only updates a feed it wrote for `app.lekon.mac`, and `--publish` stops before building if a feed path holds anything else.

4. **Sync configuration.** Sync (beta) works only in official releases: `scripts/release.sh` writes the production Supabase URL and publishable key into `Info.plist` from the maintainer's private configuration, a file outside the repository named by `LEKON_RELEASE_CONFIG`. [SYNC_OPERATIONS.md](SYNC_OPERATIONS.md#release-configuration) says what it holds and where it lives. Without it a `--dry-run` builds local-only, like a build from source, and a real release stops unless `LEKON_RELEASE_LOCAL_ONLY=1` says to ship without sync on purpose. Every build is scanned for secrets before signing and again inside the disk image (`scripts/release_sync.py scan`); a local-only build is also checked to hold no project URL or key.

## Cut a release

1. Raise `VERSION` (`MAJOR.MINOR.PATCH`) and commit. Optionally add `docs/release-notes/<version>.md`; it becomes the text of the GitHub release. Push the commit: the release tag points at it.
2. Run the tests: `swift test --scratch-path /tmp/lekon-build`, `python3 scripts/mcp_smoke.py /tmp/lekon-build/debug/LekonMCP`, `python3 scripts/mcpb_smoke.py /tmp/lekon-build/debug/LekonMCP` and `python3 -m unittest discover -s scripts/tests`. When sync changed, also `supabase/tests/run.sh` and `e2e/sync-two-macs.sh`.
3. Rehearse: `scripts/release.sh --dry-run`, with or without `LEKON_RELEASE_SIGNER` and `LEKON_RELEASE_CONFIG`.
4. Release: `LEKON_RELEASE_SIGNER=<path> LEKON_TEAM_ID=<team id> LEKON_RELEASE_CONFIG=<path> scripts/release.sh --publish`.

Run the script from a normal Terminal. The signer and Sparkle's tools read the keychain, and a sandboxed or non-interactive shell can leave them waiting on a prompt nobody sees. The first build after the Sparkle version changes may show a keychain prompt from `swift-package` asking for `github.com`; either answer works.

| Command | What it does |
| --- | --- |
| `scripts/release.sh --dry-run` | Build, MCP bundle, sign (ad hoc, or the signer without Apple), disk image, verify. No Sparkle signature or upload. The result is not for distribution. |
| `scripts/release.sh` | Everything except the upload. Needs the signer. Leaves `build/release/Lekon-<version>.dmg`, `build/release/Lekon-<version>.mcpb` and a feed entry in `build/release/appcast.xml`. |
| `scripts/release.sh --publish` | The same, then creates release `v<version>` with the disk image (as `Lekon-<version>.dmg` and as `Lekon.dmg`) and the MCP bundle, and pushes the updated feeds. |

The steps, in order:

1. Preflight: version, `<signer> check`, the sync configuration (or local-only), and for a real release a clean tree and the Sparkle key, and for `--publish` the pushed commit, the release tag and the feeds.
2. Release build through `scripts/build-app.sh`. It refuses to link the e2e bridge.
3. Release identity written into `Info.plist`: bundle id, version, build number, data folder, feed URL, public key, and the sync URL and publishable key (none for a local-only build). Sparkle's XPC services are removed because Lekon is not sandboxed.
4. MCP bundle through `scripts/build-mcpb.sh`, checked with `scripts/mcpb_smoke.py` against this release's helper, then copied into the app as `Contents/Resources/Lekon.mcpb` so the app's signature covers it. Then the secret scan of the app.
5. `<signer> app`, then the signature checks and Gatekeeper.
6. The disk image with an Applications shortcut, `<signer> dmg`, Gatekeeper.
7. Mount the disk image and verify the app inside it, including its copy of the MCP bundle, the secret scan again, and that a local-only build carries no sync configuration.
8. Sign the disk image with the Sparkle key and write the feed entry.
9. With `--publish`: upload the disk image and the MCP bundle first, then push the feeds, so no installed copy is offered a file that is not there yet. The disk image is uploaded twice, as `Lekon-<version>.dmg` and as a byte-identical copy `Lekon.dmg`, so `https://github.com/psycoder-sup/Lekon/releases/latest/download/Lekon.dmg` always downloads the newest release; the README and `docs/INSTALL.md` link there. The feed names only `Lekon-<version>.dmg`, whose URL never changes. A release uploaded by hand needs both names too.

## The MCP bundle

`Lekon-<version>.mcpb` installs Lekon's MCP server into Claude Desktop. The released app carries a copy as `Contents/Resources/Lekon.mcpb`, which **Settings > Assistant > Connect to Claude Desktop** opens, and each GitHub release has it as a download. Development and alpha builds carry none, so they show no button: the launcher starts the released app, not them.

The bundle deliberately holds no copy of `LekonMCP`. Claude Desktop keeps its own copy of a bundle's files, and that copy would not follow Sparkle updates. The bundle holds `mcpb/manifest.json`, an icon made from `Resources/AppIcon.icns`, and the launcher `mcpb/server/lekon-mcp`. The launcher looks at `/Applications/Lekon.app`, `~/Applications/Lekon.app`, then wherever Launch Services has the app with bundle id `app.lekon.mac`. It takes the first whose bundle id matches and whose `Contents/Helpers/LekonMCP` passes `codesign --verify` against a requirement: Apple's Developer ID anchor, the identifier `app.lekon.mac.mcp`, and in a released bundle the team id stamped from `LEKON_TEAM_ID` (built from source without it, any Developer ID team passes). Then it hands over to that helper. `LEKON_APP` names an app directly and skips the search and the check, for development. So a user installs the bundle once, and it keeps matching whatever Lekon they have. A new bundle is only needed when the manifest or the launcher changes.

- `scripts/build-mcpb.sh [directory]` builds it alone, with the version from `VERSION`. It runs the official CLI through `npx @anthropic-ai/mcpb@2.1.2` (`validate`, then `pack`), so it needs Node.js and, the first time, the network. Raise the pinned version in that script.
- `python3 scripts/mcpb_smoke.py <LekonMCP> [--bundle <file>]` runs `scripts/mcp_smoke.py` through the launcher and checks the not-installed error.
- The bundle is not signed with `mcpb sign`. That command needs the certificate and its private key as PEM files, and the signing key stays in the keychain. Claude Desktop therefore shows its usual notice that the developer is not verified. The copy inside the app is covered by the app's Developer ID signature.
- When the tool list in [MCP_CONTRACT.md](MCP_CONTRACT.md) changes, change `tools` in `mcpb/manifest.json`; `mcpb_smoke.py` fails until they agree.

## Versions

`VERSION` is the only source of a release's version. The release script stamps it into the app, and the MCP helper reports the version of the bundle it runs in. Development and alpha builds keep the fixed `0.1.0` that `scripts/build-app.sh` and `scripts/install-alpha.sh` write. The build number is the UTC time of the run (`YYYYMMDDHHMMSS`), so a later build always compares higher; Sparkle compares build numbers. `LEKON_BUILD_NUMBER` overrides it.

A released app or helper refuses a database that a newer version has already upgraded. Never rename or remove a migration identifier that has shipped.

## If something goes wrong

- **The signer fails or Gatekeeper rejects the result.** The signer should print Apple's log. The usual cause is a binary signed without the hardened runtime or timestamp.
- **A feed push fails after the upload.** The script says so and leaves its clone of that feed's repository in place. Push it by hand; until then installed copies do not see the update.
- **A bad release is out.** Delete its entry from the feeds (the `appcast` branch, and the old feed while it is in use) and push. Copies that already updated stay updated; ship a higher version to fix them.
