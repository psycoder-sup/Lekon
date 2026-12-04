#!/usr/bin/env python3
"""End-to-end checks of the sync server through the real local API (Auth, PostgREST, GraphQL), run by supabase/tests/run.sh.

The pgTAP tests prove the database rules; this proves they hold through the HTTP routes a client actually has: sign-up (and the
Before User Created hook), the two RPCs, direct table writes, and GraphQL. It talks only to the LOCAL stack, whose URL and throwaway
anon key run.sh reads from `supabase status`; nothing here is a secret or a hosted project. Standard library only.
"""
import concurrent.futures
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid

API = os.environ["LEKON_API_URL"].rstrip("/")
ANON = os.environ["LEKON_ANON_KEY"]
DB_CONTAINER = os.environ["LEKON_DB_CONTAINER"]
if not API.startswith(("http://127.0.0.1", "http://localhost")):
    sys.exit(f"api_check.py runs against the local stack only, not {API}")

failures = []


def check(ok, name, detail=""):
    print(("ok     " if ok else "FAILED ") + name + (f"  ({detail})" if detail and not ok else ""))
    if not ok:
        failures.append(name)


def call(method, path, body=None, token=None, headers=None):
    request = urllib.request.Request(API + path, method=method, data=None if body is None else json.dumps(body).encode())
    request.add_header("apikey", ANON)
    request.add_header("Authorization", f"Bearer {token or ANON}")
    request.add_header("Content-Type", "application/json")
    for key, value in (headers or {}).items():
        request.add_header(key, value)
    try:
        with urllib.request.urlopen(request) as response:
            text = response.read().decode()
            return response.status, json.loads(text) if text else None
    except urllib.error.HTTPError as error:
        text = error.read().decode()
        try:
            return error.code, json.loads(text)
        except ValueError:
            return error.code, text


def sql(statement):
    subprocess.run(["docker", "exec", "-i", DB_CONTAINER, "psql", "-X", "-q", "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c", statement],
                   check=True, capture_output=True)


def sql_value(statement):
    """The first column of the first row, as text."""
    result = subprocess.run(["docker", "exec", "-i", DB_CONTAINER, "psql", "-X", "-q", "-t", "-A", "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1",
                             "-c", statement], check=True, capture_output=True, text=True)
    return result.stdout.strip()


def sign_up(email=None, password=None):
    status, body = call("POST", "/auth/v1/signup", {"email": email or f"api-{uuid.uuid4().hex[:12]}@example.test", "password": password or uuid.uuid4().hex})
    return status, body


def clock(offset_ms=-60_000):
    return f"{int(time.time() * 1000) + offset_ms:013d}-0000-aaaaaaaa-0000-4000-8000-00000000000a"


def project(project_id, title, at):
    return {"table": "projects", "id": project_id, "fields": {"title": title, "archived": False}, "clocks": {"title": at, "archived": at}}


def refusal(body):
    """The `lekon:<code>` and the error object of a refused call, or (None, None)."""
    if not isinstance(body, dict) or not isinstance(body.get("error"), dict):
        return None, None
    return "lekon:" + body["error"]["code"], body["error"]


def push(changes, token):
    """sync_push takes the changes array as the whole request body."""
    return call("POST", "/rest/v1/rpc/sync_push", changes, token)


def graphql(query, token=None):
    return call("POST", "/graphql/v1", {"query": query}, token)


# Sign-up works below the stop, and each account gets its own session.
status, a = sign_up()
check(status == 200 and a.get("access_token"), "a new account signs up", f"{status} {a}")
status, b = sign_up()
check(status == 200 and b.get("access_token"), "a second account signs up", f"{status} {b}")
token_a, token_b = a["access_token"], b["access_token"]

# The RPCs.
pid = str(uuid.uuid4())
status, body = push([project(pid, "A's project", clock())], token_a)
check(status == 200 and body["accepted"] == 1 and "server_time_ms" in body, "sync_push accepts a change", f"{status} {body}")
status, body = call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 100}, token_a)
check(status == 200 and [r["row"]["id"] for r in body["rows"]] == [pid] and "server_time_ms" in body, "sync_pull returns it", f"{status} {body}")
status, body = call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 100}, token_b)
check(status == 200 and body["rows"] == [], "another account's pull does not see it", f"{status} {body}")
status, body = call("GET", f"/rest/v1/projects?id=eq.{pid}", token=token_b)
check(status == 200 and body == [], "another account's table read does not see it", f"{status} {body}")
status, body = push([project(pid, "B's overwrite", clock(-1000))], token_b)
status, body = call("GET", f"/rest/v1/projects?id=eq.{pid}&select=title", token=token_a)
check(status == 200 and body == [{"title": "A's project"}], "another account's push of the same id leaves it alone", f"{status} {body}")

