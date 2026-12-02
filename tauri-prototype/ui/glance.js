const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const sheet = document.getElementById("sheet");
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
let snap = null, counts = null, failure = null;

// GlanceText in the Swift app.
const plural = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;
const status = (list) => {
  const left = list.filter(([t]) => t.status !== "done");
  if (!left.length) return ["All clear", "var(--green)"];
  return left.some(([, must]) => must) ? ["Must first", "var(--amber-text)"] : ["On track", "#d9f99d"];
};

function meta(task) {
  const project = snap.projects.find((p) => p.id === task.project)?.title;
  return [project, task.estimate_minutes && `${task.estimate_minutes} min`].filter(Boolean).join(" · ");
}

function render() {
  if (!snap || !counts) return;
  const list = [...snap.must.map((t) => [t, true]), ...snap.committed.map((t) => [t, false])];
  const done = list.filter(([t]) => t.status === "done").length;
  const [word, color] = status(list);
  const share = counts.committed ? counts.kept / counts.committed : 0;
  const date = new Date().toLocaleDateString(undefined, { weekday: "long", month: "long", day: "numeric" });
  const circumference = 2 * Math.PI * 19.5;
  const allDone = list.every(([t]) => t.status === "done");
  const tile = (title, glyph, count, sub, subColor, action, view) =>
    `<button class="tile" data-view="${view}"><div class="top"><span>${glyph}</span><span>${title}</span><span>${count}</span></div>
      <div class="sub" style="color:${subColor}">${esc(sub)}</div><div class="act">${action}</div></button>`;
  sheet.innerHTML = `
    <div class="scroll">
      <header>
        <div><h1>Today: <span style="color:${color}">${word}</span></h1><div class="date">${esc(date)}</div></div>
        <div class="ring"><svg viewBox="0 0 44 44"><circle cx="22" cy="22" r="19.5" stroke="rgba(255,255,255,.2)"/>
          <circle class="fill" cx="22" cy="22" r="19.5" stroke-dasharray="${circumference}" stroke-dashoffset="${list.length ? circumference * (1 - done / list.length) : circumference}"/></svg>
          <span>${done}/${list.length}</span></div>
      </header>
      <div class="section today">
        <div class="section-head"><b>MUST · COMMITTED</b><span>${list.length - done === 0 ? "done" : `${list.length - done} left`}</span></div>
        <div class="rows">
          ${allDone ? `<div class="empty"><b>${list.length ? "Everything for today is done." : "Nothing committed for today."}</b>
            <span>${list.length ? "Pick more from Up next below, or stop here." : "Pick from Up next below."}</span></div>` : ""}
          ${list.map(([t, must]) => `<button class="row ${t.status === "done" ? "done" : ""}" data-toggle="${esc(t.id)}" data-done="${t.status === "done"}">
            <span class="check"><i></i></span><span><div class="title">${esc(t.title)}</div>${meta(t) ? `<div class="meta">${esc(meta(t))}</div>` : ""}</span>
            ${must ? `<span class="must">MUST</span>` : ""}</button>`).join("")}
          ${failure ? `<div class="failure">${esc(failure)}</div>` : ""}
        </div>
      </div>
      <hr>
      <div class="tiles">
        ${tile("Inbox", "▢", counts.inbox, counts.inbox ? "To clarify" : "Clear", "var(--secondary)", "Clarify", "inbox")}
        ${tile("Waiting for", "◷", counts.waiting, counts.stale_waiting ? `${counts.stale_waiting} over ${counts.waiting_threshold_days} days` : `None over ${counts.waiting_threshold_days} days`,
          counts.stale_waiting ? "var(--warning)" : "var(--secondary)", "Follow up", "waiting_for")}
        ${tile("Projects", "▤", counts.projects, counts.stalled_projects ? `${counts.stalled_projects} with no next action` : "All have a next action",
          counts.stalled_projects ? "var(--warning)" : "var(--secondary)", "Review", snap.projects[0] ? `project:${snap.projects[0].id}` : "today")}
        ${tile("Someday", "☁", counts.someday, counts.stale_someday ? `${counts.stale_someday} untouched ${counts.someday_threshold_days}+ days` : `Nothing untouched ${counts.someday_threshold_days}+ days`,
          "var(--secondary)", "Browse", "someday")}
      </div>
      <div class="follow">
        <div class="top">Follow-through · 7 days<span>${counts.kept} of ${counts.committed} kept</span></div>
        <div class="bar"><i style="width:${share * 100}%"></i></div>
        ${counts.recommitted ? `<p>Recommitted ${counts.recommitted_days} of the last 7 days: <b>${esc(counts.recommitted)}</b></p>` : ""}
      </div>
      <div class="section upnext">
        <div class="section-head"><b>UP NEXT</b><span>${snap.available.length ? `${snap.available.length} available` : ""}</span></div>
        <div class="rows">
          ${snap.available.length ? "" : `<div class="empty"><span>No next actions left. Clarify the inbox to add more.</span></div>`}
          ${snap.available.map((t) => `<div class="up"><div class="text"><div class="title">${esc(t.title)}</div>${meta(t) ? `<div class="meta">${esc(meta(t))}</div>` : ""}</div>
            <button class="plus" data-commit="${esc(t.id)}">＋ Today</button></div>`).join("")}
        </div>
      </div>
    </div>
    <footer>
      <button class="round" data-capture title="Quick capture">＋</button>
      <button class="wide" data-view="today">Open Lekon</button>
      <button class="round" data-view="today" title="Settings">⚙︎</button>
    </footer>`;
}

async function refresh() {
  [snap, counts] = await Promise.all([invoke("snapshot"), invoke("glance_counts")]);
  render();
}

async function act(call) {
  try { await call(); failure = null; } catch (error) { failure = String(error); }
  await refresh();
}

document.addEventListener("click", (event) => {
  const target = event.target.closest("[data-toggle],[data-commit],[data-view],[data-capture]");
  if (!target) return;
  if (target.dataset.toggle) return act(() => invoke(target.dataset.done === "true" ? "reopen" : "complete", { id: target.dataset.toggle }));
  if (target.dataset.commit) return act(() => invoke("set_today", { id: target.dataset.commit, on: true }));
  invoke("open_main", { view: target.dataset.view ?? null, capture: "capture" in target.dataset });
});
document.addEventListener("keydown", (event) => { if (event.key === "Escape") invoke("close_glance"); });

/// Frame pacing of the slide, logged to the terminal like the notch's.
function watchFrames(name) {
  const stamps = [];
  const end = performance.now() + 560;
  const step = (t) => {
    stamps.push(t);
    if (t < end) return requestAnimationFrame(step);
    const gaps = stamps.slice(1).map((s, i) => s - stamps[i]);
    invoke("notch_ready", { label: `glance ${name}: ${gaps.length} frames, worst gap ${Math.max(...gaps).toFixed(1)} ms, ${gaps.filter((g) => g > 25).length} frames over 25 ms; total` });
  };
  requestAnimationFrame(step);
}

listen("glance-open", async ({ payload: open }) => {
  if (open) {
    await refresh();
    // One frame on screen hidden first, so the slide starts from the edge instead of appearing in place.
    requestAnimationFrame(() => requestAnimationFrame(() => { sheet.classList.add("shown"); watchFrames("open"); }));
  } else {
    sheet.classList.remove("shown");
    watchFrames("close");
  }
});
listen("changed", () => { if (sheet.classList.contains("shown")) refresh(); });
