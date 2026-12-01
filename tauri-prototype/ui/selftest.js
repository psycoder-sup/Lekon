// Drives the main window's real UI code paths (capture, edit, commit, complete, new project) and logs PASS/FAIL.
// Runs only when the app starts with LEKON_TAURI_SELFTEST=1, on scratch data.
(async () => {
  const { invoke } = window.__TAURI__.core;
  const log = (line) => invoke("selftest_log", { line });
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const settle = () => wait(400);
  const check = async (name, ok) => log(`${ok ? "PASS" : "FAIL"} ${name}`);
  const snap = () => invoke("snapshot");
  const title = `Selftest ${Date.now()}`;
  try {
    await wait(800);
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "n", metaKey: true }));
    await check("cmd-N opens capture", document.getElementById("capture").open);
    document.getElementById("captureTitle").value = title;
    document.getElementById("captureForm").requestSubmit(document.querySelector("#captureForm .primary"));
    await settle();
    let task = (await snap()).tasks.find((t) => t.title === title);
    await check("capture lands in Inbox", task?.status === "inbox" && !document.getElementById("capture").open);

    document.querySelector('[data-view="inbox"]').click();
    await settle();
    document.querySelector(`[data-edit="${task.id}"]`).click();
    await check("row click opens editor", document.getElementById("editor").open);
    document.getElementById("fStatus").value = "next_action";
    document.getElementById("fEstimate").value = "15";
    document.getElementById("fTitle").value = `${title} edited`;
    document.getElementById("editorForm").requestSubmit(document.querySelector("#editorForm .primary"));
    await settle();
    task = (await snap()).tasks.find((t) => t.id === task.id);
    await check("edit saves title, list, estimate", task.title === `${title} edited` && task.status === "next_action" && task.estimate_minutes === 15);

    document.querySelector('[data-view="today"]').click();
    await settle();
    const before = (await snap()).remaining;
    document.querySelector(`[data-today="${task.id}"]`).click();
    await settle();
    let s = await snap();
    await check("Today button commits", s.committed_ids.includes(task.id) && s.remaining === before + 1);

    document.querySelector(`[data-complete="${task.id}"]`).click();
    await wait(700);
    s = await snap();
    await check("check completes and Today count drops", s.tasks.find((t) => t.id === task.id).status === "done" && s.remaining === before);

    document.getElementById("addProject").click();
    document.getElementById("captureTitle").value = "Selftest project";
    document.getElementById("captureForm").requestSubmit(document.querySelector("#captureForm .primary"));
    await settle();
    await check("new project appears in sidebar", [...document.querySelectorAll("nav .item")].some((b) => b.textContent.includes("Selftest project")));
  } catch (error) {
    await log(`FAIL threw ${error}`);
  }
  await log("DONE");
})();