# Refusals carry an HTTP status and a code, and the row at fault.
status, body = push([project(str(uuid.uuid4()), "future", clock(400_000))], token_a)
message, details = refusal(body)
check(status == 409 and message == "lekon:clock_skew" and details.get("index") == 0 and "server_time_ms" in details,
      "a skewed clock is refused with 409 and the row", f"{status} {body}")
status, body = push([project(str(uuid.uuid4()), "x" * 1001, clock())], token_a)
check(status == 400 and refusal(body)[0] == "lekon:field_too_long", "an over-long field is refused with 400", f"{status} {body}")
status, body = call("POST", "/rest/v1/rpc/sync_push", {"changes": [project(str(uuid.uuid4()), "object form", clock())]}, token_a)
check(status == 200 and body["accepted"] == 1, "sync_push also takes {changes: [...]}", f"{status} {body}")

# A U+0000 in a text field reaches sync_push and is refused with its row, instead of failing the request (22P05).
nul_id = str(uuid.uuid4())
status, body = push([project(str(uuid.uuid4()), "fine", clock()), project(nul_id, "Call\u0000 the bank", clock())], token_a)
message, details = refusal(body)
check(status == 400 and message == "lekon:invalid_input" and details.get("index") == 1 and details.get("id") == nul_id,
      "a U+0000 is refused naming its row", f"{status} {body}")

# A refused call counts against the rate limits (the refusal is returned, so its count commits).
def push_calls(user_token, kind="push"):
    status, body = call("GET", "/auth/v1/user", token=user_token)
    out = subprocess.run(["docker", "exec", "-i", DB_CONTAINER, "psql", "-X", "-At", "-U", "postgres", "-d", "postgres", "-c",
                          f"select coalesce((select calls from private.sync_counters where user_id = '{body['id']}' and kind = '{kind}'), 0)"],
                         check=True, capture_output=True, text=True)
    return int(out.stdout.strip())
before = push_calls(token_a)
status, body = push([{"table": "nope"}], token_a)
check(status == 400 and push_calls(token_a) == before + 1, "a refused push still counts as a push call", f"{status} {body}")

# Direct writes through the REST API are refused; only sync_push writes synced rows.
status, body = call("POST", "/rest/v1/projects", {"id": str(uuid.uuid4()), "title": "direct", "archived": False, "clocks": {}, "server_seq": 1}, token_a)
check(status >= 400, "a direct insert is refused", f"{status} {body}")
status, body = call("PATCH", f"/rest/v1/projects?id=eq.{pid}", {"server_seq": 0}, token_a, {"Prefer": "return=representation"})
check(status >= 400, "a direct update is refused", f"{status} {body}")
status, body = call("DELETE", f"/rest/v1/projects?id=eq.{pid}", token=token_a, headers={"Prefer": "return=representation"})
check(status >= 400, "a direct delete is refused", f"{status} {body}")
status, body = call("PATCH", "/rest/v1/sync_heads?last_seq=gte.0", {"last_seq": 0}, token_a, {"Prefer": "return=representation"})
check(status >= 400, "the sync head cannot be written", f"{status} {body}")
status, body = call("PATCH", "/rest/v1/entitlements?plan=neq.x", {"plan": "pro"}, token_a, {"Prefer": "return=representation"})
check(status >= 400, "the entitlement cannot be written", f"{status} {body}")
status, body = call("GET", f"/rest/v1/projects?id=eq.{pid}&select=title,server_seq", token=token_a)
check(status == 200 and body[0]["title"] == "A's project" and body[0]["server_seq"] > 0, "the row is unchanged", f"{status} {body}")

# The write marker cannot be set through the API, and the private schema is not exposed.
status, body = call("POST", "/rest/v1/rpc/set_config", {"setting_name": "lekon.sync_push", "new_value": "on", "is_local": True}, token_a)
check(status == 404, "set_config is not callable", f"{status} {body}")
status, body = call("POST", "/rest/v1/rpc/sync_reserve_seq", {}, token_a, {"Content-Profile": "private"})
check(status in (404, 406), "the private schema is not exposed", f"{status} {body}")

# anon can do nothing.
status, body = call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 10})
check(status in (401, 403, 404), "anon cannot pull", f"{status} {body}")
status, body = call("GET", "/rest/v1/tasks")
check(status in (401, 403, 404), "anon cannot read tasks", f"{status} {body}")

