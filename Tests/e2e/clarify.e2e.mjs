export const name = "clarify an inbox item as a next action";

// Menu Pickers expose every option under one identifier and key events on the main window would
// activate the app, so this drives the sidebar and the card through app ops and AXPress only.
export default async ({ d, expect, log }) => {
  const title = `e2e clarify ${Date.now()}`;

  await d.call("lekon.capture.show");
  await d.waitForNode("capture.bar.field");
  await d.type(title, "capture.bar.field");
  await d.key("return");
  const { id } = await d.waitFor(async () => d.call("lekon.task.find", { title }).catch(() => undefined), {
    desc: "capture to reach the inbox",
  });
  await d.call("lekon.navigate", { destination: "inbox" });
  await d.waitForNode(`inbox.clarify.${id}`);
  await d.perform(`inbox.clarify.${id}`);

  for (const identifier of ["clarify.title", "clarify.status", "clarify.project", "clarify.due", "clarify.save"]) {
    await d.waitForNode(identifier);
  }
  await d.call("lekon.clarify.set", { field: "status", value: "next_action" });
  await d.waitForNode("clarify.save", { enabled: true });
  await d.perform("clarify.save");

  await d.waitFor(async () => (await d.call("lekon.task.find", { title })).status === "next_action", {
    desc: "task to become next_action",
  });
  log(`"${title}" is next_action`);
};
