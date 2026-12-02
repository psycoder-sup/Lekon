const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const shape = document.getElementById("shape");
const core = document.getElementById("core");
let notch = { width: 180, height: 32 };
let snap = null;
let open = false;
let collapse = null;
/// While Glance is open the notch stays collapsed and any click on it closes Glance (TodayNotchController).
let glanceOpen = false;
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const measure = document.createElement("canvas").getContext("2d");

/// Both wings grow with the counts so the shape stays centred on the hardware notch (TodayNotchView.wing).
function wing(text) {
  measure.font = "600 13px -apple-system";
  return Math.max(34, Math.ceil(measure.measureText(text).width) + 8 + 6);
}

function render() {
  if (!snap) return;
  const counts = `${snap.remaining}/${snap.next_action_count}`;
  document.getElementById("counts").textContent = open ? snap.remaining : counts;
  shape.style.setProperty("--h", `${notch.height}px`);
  core.style.setProperty("--w", `${open ? 420 : notch.width + wing(counts) * 2}px`);
  shape.classList.toggle("open", open);
  const items = [...snap.must.map((t) => [t, "MUST"]), ...snap.committed.map((t) => [t, ""])];
  document.getElementById("list").innerHTML = items.length
    ? items.map(([t, tag]) => `<div class="task ${t.status === "done" ? "done" : ""}">
        <button class="check" data-complete="${esc(t.id)}" ${t.status === "done" ? "disabled" : ""}>${t.status === "done" ? "✓" : ""}</button>
        <span>${esc(t.title)}</span>${tag ? `<span class="tag">${tag}</span>` : ""}</div>`).join("")
    : `<div class="empty">Nothing committed yet.</div>`;
  report();
}

/// Rust hit-tests the pointer against this rect, flares included, every frame of the animation.
let reportUntil = 0;
function report() {
  reportUntil = performance.now() + 500;
  const tick = () => {
    const r = core.getBoundingClientRect();
    const tr = parseFloat(getComputedStyle(shape).getPropertyValue("--tr")) || 6;
    invoke("notch_shape", { x: r.left - tr, y: r.top, w: r.width + tr * 2, h: r.height });
    if (performance.now() < reportUntil) requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
}

/// Frame pacing of the expand/collapse animation, logged to the terminal.
function watchFrames(name) {
  const stamps = [];
  const end = performance.now() + 450;
  const step = (t) => {
    stamps.push(t);
    if (t < end) return requestAnimationFrame(step);
    const gaps = stamps.slice(1).map((s, i) => s - stamps[i]);
    const slow = gaps.filter((g) => g > 1000 / 60 * 1.5).length;
    invoke("notch_ready", { label: `notch ${name}: ${gaps.length} frames, worst gap ${Math.max(...gaps).toFixed(1)} ms, ${slow} frames over 25 ms; total` });
  };
  requestAnimationFrame(step);
}

function setOpen(value) {
  clearTimeout(collapse);
  collapse = null;
  if (open === value) return;
  open = value;
  render();
  watchFrames(open ? "expand" : "collapse");
}

listen("notch-hover", ({ payload: inside }) => {
  if (glanceOpen) return;
  if (inside) return setOpen(true);
  if (open && !collapse) collapse = setTimeout(() => setOpen(false), 300);
});
listen("glance-open", ({ payload }) => { glanceOpen = payload; if (glanceOpen) setOpen(false); });
listen("notch-geometry", ({ payload }) => { notch = payload; render(); });
listen("changed", async () => { snap = await invoke("snapshot"); render(); });

document.addEventListener("click", (event) => {
  if (glanceOpen || event.target.closest("#sun")) return invoke("toggle_glance");
  const done = event.target.closest("[data-complete]");
  if (done) return invoke("complete", { id: done.dataset.complete });
});

(async () => {
  notch = await invoke("notch_geometry");
  snap = await invoke("snapshot");
  render();
  requestAnimationFrame(() => invoke("notch_ready", { label: "notch" }));
})();