# GraphQL (pg_graphql, enabled for this check; the hosted project keeps it off): the same isolation and guard hold.
status, body = graphql("{ projectsCollection { edges { node { id title } } } }", token_b)
titles = [e["node"]["title"] for e in (body.get("data") or {}).get("projectsCollection", {}).get("edges", [])] if status == 200 else None
check(titles is not None and "A's project" not in titles, "GraphQL shows another account none of A's rows", f"{status} {body}")
status, body = graphql("{ projectsCollection { edges { node { id } } } }", token_a)
check(status == 200 and pid in [e["node"]["id"] for e in body["data"]["projectsCollection"]["edges"]], "GraphQL shows A its own rows", f"{status} {body}")
for name, mutation in [
    ("insert", 'mutation { insertIntoProjectsCollection(objects: [{id: "%s", title: "gql", archived: false, clocks: "{}", serverSeq: "1"}]) { affectedCount } }' % uuid.uuid4()),
    ("update", 'mutation { updateProjectsCollection(set: {title: "gql"}, filter: {id: {eq: "%s"}}) { affectedCount } }' % pid),
    ("delete", 'mutation { deleteFromProjectsCollection(filter: {id: {eq: "%s"}}) { affectedCount } }' % pid),
    ("sync_heads update", 'mutation { updateSyncHeadsCollection(set: {lastSeq: "0"}) { affectedCount } }'),
]:
    status, body = graphql(mutation, token_a)
    check(isinstance(body, dict) and body.get("errors"), f"a GraphQL {name} is refused", f"{status} {body}")
status, body = graphql("{ projectsCollection { edges { node { id } } } }")
check(isinstance(body, dict) and (body.get("errors") or not body["data"]["projectsCollection"]["edges"]), "anon sees nothing through GraphQL", f"{status} {body}")
status, body = call("GET", f"/rest/v1/projects?id=eq.{pid}&select=title", token=token_a)
check(status == 200 and body == [{"title": "A's project"}], "the row is unchanged after the GraphQL attempts", f"{status} {body}")

# A body that is not the changes array (PostgREST passes a scalar as an empty array) is refused, as is an empty array.
for raw_body in (5, "x", True, {"rows": []}, []):
    status, body = push(raw_body, token_a)
    check(status == 400 and refusal(body)[0] == "lekon:invalid_input", f"a body of {json.dumps(raw_body)} is refused", f"{status} {body}")

# The largest calls the limits allow finish far inside sync_push's 5-second statement timeout.
def task(task_id, title, at, notes=None):
    fields = {"title": title, "notes": notes, "status": "next_action", "completed_at": None, "dropped_at": None, "merged_into": None,
              "waiting_on": None, "waiting_since": None, "due_day": None, "due_at": None, "due_timezone": None, "project_id": None,
              "estimate_minutes": None, "updated_at": 1793329210.25, "created_at": 1793329200.125, "source": "mac_app"}
    return {"table": "tasks", "id": task_id, "fields": fields, "clocks": {g: at for g in ("title", "notes", "state", "project", "estimate", "meta")}}


# Timestamps go out exactly as they came in (design §3, phase 2 item 7), whatever the database's extra_float_digits: Undo compares
# updated_at exactly after a round trip.
exact = task(str(uuid.uuid4()), "exact timestamps", clock())
exact["fields"].update({"updated_at": 1796307961.918148, "created_at": 1796307961.9181479, "completed_at": 0.1 + 0.2})
status, body = push([exact], token_a)
status, body = call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 1000}, token_a)
pulled = next((r["row"]["fields"] for r in body.get("rows", []) if r["row"]["id"] == exact["id"]), {}) if isinstance(body, dict) else {}
check(all(pulled.get(k) == exact["fields"][k] for k in ("updated_at", "created_at", "completed_at")),
      "timestamps come back from sync_pull unrounded", f"{status} {pulled}")


def context(context_id, label, at):
    return {"table": "contexts", "id": context_id, "fields": {"label": label, "archived": False}, "clocks": {"label": at, "archived": at}}


status, heavy = sign_up()
token_h = heavy["access_token"]
task_ids, context_ids = [str(uuid.uuid4()) for _ in range(500)], [str(uuid.uuid4()) for _ in range(1000)]
timings = {}
for name, make in [
    ("500 new tasks and 1,000 new contexts", lambda at: [task(t, f"task {i}", at) for i, t in enumerate(task_ids)] + [context(c, f"context {i}", at) for i, c in enumerate(context_ids)]),
    ("the same 1,500 rows edited", lambda at: [task(t, f"task {i} edited", at) for i, t in enumerate(task_ids)] + [context(c, f"context {i} edited", at) for i, c in enumerate(context_ids)]),
    ("a 4 MB call: 200 tasks with 20,000-character notes", lambda at: [task(t, "long", at, "n" * 20000) for t in task_ids[:200]]),
]:
    changes = make(clock(-30_000 + len(timings) * 1000))
    started = time.monotonic()
    status, body = push(changes, token_h)
    timings[name] = time.monotonic() - started
    check(status == 200 and body["accepted"] == len(changes) and timings[name] < 2.5, f"{name}: {timings[name]:.2f} s", f"{status} {str(body)[:300]}")

