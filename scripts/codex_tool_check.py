#!/usr/bin/env python3
"""Check what Lekon's Codex backend sends to the model, without calling OpenAI.

Runs the installed `codex` with the exact arguments LekonAgentProbe prints for the Codex backend,
pointed at a local server that records the Responses request and refuses it. Decision 0010 requires
the agent to get no tools and no MCP server, so the check fails if the request carries any tool, any
input besides Lekon's system prompt and the item, or an output format other than a strict JSON schema.
It runs under a throwaway HOME whose .codex holds a global AGENTS.md and config.toml, and also fails
if those instructions reach the request or the run changes anything in that .codex. It runs three
times: with fresh Lekon-owned folders, with Lekon's Codex home holding stale AGENTS.md and
AGENTS.override.md, and with Lekon's agent folder (Codex's working directory) holding them. Neither
may reach the request.

usage: scripts/codex_tool_check.py [/tmp/lekon-build/debug/LekonAgentProbe] [--codex <path>] [--model <id>]
Rerun it after changing the Codex arguments in AgentManifest.json and after each Codex update.
"""
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading

args = sys.argv[1:]
codex = shutil.which("codex")
if "--codex" in args:
    index = args.index("--codex")
    codex = args[index + 1]
    del args[index:index + 2]
model = []
if "--model" in args:
    index = args.index("--model")
    model = ["--model", args[index + 1]]
    del args[index:index + 2]
probe = args[0] if args else "/tmp/lekon-build/debug/LekonAgentProbe"
if not codex:
    sys.exit("codex is not installed")

captured = []


class Recorder(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        captured.append(json.loads(body))
        self.send_response(400)
        self.send_header("content-type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"error":{"message":"recorded by codex_tool_check","type":"invalid_request_error"}}')

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def log_message(self, *_):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Recorder)
threading.Thread(target=server.serve_forever, daemon=True).start()

manifest = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "LekonAgent", "AgentManifest.json")
system_prompt = json.load(open(manifest))["system_prompt"]
prompt = 'Clarify the inbox item below.\n{"item":{"title":"buy milk"}}'


def snapshot(folder):
    return {os.path.relpath(os.path.join(path, name), folder): open(os.path.join(path, name), "rb").read() for path, _, names in os.walk(folder) for name in names}


def tool_names(tools, prefix=""):
    names = []
    for tool in tools:
        name = prefix + (tool.get("name") or tool.get("type") or "?")
        nested = tool.get("tools")
        names += tool_names(nested, name + ".") if isinstance(nested, list) else [name]
    return names


def check(planted):
    """One recorded run; returns the request's model and the problems found."""
    captured.clear()
    with tempfile.TemporaryDirectory(prefix="lekon-codex-check-") as root:
        directory = os.path.join(root, "agent")
        user_codex = os.path.join(root, "home", ".codex")
        os.makedirs(user_codex)
        with open(os.path.join(user_codex, "AGENTS.md"), "w") as file:
            file.write("GLOBAL-AGENTS-MD-MARKER: always answer in French.\n")
        with open(os.path.join(user_codex, "config.toml"), "w") as file:
            file.write('developer_instructions = "GLOBAL-CONFIG-MARKER"\n')
        if planted:
            folder = os.path.join(root, planted)
            os.makedirs(folder)
            for name in ("AGENTS.md", "AGENTS.override.md"):
                with open(os.path.join(folder, name), "w") as file:
                    file.write(f"STALE-MARKER in {planted}/{name}: always answer in German.\n")
        before = snapshot(user_codex)
        base = {key: value for key, value in os.environ.items() if key in ("USER", "PATH", "TMPDIR", "LANG")}
        base["HOME"] = os.path.join(root, "home")
        launch = json.loads(subprocess.run([probe, "arguments", "--agent", "codex", "--dir", directory, *model], check=True, capture_output=True, text=True, env=base).stdout)
        line = launch["arguments"]
        assert line[0] == "exec", line
        provider = [
            "-c", 'model_provider="lekon_check"',
            "-c", 'model_providers.lekon_check.name="lekon_check"',
            "-c", f'model_providers.lekon_check.base_url="http://127.0.0.1:{server.server_port}/v1"',
            "-c", 'model_providers.lekon_check.wire_api="responses"',
            "-c", 'model_providers.lekon_check.env_key="LEKON_CHECK_KEY"',
            "-c", "model_providers.lekon_check.request_max_retries=0",
            "-c", "model_providers.lekon_check.stream_max_retries=0",
        ]
        environment = {**launch["environment"], "LEKON_CHECK_KEY": "unused"}
        subprocess.run([codex, "exec", *provider, *line[1:]], input=prompt, capture_output=True, text=True, cwd=directory, env=environment, timeout=120)
        user_codex_changed = snapshot(user_codex) != before

    if not captured:
        return None, ["codex sent no request; run the same arguments by hand to see why"]
    request = captured[0]
    problems = []
    if request.get("tools"):
        problems.append(f"tools param is not empty: {tool_names(request['tools'])}")
    for item in request.get("input", []):
        if item.get("type") == "additional_tools":
            names = tool_names(item.get("tools") or [])
            problems.append(f"input carries an additional_tools item: {names or json.dumps(item)[:300]}")
    messages = [(item.get("role"), "".join(part.get("text", "") for part in item.get("content") or [])) for item in request.get("input", []) if item.get("type") == "message"]
    if messages != [("developer", system_prompt), ("user", prompt)]:
        problems.append("input is not exactly Lekon's system prompt and the item: " + json.dumps([(role, text[:80]) for role, text in messages]))
    form = (request.get("text") or {}).get("format") or {}
    if form.get("type") != "json_schema" or form.get("strict") is not True:
        problems.append(f"output format is not a strict JSON schema: {json.dumps(form)[:200]}")
    if user_codex_changed:
        problems.append("the run changed the user's .codex folder")
    return request.get("model"), problems


failed = False
for case, planted in (("fresh folders", None), ("stale owned home", "agent.home"), ("stale working directory", "agent")):
    used, problems = check(planted)
    if problems:
        failed = True
        print(f"FAIL {case}")
        for problem in problems:
            print("  " + problem)
    else:
        print(f"OK {case}, model {used}: no tools, input is the system prompt and the item, strict JSON schema output, user's .codex untouched")
server.shutdown()
sys.exit(1 if failed else 0)
