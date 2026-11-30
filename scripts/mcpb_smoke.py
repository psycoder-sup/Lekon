#!/usr/bin/env python3
"""Checks the MCP bundle's launcher (mcpb/server/lekon-mcp).

    python3 scripts/mcpb_smoke.py <LekonMCP helper> [--bundle Lekon-<version>.mcpb]

The launcher is started the way the bundle's manifest starts it. With --bundle, the launcher
and the manifest come out of the packed bundle instead of the source tree.

1. The whole of scripts/mcp_smoke.py passes through the launcher, against a stand-in Lekon.app
   that holds the given helper.
2. With no Lekon installed, the launcher exits non-zero, says where to download Lekon on
   stderr, and writes nothing to stdout.
3. A fixed path such as /Applications/Lekon.app counts only when its bundle id matches and its
   helper's code signature meets the launcher's requirement.
4. If Launch Services knows a released Lekon on this Mac, the launcher finds it and its helper
   answers initialize and tools/list. Skipped when none is installed.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import stat
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from mcp_smoke import Client, TOOL_NAMES  # noqa: E402

DOWNLOAD = "https://github.com/psycoder-sup/Lekon/releases/latest"
HELPER = "Contents/Helpers/LekonMCP"


def unpack(bundle, target):
    with zipfile.ZipFile(bundle) as archive:
        names = {name for name in archive.namelist() if not name.endswith("/")}
        assert names == {"manifest.json", "icon.png", "server/lekon-mcp"}, names
        archive.extractall(target)
    return target


def command_wrapper(package, folder):
    """An executable that starts the server exactly as the manifest's mcp_config says."""
    manifest = json.loads((package / "manifest.json").read_text())
    config = manifest["server"]["mcp_config"]
    assert manifest["compatibility"]["platforms"] == ["darwin"], manifest["compatibility"]
    assert {tool["name"] for tool in manifest["tools"]} == TOOL_NAMES, manifest["tools"]
    assert "user_config" not in manifest and "env" not in config, manifest
    words = [config["command"], *config.get("args", [])]
    words = [word.replace("${__dirname}", str(package)) for word in words]
    wrapper = folder / "start-server"
    wrapper.write_text("#!/bin/sh\nexec " + " ".join(shlex.quote(word) for word in words) + ' "$@"\n')
    wrapper.chmod(wrapper.stat().st_mode | stat.S_IXUSR)
    return wrapper


def fake_app(folder, helper, bundle_id=None):
    app = folder / "Lekon.app"
    (app / "Contents/Helpers").mkdir(parents=True)
    (app / HELPER).symlink_to(helper)
    if bundle_id:
        with open(app / "Contents/Info.plist", "wb") as file:
            plistlib.dump({"CFBundleIdentifier": bundle_id}, file)
    return app


def environment(**changes):
    result = {key: value for key, value in os.environ.items()
              if key not in ("LEKON_APP", "LEKON_BUNDLE_ID", "LEKON_CODE_REQUIREMENT")}
    result.update(changes)
    return result


@contextlib.contextmanager
def launcher_environment(**changes):
    """mcp_smoke.Client starts the server with os.environ, so the change is made there."""
    saved = dict(os.environ)
    os.environ.clear()
    os.environ.update(environment(**changes))
    try:
        yield
    finally:
        os.environ.clear()
        os.environ.update(saved)