# Parallel calls from one account never wait for each other: while a push runs, the others are refused at once as busy
# (429, retry_after 1, counted), so no call reaches the statement timeout and other accounts are not slowed. Two pulls of
# one account at the same moment get the same answer.
refused_before = push_calls(token_h, "refused")
def heavy_push(i):
    at = clock(-20_000 + i)
    changes = [task(t, f"parallel {i} {n}", at) for n, t in enumerate(task_ids[:300])]
    started = time.monotonic()
    status, body = push(changes, token_h)
    return status, body, time.monotonic() - started
def other_pulls():
    results = []
    for _ in range(8):
        started = time.monotonic()
        status, body = call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 100}, token_b)
        results.append((status, body, time.monotonic() - started))
    return results
with concurrent.futures.ThreadPoolExecutor(max_workers=48) as pool:
    pushes = [pool.submit(heavy_push, i) for i in range(40)]
    pulls = pool.submit(other_pulls)
    push_results = [f.result() for f in pushes]
    pull_results = pulls.result()
outcomes = [(status, (body.get("error") or {}).get("code") if isinstance(body, dict) else body) for status, body, _ in push_results]
busy = [o for o in outcomes if o == (429, "busy")]
check(all(o[0] == 200 or o == (429, "busy") for o in outcomes) and any(o[0] == 200 for o in outcomes) and busy,
      f"40 parallel pushes: {sum(o[0] == 200 for o in outcomes)} done, {len(busy)} busy, none waited (slowest {max(t for *_, t in push_results):.2f} s)", f"{outcomes}")
check(all(b.get("error", {}).get("retry_after") == 1 for s, b, _ in push_results if s == 429), "busy answers carry retry_after 1")
check(push_calls(token_h, "refused") >= refused_before + len(busy), "busy refusals are counted")
check(all(s == 200 for s, _, _ in pull_results) and max(t for *_, t in pull_results) < 1.0,
      f"another account's pulls meanwhile, one after another: slowest {max(t for *_, t in pull_results):.2f} s", f"{[(s, round(t, 2)) for s, _, t in pull_results]}")

with concurrent.futures.ThreadPoolExecutor(max_workers=10) as pool:
    same = [f.result() for f in [pool.submit(lambda: call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 1000}, token_h)) for _ in range(10)]]
check(all(st == 200 or (st == 429 and b["error"]["code"] == "busy") for st, b in same), "parallel pulls of one account are served or busy, never queued",
      f"{[(st, b.get('error') if isinstance(b, dict) else b) for st, b in same]}")

# Devices: written directly, own rows only.
device = str(uuid.uuid4())
status, body = call("POST", "/rest/v1/devices", {"id": device, "name": "MacBook Air", "suggestions_on": True}, token_a)
check(status == 201, "an account registers its device", f"{status} {body}")
status, body = call("GET", "/rest/v1/devices", token=token_b)
check(status == 200 and body == [], "another account does not see it", f"{status} {body}")

# The sign-up stop, through the real auth server and its Before User Created hook.
try:
    sql("update public.app_config set signup_stop_bytes = 0")
    status, body = sign_up()
    text = json.dumps(body)
    check(status == 403 and "Lekon is not taking new accounts right now." in text, "past 400 MB a sign-up is refused", f"{status} {body}")
finally:
    sql("update public.app_config set signup_stop_bytes = 400 * 1024 * 1024")
status, body = push([project(str(uuid.uuid4()), "still syncing", clock())], token_a)
check(status == 200, "existing accounts keep syncing", f"{status} {body}")

# Account deletion through the delete-account Edge Function (phase 6), which run.sh serves on the local stack.
def remaining_rows(user_id):
    """Rows of the account left in any table of public, private or auth with a user_id column, plus auth.users itself."""
    return int(sql_value(f"""
        do $$ declare t record; n bigint; total bigint := 0; begin
          for t in select c.table_schema s, c.table_name r from information_schema.columns c join pg_class k on k.relname = c.table_name
                   join pg_namespace ns on ns.oid = k.relnamespace and ns.nspname = c.table_schema
                   where c.column_name = 'user_id' and c.table_schema in ('public', 'private', 'auth') and k.relkind in ('r', 'p')
                     and (c.table_schema, c.table_name) <> ('private', 'deleted_accounts') loop
            execute format('select count(*) from %I.%I where user_id::text = %L', t.s, t.r, '{user_id}') into n; total := total + n;
          end loop;
          total := total + (select count(*) from auth.users where id = '{user_id}');
          perform set_config('lekon.remaining', total::text, false);
        end $$; select current_setting('lekon.remaining');""").splitlines()[-1])


