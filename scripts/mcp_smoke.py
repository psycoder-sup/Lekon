#!/usr/bin/env python3
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import selectors
import sqlite3
import subprocess
import tempfile
import time


class Client:
    def __init__(self, binary, database, name="lekon-smoke", capabilities=None):
        environment = dict(os.environ, LEKON_DATABASE_PATH=str(database))
        self.process = subprocess.Popen(
            [str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, env=environment,
        )
        self.sequence = 0
        self.buffer = b""
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        result = self.request("initialize", {
            "protocolVersion": "2025-11-25", "capabilities": capabilities or {},
            "clientInfo": {"name": name, "version": "1.0"},
        })
        assert result["capabilities"].get("tools") is not None, result
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def send(self, value):
        self.process.stdin.write(json.dumps(value).encode() + b"\n")
        self.process.stdin.flush()

    def request(self, method, params=None):
        self.sequence += 1
        identifier = self.sequence
        self.send({"jsonrpc": "2.0", "id": identifier, "method": method,
                   "params": params or {}})
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                response = json.loads(line)
                if response.get("id") == identifier:
                    assert "error" not in response, response
                    return response["result"]
            events = self.selector.select(max(0, deadline - time.monotonic()))
            if events:
                chunk = os.read(self.process.stdout.fileno(), 65536)
                if not chunk:
                    raise AssertionError(self.process.stderr.read().decode())
                self.buffer += chunk
        raise AssertionError(f"Timed out waiting for {method}")

    def tool(self, name, arguments=None, error=False):
        result = self.request("tools/call", {"name": name, "arguments": arguments or {}})
        assert bool(result.get("isError")) == error, result
        if error:
            assert result.get("content"), result
            return result
        if "structuredContent" in result:
            return result["structuredContent"]
        return json.loads("\n".join(
            item["text"] for item in result["content"] if item["type"] == "text"
        ))

    def resource(self, uri):
        result = self.request("resources/read", {"uri": uri})
        return json.loads(result["contents"][0]["text"])

    def close(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.terminate()
                self.process.wait(timeout=5)
                raise AssertionError("MCP server did not exit on stdin EOF")
        self.selector.close()
        assert self.process.returncode == 0, self.process.stderr.read().decode()


TOOL_NAMES = {
    "capture", "clarify", "update", "complete", "commit_today",
    "uncommit_today", "today", "list", "show", "search", "review", "merge",
    "archive_project",
}


def identifiers(items):
    return {item["id"] for item in items}


TASK_GROUPS = {"title", "notes", "state", "project", "estimate", "meta"}


class Clocks:
    """Reads the sync bookkeeping the helper's triggers write (docs/design/sync.md, phase 1)."""

    def __init__(self, database):
        self.database = database
        self.before = self.read()

    def read(self):
        connection = sqlite3.connect(self.database)
        try:
            rows = connection.execute("SELECT tbl, row_id, grp, hlc, dirty FROM sync_clocks").fetchall()
        finally:
            connection.close()
        assert all(row[4] == 1 for row in rows), rows
        return {(table, row.split("|")[0], group): hlc for table, row, group, hlc, _ in rows}

    def marked(self):
        """The (table, row, group) clocks stamped since the last call. Commitments and tag links are keyed by their task."""
        after = self.read()
        changed = {key for key, value in after.items() if self.before.get(key) != value}
        assert all(after[key] > self.before.get(key, "") for key in changed), changed
        self.before = after
        return changed


def groups(table, row, names):
    return {(table, row, name) for name in names}


def exercise(binary, database):
    clients = []
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            clients = list(pool.map(lambda _: Client(binary, database), range(2)))
        first, second = clients
        listed = {tool["name"]: tool for tool in first.request("tools/list")["tools"]}
        assert set(listed) == TOOL_NAMES, set(listed)
        assert listed["archive_project"]["annotations"]["destructiveHint"] is True, listed["archive_project"]
        assert listed["archive_project"]["inputSchema"]["required"] == ["id"], listed["archive_project"]
        resources = first.request("resources/list")["resources"]
        assert {item["uri"] for item in resources} == {"lekon://projects", "lekon://contexts"}
        first.resource("lekon://contexts")
        clocks = Clocks(database)
        arguments = {"title": "mom bday", "notes": "smoke needle", "client_ref": "one"}
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            captures = list(pool.map(lambda client: client.tool("capture", arguments), clients))
        task = captures[0]
        task_id = task["id"]
        assert captures[1]["id"] == task_id, captures
        assert task["status"] == "inbox", task
        assert "lekon-smoke" in json.dumps(task["source"]), task
        assert clocks.marked() == groups("tasks", task_id, TASK_GROUPS)
        first.tool("capture", dict(arguments, title="different request"), error=True)
        first.tool("capture", {"title": "spoof", "source": "someone else"}, error=True)
        first.tool("update", {"id": task_id, "title": "cannot skip clarification"}, error=True)
        projects = first.resource("lekon://projects")
        first.tool("clarify", {"id": task_id, "status": "scheduled",
                              "create_project": "must roll back"}, error=True)
        assert first.resource("lekon://projects") == projects
        first.tool("clarify", {"id": task_id, "status": "waiting_for"}, error=True)
        first.tool("clarify", {"id": task_id, "status": "next_action",
                              "create_project": "also roll back",
                              "estimate_minutes": -1}, error=True)
        assert first.resource("lekon://projects") == projects
        assert clocks.marked() == set(), "refused writes roll back their clocks too"
        clarified = first.tool("clarify", {
            "id": task_id, "status": "next_action", "title": "Call bakery",
            "create_project": "Celebrate birthday", "estimate_minutes": 10,
        })
        assert clarified["status"] == "next_action", clarified
        assert len(first.resource("lekon://projects")) == len(projects) + 1
        assert clocks.marked() == groups("tasks", task_id, {"title", "state", "project", "estimate", "meta"}) | groups("projects", clarified["project"], {"title", "archived"})
        assert second.tool("show", {"id": task_id})["task"]["id"] == task_id
        first.tool("commit_today", {"id": task_id})
        assert clocks.marked() == groups("commitments", task_id, {"committed", "withdrawn", "completed"})
        first.tool("commit_today", {"id": task_id})
        assert clocks.marked() == set()
        today = first.tool("today")
        assert task_id in identifiers(today["committed"]), today
        assert task_id not in identifiers(today["available"]), today
        first.tool("uncommit_today", {"id": task_id})
        assert clocks.marked() == groups("commitments", task_id, {"withdrawn"})
        assert task_id in identifiers(first.tool("today")["available"])
        first.tool("commit_today", {"id": task_id})
        assert clocks.marked() == groups("commitments", task_id, {"withdrawn"})
        first.tool("update", {"id": task_id, "due": "today"})
        assert clocks.marked() == groups("tasks", task_id, {"state", "meta"})
        today = first.tool("today")
        assert task_id in identifiers(today["must"]), today
        assert task_id not in identifiers(today["committed"] + today["available"]), today
        first.tool("update", {"id": task_id, "due": None})
        assert task_id not in identifiers(first.tool("today")["must"])
        first.tool("update", {"id": task_id, "due": "today 9am"})
        before_ten = first.tool("list", {"due_before": "today 10am"})
        assert task_id in identifiers(before_ten["items"]), before_ten
        before_eight = first.tool("list", {"due_before": "today 8am"})
        assert task_id not in identifiers(before_eight["items"]), before_eight
        first.tool("update", {"id": task_id, "due": None})
        first.tool("update", {"id": task_id, "status": "scheduled"}, error=True)
        clocks.marked()
        done = first.tool("complete", {"id": task_id})
        assert clocks.marked() == groups("tasks", task_id, {"state", "meta"}) | groups("commitments", task_id, {"completed"})
        assert done["status"] == "done", done
        assert first.tool("complete", {"id": task_id}) == done
        assert first.tool("show", {"id": task_id})["commitments"]
        today = first.tool("today")
        assert today["committed_total"] == 1 and today["committed_done"] == 1, today
        assert first.tool("search", {"query": "smoke needle"})
        waiting = first.tool("capture", {"title": "Wait for venue reply"})
        first.tool("clarify", {"id": waiting["id"], "status": "waiting_for",
                              "waiting_on": "Venue", "due": "today"})
        assert waiting["id"] in identifiers(first.tool("today")["must"])
        first.tool("update", {"id": waiting["id"], "status": "dropped"})
        assert first.tool("show", {"id": waiting["id"]})["task"]["status"] == "dropped"
        first.tool("complete", {"id": waiting["id"]}, error=True)
        keep = first.tool("clarify", {"id": first.tool("capture", {"title": "Book the venue"})["id"], "status": "next_action"})
        duplicate = first.tool("clarify", {"id": first.tool("capture", {"title": "Reserve a hall", "notes": "for 30"})["id"], "status": "next_action"})
        clocks.marked()
        first.tool("merge", {"id": duplicate["id"], "into": keep["id"]})
        assert clocks.marked() == groups("tasks", keep["id"], {"notes", "meta"}) | groups("tasks", duplicate["id"], {"state", "meta"})
        for index in range(4):
            first.tool("capture", {"title": f"pagination {index}"})
        literal = first.tool("capture", {"title": "100% chores"})
        assert identifiers(first.tool("search", {"query": "%"})) == {literal["id"]}
        seen = set()
        cursor = None
        while True:
            query = {"status": "inbox", "limit": 1}
            if cursor:
                query["cursor"] = cursor
            page = first.tool("list", query)
            ids = identifiers(page["items"])
            assert not seen.intersection(ids), page
            seen.update(ids)
            cursor = page.get("next_cursor")
            if not cursor:
                break
        assert len(seen) == 5, seen
        first.tool("list", {"cursor": "invalid"}, error=True)
        review = first.tool("review")
        assert review is not None
        project = next(item for item in first.resource("lekon://projects") if item["title"] == "Celebrate birthday")
        first.tool("archive_project", {"id": project["title"]}, error=True)
        first.tool("archive_project", {"id": "no-such-project"}, error=True)
        clocks.marked()
        archived = first.tool("archive_project", {"id": project["id"]})
        assert clocks.marked() == groups("projects", project["id"], {"archived"})
        assert archived == {"id": project["id"], "title": "Celebrate birthday", "archived": True}, archived
        assert first.tool("archive_project", {"id": project["id"]}) == archived
        assert project["id"] not in identifiers(first.resource("lekon://projects"))
        kept = first.tool("show", {"id": task_id})["task"]
        assert kept["status"] == "done" and kept["project"] == project["id"], kept
        assert kept["project_title"] == "Celebrate birthday", kept
        first.tool("list", {"project": project["id"]}, error=True)
        for client in clients:
            client.close()
        clients = [Client(binary, database)]
        assert clients[0].tool("show", {"id": task_id})["task"]["status"] == "done"
        assert clients[0].tool("capture", arguments)["id"] == task_id
        clients[0].close()
        clients = [Client(binary, database, name="other-smoke-client")]
        assert clients[0].tool("capture", arguments)["id"] != task_id
        clients[0].close()
        # Codex sends object-valued experimental capabilities; see the transport workaround.
        clients = [Client(binary, database, capabilities={
            "experimental": {"codex/sandbox-state": {"version": "1.0.0"}},
        })]
        names = {tool["name"] for tool in clients[0].request("tools/list")["tools"]}
        assert names == TOOL_NAMES, names
        # A newer Lekon upgrades the schema while this helper is running, and again before a fresh helper starts.
        running = clients[0]
        count = len(running.tool("list", {"status": "inbox"})["items"])
        connection = sqlite3.connect(database)
        # A writer that does not register lekon_hlc cannot leave a change unclocked.
        try:
            connection.execute("UPDATE tasks SET title = 'unclocked'")
            raise AssertionError("a write without lekon_hlc succeeded")
        except sqlite3.OperationalError as error:
            assert "lekon_hlc" in str(error), error
        connection.rollback()
        connection.execute("INSERT INTO grdb_migrations(identifier) VALUES ('v999')")
        connection.commit()
        refused = running.tool("capture", {"title": "written by an old helper"}, error=True)
        assert "newer version of Lekon" in refused["content"][0]["text"], refused
        clients.append(Client(binary, database, name="started-after-upgrade"))
        refused = clients[1].tool("capture", {"title": "written by an old helper"}, error=True)
        assert "newer version of Lekon" in refused["content"][0]["text"], refused
        assert "v999" in refused["content"][0]["text"], refused
        clients[1].tool("today", error=True)
        connection.execute("DELETE FROM grdb_migrations WHERE identifier = 'v999'")
        connection.commit()
        connection.close()
        assert len(running.tool("list", {"status": "inbox"})["items"]) == count
        print("PASS. Thirteen tools, two resources, concurrent startup and capture, provenance,")
        print("validation, project atomicity, project archiving, Today, commitment history, paging, literal search,")
        print("disk persistence, reconnect idempotency, experimental client capabilities, sync clocks per field group,")
        print("refusal to write to a newer schema, and clean EOF shutdown.")
    finally:
        for client in clients:
            if client.process.poll() is None:
                client.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    arguments = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="lekon-mcp-smoke-") as directory:
        exercise(arguments.binary.resolve(), Path(directory) / "lekon.sqlite")


if __name__ == "__main__":
    main()
