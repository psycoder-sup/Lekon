const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const LISTS = [
  ["inbox", "Inbox", "▢"], ["next_action", "Next Actions", "→"], ["waiting_for", "Waiting For", "◷"],
  ["scheduled", "Scheduled", "▦"], ["someday", "Someday", "☁"], ["done", "Done", "✓"],
];
const label = Object.fromEntries(LISTS.map(([id, name]) => [id, name]));
let snap = null;
let view = "today";
let editing = null;
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

async function load() {
  snap = await invoke("snapshot");
  render();
}

function render() {
  const count = (status) => snap.tasks.filter((t) => t.status === status).length;
  const item = (id, glyph, name, extra = "") =>
    `<button class="item ${view === id ? "on" : ""}" data-view="${esc(id)}"><span class="glyph">${glyph}</span>${esc(name)}${extra}</button>`;
  $("nav").innerHTML = [
    item("today", "☀", "Today", `<span class="count">${snap.remaining}</span>`),
    "<h3>Lists</h3>",
    ...LISTS.map(([id, name, glyph]) => item(id, glyph, name, `<span class="count">${count(id)}</span>`)),
    "<h3>Projects</h3>",
    ...snap.projects.map((p) => item(`project:${p.id}`, "▤", p.title)),
    `<button class="item add" id="addProject"><span class="glyph">＋</span>New project</button>`,
    `<div class="foot">Tauri prototype · sample data</div>`,
  ].join("");
  $("content").innerHTML = view === "today" ? today() : view.startsWith("project:") ? project(view.slice(8)) : list(view);
}

function projectTitle(id) {
  return snap.projects.find((p) => p.id === id)?.title;
}

function rows(tasks, empty) {
  if (!tasks.length) return `<div class="empty">${esc(empty)}</div>`;
  return tasks.map((t) => {
    const done = t.status === "done";
    const committed = snap.committed_ids.includes(t.id);
    const meta = [
      projectTitle(t.project) && `<span>${esc(projectTitle(t.project))}</span>`,
      t.waiting_on && `<span>Waiting on ${esc(t.waiting_on)}</span>`,
      t.due_day && `<span class="${t.due_day <= snap.day ? "due" : ""}">Due ${esc(t.due_day)}</span>`,
      t.estimate_minutes && `<span>${t.estimate_minutes} min</span>`,
    ].filter(Boolean).join("");
    const today = t.status === "next_action" || committed
      ? `<button class="pill ${committed ? "on" : ""}" data-today="${esc(t.id)}" data-on="${!committed}">${committed ? "Uncommit" : "Today"}</button>` : "";
    return `<div class="row" data-row="${esc(t.id)}">
      <button class="check ${done ? "done" : ""}" data-complete="${esc(t.id)}" ${done || t.status === "dropped" ? "disabled" : ""} title="Complete task">${done ? "✓" : ""}</button>
      <div class="body" data-edit="${esc(t.id)}"><div class="t ${done ? "done" : ""}">${esc(t.title)}</div>${meta ? `<div class="meta">${meta}</div>` : ""}</div>
      ${today}
    </div>`;
  }).join("");
}

function today() {
  const date = new Date().toLocaleDateString(undefined, { weekday: "long", year: "numeric", month: "long", day: "numeric" });
  return `<div class="title"><h1>Today</h1><span class="aside">${snap.committed_done} of ${snap.committed_total} commitments done</span></div>
    <div class="date">${esc(date)}</div>
    <section><h2>Must</h2><div class="sub">Due today and overdue</div>${rows(snap.must, "Nothing due. You have room to choose.")}</section>
    <section><h2>Committed</h2><div class="sub">What you chose for today</div>${rows(snap.committed, "Choose a next action and commit it to today.")}</section>
    <section><h2>Available</h2><div class="sub">Next actions you can choose now</div>${rows(snap.available, "No available next actions.")}</section>`;
}

function list(status) {
  const tasks = snap.tasks.filter((t) => t.status === status);
  return `<div class="title"><h1>${esc(label[status])}</h1><span class="aside">${tasks.length}</span></div><div class="date"></div>
    ${rows(tasks, status === "inbox" ? "Your inbox is clear. Capture an idea with ⌘N." : "No tasks here.")}`;
}

