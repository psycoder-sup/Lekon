export const name = "two Macs sync a capture, a completion and an Undo through the local stack, get Realtime pokes, pause sync, and delete the account";
export const timeout = 240000;

import { pathToFileURL } from "node:url";
import { execFileSync } from "node:child_process";

// Run by e2e/sync-two-macs.sh: `d` drives Mac A, LEKON_E2E_PEER_SOCK names Mac B. Both are isolated instances with their own empty
// databases, pointed at the local Supabase stack. Typing goes only into A's capture bar; everything else is an app op.
export default async ({ d, expect, log }) => {
  const peerSock = process.env.LEKON_E2E_PEER_SOCK, kitLib = process.env.LEKON_E2E_KIT_LIB;
  if (!peerSock || !kitLib) throw new Error("LEKON_E2E_PEER_SOCK or LEKON_E2E_KIT_LIB is not set; run e2e/sync-two-macs.sh");
  const { client } = await import(pathToFileURL(kitLib).href);
  const b = client({ sock: peerSock, timeoutMs: 60000 });
  // B's preferences domain (InstanceScope): a run that stopped while B's sync was off must not leave the next run's B off.
  const domainB = "app.lekon.mac.e2e.syncB";
  const forgetSwitch = () => { try { execFileSync("defaults", ["delete", domainB, "syncEnabled"], { stdio: "ignore" }); } catch {} };
  forgetSwitch();
  const stamp = Date.now();
  const email = `e2e-${stamp}@example.com`;
  // Passes the app's PasswordRule (10+ characters, lowercase, uppercase, digit, symbol), which sign-up checks before any call.
  const password = `Two macs ${stamp}!`;

  await d.call("lekon.sync.signIn", { email, password, create: true }, 60000);
  await b.call("lekon.sync.signIn", { email, password }, 60000);
  const synced = async (mac) => {
    const status = await mac.call("lekon.sync.now", {}, 60000);
    expect(status.phase).toBe("upToDate");
    return status;
  };
  await synced(d);
  await synced(b);
  log(`signed in both Macs as ${email}`);

  async function captureOnA(title) {
    await d.call("lekon.capture.show");
    await d.waitForNode("capture.bar.field");
    await d.type(title, "capture.bar.field");
    await d.key("return");
    await d.waitFor(async () => (await d.call("lekon.inbox.titles")).includes(title), { desc: `"${title}" in A's inbox` });
  }

  // 1. A capture on A reaches B.
  const first = `e2e sync capture ${stamp}`;
  await captureOnA(first);
  expect((await synced(d)).pending).toBe(0);
  await synced(b);
  expect((await b.call("lekon.inbox.titles")).includes(first)).toBe(true);
  log(`B has "${first}"`);

  // 2. B completes it; A sees it done.
  await b.call("lekon.task.complete", { title: first });
  await synced(b);
  await synced(d);
  expect((await d.call("lekon.task.find", { title: first })).status).toBe("done");
  log(`A sees "${first}" done`);

  // 3. A captures again, B gets it, A undoes it, B loses it.
  const second = `e2e sync undo ${stamp}`;
  await captureOnA(second);
  await synced(d);
  await synced(b);
  expect((await b.call("lekon.inbox.titles")).includes(second)).toBe(true);
  await d.call("lekon.capture.undo");
  expect((await d.call("lekon.inbox.titles")).includes(second)).toBe(false);
  await synced(d);
  await synced(b);
  expect((await b.call("lekon.inbox.titles")).includes(second)).toBe(false);
  log(`the Undo on A removed "${second}" from B`);

  // 4. Phase 6: a Realtime poke. B never runs Sync Now here, and its fallback poll is minutes away: only the poke brings A's capture.
  await b.waitFor(async () => (await b.call("lekon.sync.state")).realtime === true, { desc: "B's Realtime subscription", timeoutMs: 30000 });
  const poked = `e2e sync poke ${stamp}`;
  await captureOnA(poked);
  await synced(d);
  await b.waitFor(async () => (await b.call("lekon.inbox.titles")).includes(poked), { desc: `"${poked}" on B by a poke`, timeoutMs: 20000 });
  log(`B got "${poked}" from a Realtime poke, without Sync Now`);

  // 5. Sync turned off on B from Terminal, with no click: the loop and Realtime stop, A's capture stays away, and B's own change waits.
  // Turned on again in the app, one pass sends B's change and brings A's.
  const kept = `e2e sync kept ${stamp}`;
  await captureOnA(kept);
  await synced(d);
  await synced(b);
  execFileSync("defaults", ["write", domainB, "syncEnabled", "-bool", "false"]);
  try {
    await b.waitFor(async () => { const s = await b.call("lekon.sync.state"); return !s.enabled && !s.running && !s.realtime && s.account === "signedIn"; },
      { desc: "B's sync off and still signed in", timeoutMs: 15000 });
    const whileOff = `e2e sync while off ${stamp}`;
    await captureOnA(whileOff);
    await synced(d);
    await b.call("lekon.task.complete", { title: kept });
    await new Promise((resolve) => setTimeout(resolve, 6000));
    expect((await b.call("lekon.inbox.titles")).includes(whileOff)).toBe(false);
    await synced(d);
    expect((await d.call("lekon.task.find", { title: kept })).status === "done").toBe(false);
    log(`B stayed off: no "${whileOff}", and its completion of "${kept}" waited`);
    expect((await b.call("lekon.sync.setEnabled", { on: true })).enabled).toBe(true);
    await b.waitFor(async () => (await b.call("lekon.inbox.titles")).includes(whileOff), { desc: `"${whileOff}" on B after sync is on`, timeoutMs: 30000 });
    expect((await synced(b)).pending).toBe(0);
    await synced(d);
    expect((await d.call("lekon.task.find", { title: kept })).status).toBe("done");
    log(`sync on again: B caught up with "${whileOff}", and A sees "${kept}" done`);
  } finally {
    forgetSwitch();
  }

  // 6. Phase 6: B deletes the account. B keeps its tasks as a local copy; the server has nothing left; A is signed out at its next sync.
  const deleted = await b.call("lekon.sync.deleteAccount", { password }, 60000);
  expect(deleted.error).toBe("");
  expect((await b.call("lekon.sync.state")).account).toBe("signedOut");
  expect((await b.call("lekon.inbox.titles")).includes(poked)).toBe(true);
  const left = execFileSync("docker", ["exec", process.env.LEKON_DB_CONTAINER ?? "supabase_db_lekon", "psql", "-X", "-q", "-t", "-A", "-U", "postgres", "-d", "postgres",
    "-c", `select count(*) from auth.users where email = '${email}'`]).toString().trim();
  expect(left).toBe("0");
  const afterA = await d.call("lekon.sync.now", {}, 60000);
  expect(afterA.phase).toBe("signedOut");
  await d.waitFor(async () => (await d.call("lekon.sync.state")).account === "signedOut", { desc: "A signed out", timeoutMs: 30000 });
  expect((await d.call("lekon.inbox.titles")).includes(poked)).toBe(true);
  log("B deleted the account; both Macs keep their tasks, and A is signed out");
};