def run(wrapper, **changes):
    return subprocess.run([str(wrapper)], stdin=subprocess.DEVNULL, capture_output=True,
                          env=environment(**changes), timeout=30)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("helper", type=Path)
    parser.add_argument("--bundle", type=Path)
    arguments = parser.parse_args()
    helper = arguments.helper.resolve()
    assert os.access(helper, os.X_OK), f"no executable helper at {helper}"

    with tempfile.TemporaryDirectory() as temporary:
        temporary = Path(temporary).resolve()
        package = unpack(arguments.bundle, temporary / "bundle") if arguments.bundle else ROOT / "mcpb"
        wrapper = command_wrapper(package, temporary)
        missing_id = "app.lekon.mac.mcpb-smoke-not-installed"

        # 1. The full contract check, through the launcher.
        (temporary / "one").mkdir()
        app = fake_app(temporary / "one", helper)
        subprocess.run([sys.executable, str(ROOT / "scripts/mcp_smoke.py"), str(wrapper)],
                       check=True, env=environment(LEKON_APP=str(app)), timeout=300)
        print("launcher: mcp_smoke.py passes through the launcher")

        # 2. Not installed. The home folder is empty so ~/Applications holds nothing either.
        (temporary / "home").mkdir()
        result = run(wrapper, LEKON_BUNDLE_ID=missing_id, HOME=str(temporary / "home"))
        assert result.returncode != 0, result
        assert result.stdout == b"", result.stdout
        assert b"not installed" in result.stderr and DOWNLOAD.encode() in result.stderr, result.stderr
        result = run(wrapper, LEKON_APP=str(temporary / "nowhere/Lekon.app"))
        assert result.returncode != 0 and result.stdout == b"", result
        assert b"LEKON_APP" in result.stderr, result.stderr
        print("launcher: not installed -> non-zero exit, empty stdout, stderr names the download")

        # 3. ~/Applications/Lekon.app is used only when its bundle id matches and its helper's
        # signature meets the launcher's requirement. The stand-in helper is an ad hoc signed copy
        # with the release helper's identifier, so it fails the Developer ID requirement and passes
        # one that names only the identifier.
        applications = temporary / "home/Applications"
        applications.mkdir()
        fake_app(applications, helper, bundle_id="com.lekon.app")
        signed = applications / "Lekon.app" / HELPER
        signed.unlink()
        signed.write_bytes(helper.read_bytes())
        signed.chmod(0o755)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--identifier", "app.lekon.mac.mcp", str(signed)],
                       check=True, capture_output=True, timeout=60)
        result = run(wrapper, LEKON_BUNDLE_ID=missing_id, HOME=str(temporary / "home"))
        assert result.returncode != 0 and result.stdout == b"", result
        assert b"not installed" in result.stderr, result.stderr
        (applications / "Lekon.app/Contents/Info.plist").unlink()
        with open(applications / "Lekon.app/Contents/Info.plist", "wb") as file:
            plistlib.dump({"CFBundleIdentifier": missing_id}, file)
        result = run(wrapper, LEKON_BUNDLE_ID=missing_id, HOME=str(temporary / "home"))
        assert result.returncode != 0 and result.stdout == b"", result
        assert b"not signed by Lekon's developer" in result.stderr and DOWNLOAD.encode() in result.stderr, result.stderr
        with launcher_environment(LEKON_BUNDLE_ID=missing_id, HOME=str(temporary / "home"),
                                  LEKON_CODE_REQUIREMENT='identifier "app.lekon.mac.mcp"'):
            Client(wrapper, temporary / "fallback.sqlite", name="mcpb-smoke").close()
        print("launcher: fixed path ignored for another app's bundle id or an untrusted signature, used for a trusted one")

        # 4. The released app on this Mac, when there is one. Its database is never opened:
        # Client points the helper at a temporary one.
        probe = subprocess.run(
            ["/usr/bin/osascript", "-l", "JavaScript", "-e",
             'ObjC.import("AppKit"); var u = $.NSWorkspace.sharedWorkspace'
             '.URLForApplicationWithBundleIdentifier("app.lekon.mac"); u.isNil() ? "" : u.path.js'],
            capture_output=True, text=True, timeout=30)
        installed = probe.stdout.strip()
        if installed and os.access(Path(installed) / HELPER, os.X_OK):
            with launcher_environment():
                client = Client(wrapper, temporary / "installed.sqlite", name="mcpb-smoke")
                try:
                    names = {tool["name"] for tool in client.request("tools/list")["tools"]}
                finally:
                    client.close()
            assert names, names
            print(f"launcher: found {installed}, initialize and tools/list answer ({len(names)} tools)")
        else:
            print("launcher: no released Lekon on this Mac, Launch Services check skipped")

    print("mcpb smoke passed")


if __name__ == "__main__":
    main()
