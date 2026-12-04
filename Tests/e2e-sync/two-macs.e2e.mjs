export const name = "two Macs sync a capture, a completion and an Undo through the local stack";
export const timeout = 180000;

import { pathToFileURL } from "node:url";

// Run by e2e/sync-two-macs.sh: `d` drives Mac A, LEKON_E2E_PEER_SOCK names Mac B. Both are isolated instances with their own empty
// databases, pointed at the local Supabase stack. Typing goes only into A's capture bar; everything else is an app op.
export default async ({ d, expect, log }) => {
  const peerSock = process.env.LEKON_E2E_PEER_SOCK, kitLib = process.env.LEKON_E2E_KIT_LIB;
  if (!peerSock || !kitLib) throw new Error("LEKON_E2E_PEER_SOCK or LEKON_E2E_KIT_LIB is not set; run e2e/sync-two-macs.sh");
  const { client } = await import(pathToFileURL(kitLib).href);
  const b = client({ sock: peerSock, timeoutMs: 60000 });
  const stamp = Date.now();
  const email = `e2e-${stamp}@example.com`;
  const password = `two macs ${stamp}`;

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
};