function project(id) {
  const tasks = snap.tasks.filter((t) => t.project === id && t.status !== "done" && t.status !== "dropped");
  const banner = tasks.some((t) => t.status === "next_action") ? ""
    : `<div class="banner">No next action. Choose a concrete next action to move this project forward.</div>`;
  return `<div class="title"><h1>${esc(projectTitle(id) ?? "Project")}</h1><span class="aside">${tasks.length}</span></div><div class="date"></div>${banner}${rows(tasks, "No tasks here.")}`;
}

async function run(action) {
  try { await action(); } catch (error) { toast(error); }
}

document.addEventListener("click", (event) => {
  const target = event.target.closest("[data-view],[data-complete],[data-today],[data-edit],#addProject");
  if (!target) return;
  if (target.id === "addProject") {
    openCapture("project");
  } else if (target.dataset.view) {
    view = target.dataset.view;
    render();
  } else if (target.dataset.complete) {
    target.closest(".row").classList.add("leaving");
    setTimeout(() => run(() => invoke("complete", { id: target.dataset.complete })), 180);
  } else if (target.dataset.today) {
    run(() => invoke("set_today", { id: target.dataset.today, on: target.dataset.on === "true" }));
  } else if (target.dataset.edit) {
    openEditor(snap.tasks.find((t) => t.id === target.dataset.edit));
  }
});

function toast(message) {
  const banner = document.createElement("div");
  banner.className = "banner";
  banner.textContent = message;
  $("content").prepend(banner);
  setTimeout(() => banner.remove(), 4000);
}

let captureMode = "task";
function openCapture(mode = "task") {
  captureMode = mode;
  $("captureHeading").textContent = mode === "project" ? "New project" : "Capture to Inbox";
  $("captureTitle").placeholder = mode === "project" ? "Project title" : "What's on your mind?";
  $("captureTitle").value = "";
  $("captureError").textContent = "";
  $("capture").showModal();
}
$("captureButton").onclick = () => openCapture();
$("captureForm").addEventListener("submit", async (event) => {
  if (event.submitter?.value !== "ok") return;
  event.preventDefault();
  try {
    const title = $("captureTitle").value;
    await (captureMode === "project" ? invoke("add_project", { title }) : invoke("capture", { title }));
    $("capture").close();
  } catch (error) { $("captureError").textContent = error; }
});

function openEditor(task) {
  editing = task;
  $("fTitle").value = task.title;
  $("fStatus").innerHTML = LISTS.map(([id, name]) => `<option value="${id}" ${id === task.status ? "selected" : ""}>${name}</option>`).join("");
  $("fProject").innerHTML = `<option value="">None</option>` + snap.projects.map((p) => `<option value="${esc(p.id)}" ${p.id === task.project ? "selected" : ""}>${esc(p.title)}</option>`).join("");
  $("fDue").value = task.due_day ?? "";
  $("fEstimate").value = task.estimate_minutes ?? "";
  $("fWaiting").value = task.waiting_on ?? "";
  $("fNotes").value = task.notes ?? "";
  $("editorError").textContent = "";
  $("editor").showModal();
}
$("editorForm").addEventListener("submit", async (event) => {
  if (event.submitter?.value !== "ok") return;
  event.preventDefault();
  const edit = {
    title: $("fTitle").value, status: $("fStatus").value, project: $("fProject").value || null,
    due_day: $("fDue").value || null, waiting_on: $("fWaiting").value || null, notes: $("fNotes").value || null,
    estimate_minutes: $("fEstimate").value ? Number($("fEstimate").value) : null,
  };
  try {
    await invoke("update_task", { id: editing.id, edit });
    $("editor").close();
  } catch (error) { $("editorError").textContent = error; }
});

document.addEventListener("keydown", (event) => {
  if (event.metaKey && event.key.toLowerCase() === "n") { event.preventDefault(); openCapture(); }
});

listen("changed", load);
listen("navigate", ({ payload }) => {
  if (payload.view) { view = payload.view; render(); }
  if (payload.capture) openCapture();
});
load().then(() => invoke("notch_ready", { label: "main window" }));