def delete_account(token):
    return call("POST", "/functions/v1/delete-account", {}, token)


email_d, password_d = f"delete-{uuid.uuid4().hex[:12]}@example.test", "delete me 12345"
status, d = sign_up(email_d, password_d)
token_d, user_d = d["access_token"], d["user"]["id"]
push([project(str(uuid.uuid4()), "D's project", clock()), task(str(uuid.uuid4()), "D's task", clock())], token_d)
call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 10}, token_d)
call("POST", "/rest/v1/devices", {"id": str(uuid.uuid4()), "name": "D's Mac"}, token_d)
status, e = sign_up()
token_e, user_e = e["access_token"], e["user"]["id"]
push([project(str(uuid.uuid4()), "E's project", clock())], token_e)
check(remaining_rows(user_d) >= 8, "the account to delete has rows in auth, the synced tables, devices and counters", str(remaining_rows(user_d)))

status, body = delete_account(None)
check(status == 401 and refusal(body)[0] == "lekon:not_signed_in", "delete-account refuses the anon key", f"{status} {body}")
status, body = delete_account("not.a.token")
check(status == 401 and refusal(body)[0] == "lekon:not_signed_in", "delete-account refuses a made-up token", f"{status} {body}")
status, body = call("GET", "/functions/v1/delete-account", token=token_d)
check(status == 405 and remaining_rows(user_d) >= 8, "delete-account takes only POST", f"{status} {body}")

status, signed_in = call("POST", "/auth/v1/token?grant_type=password", {"email": email_d, "password": password_d})
check(status == 200, "the app signs in again with the password before deleting", f"{status} {signed_in}")
status, body = delete_account(signed_in["access_token"])
check(status == 200 and body == {"deleted": True}, "delete-account deletes the account", f"{status} {body}")
check(remaining_rows(user_d) == 0, "no row of the deleted account is left in any table, auth's sessions and identities included",
      str(remaining_rows(user_d)))
check(sql_value(f"select count(*) from auth.audit_log_entries where payload::text like '%{user_d}%' or payload::text like '%{email_d}%'") == "0",
      "no audit log entry names the deleted account, not even its deletion")
check(int(sql_value(f"select count(*) from auth.audit_log_entries where payload::text like '%{user_e}%'")) > 0, "another account's audit log stays")
check(remaining_rows(user_e) >= 5, "another account keeps its rows", str(remaining_rows(user_e)))
check(sql_value(f"select count(*) from private.deleted_accounts where user_id = '{user_d}'") == "1",
      "the deletion ledger records the account (its id and the time only)")
status, body = call("POST", "/auth/v1/token?grant_type=password", {"email": email_d, "password": password_d})
check(status == 400, "the deleted account cannot sign in", f"{status} {body}")
# The app ends a session only on a refused refresh token (400, 401 or 403; LekonAccount's AuthClient), so the deleted account's other devices
# must get one of those.
status, body = call("POST", "/auth/v1/token?grant_type=refresh_token", {"refresh_token": d["refresh_token"]})
check(status in (400, 401, 403), "its other sessions cannot refresh, with a status that ends them", f"{status} {body}")
status, body = push([project(str(uuid.uuid4()), "back again", clock())], token_d)
check(status == 401 and refusal(body)[0] == "lekon:not_signed_in", "a push with its still-unexpired token answers not_signed_in", f"{status} {body}")
status, body = call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 10}, token_d)
check(status == 401 and refusal(body)[0] == "lekon:not_signed_in", "so does a pull", f"{status} {body}")
check(remaining_rows(user_d) == 0, "and nothing of the account comes back")
status, body = delete_account(signed_in["access_token"])
check(status == 401, "the deleted account's token can delete nothing more", f"{status} {body}")
status, body = call("POST", "/rest/v1/rpc/sync_pull", {"after_seq": 0, "max_rows": 10}, token_e)
check(status == 200 and [r["row"]["fields"]["title"] for r in body["rows"]] == ["E's project"], "the other account still syncs", f"{status} {body}")

if failures:
    sys.exit(f"{len(failures)} API check(s) failed")
print("All API checks passed.")
