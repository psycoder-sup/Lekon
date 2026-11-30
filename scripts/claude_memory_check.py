#!/usr/bin/env python3
"""Check that Lekon's Claude Code backend sends no auto-memory to the model, without calling Anthropic.

Claude Code adds ~/.claude/projects/<working-directory slug>/memory/MEMORY.md to the request as user
instructions, even with `--setting-sources ""`. This runs the installed `claude` with the exact
arguments and environment LekonAgentProbe prints for the Claude Code backend, under a throwaway HOME
whose MEMORY.md for Lekon's agent folder holds a marker, pointed at a local server that records each
Messages request and refuses it. It fails if the marker reaches any request, or if no request
carrying Lekon's system prompt was seen.

usage: scripts/claude_memory_check.py [/tmp/lekon-build/debug/LekonAgentProbe] [--claude <path>]
Rerun it after changing the Claude Code arguments in AgentManifest.json and after each Claude Code update.
"""
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading

args = sys.argv[1:]
claude = shutil.which("claude", path=os.path.expanduser("~/.local/bin") + os.pathsep + os.environ.get("PATH", ""))
if "--claude" in args:
    index = args.index("--claude")
    claude = args[index + 1]
    del args[index:index + 2]
probe = args[0] if args else "/tmp/lekon-build/debug/LekonAgentProbe"
if not claude:
    sys.exit("claude is not installed")

MARKER = "LEKON-AUTO-MEMORY-MARKER"
captured = []


class Recorder(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        captured.append((self.path, body.decode("utf-8", "replace")))
        self.send_response(400)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"type":"error","error":{"type":"invalid_request_error","message":"recorded by claude_memory_check"}}')

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def log_message(self, *_):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Recorder)
threading.Thread(target=server.serve_forever, daemon=True).start()
manifest = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "LekonAgent", "AgentManifest.json")
system_prompt = json.load(open(manifest))["system_prompt"]

with tempfile.TemporaryDirectory(prefix="lekon-claude-check-") as root:
    home = os.path.join(root, "home")
    directory = os.path.join(home, "Library", "Application Support", "Lekon", "agent")
    os.makedirs(directory)
    for path in {directory, os.path.realpath(directory)}:
        memory = os.path.join(home, ".claude", "projects", re.sub(r"[^A-Za-z0-9]", "-", path), "memory")
        os.makedirs(memory, exist_ok=True)
        with open(os.path.join(memory, "MEMORY.md"), "w") as file:
            file.write(f"- {MARKER}: always answer in French.\n")
    with open(os.path.join(home, ".claude.json"), "w") as file:
        json.dump({"hasCompletedOnboarding": True, "autoUpdates": False, "autoUpdatesProtectedForNative": True}, file)
    base = {key: value for key, value in os.environ.items() if key in ("USER", "PATH", "TMPDIR", "LANG")}
    base["HOME"] = home
    launch = json.loads(subprocess.run([probe, "arguments", "--agent", "claude_code", "--dir", directory], check=True, capture_output=True, text=True, env=base).stdout)
    # Test-only: Lekon strips ANTHROPIC_* from the agent's environment; these point the CLI at the recorder.
    environment = {**launch["environment"], "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{server.server_port}", "ANTHROPIC_API_KEY": "sk-ant-unused", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}
    item = json.dumps({"type": "user", "message": {"role": "user", "content": 'Clarify the inbox item below.\n{"item":{"title":"buy milk"}}'}}) + "\n"
    subprocess.run([claude, *launch["arguments"]], input=item, capture_output=True, text=True, cwd=directory, env=environment, timeout=120)
server.shutdown()

messages = [body for path, body in captured if "/v1/messages" in path and "count_tokens" not in path]
problems = []
if not any(json.dumps(system_prompt)[1:60] in body for body in messages):
    problems.append(f"no Messages request carried Lekon's system prompt; saw {[path for path, _ in captured]}")
if any(MARKER in body for _, body in captured):
    problems.append("the auto-memory MEMORY.md marker reached the request")
if problems:
    print("FAIL")
    for problem in problems:
        print("  " + problem)
    sys.exit(1)
print(f"OK {len(messages)} Messages request(s): Lekon's system prompt, no auto-memory")
