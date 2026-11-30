export const name = "capture bar saves to the inbox";

export default async ({ d, expect, log }) => {
  const title = `e2e capture ${Date.now()}`;

  await d.call("lekon.capture.show");
  await d.waitForNode("capture.bar.field");

  await d.type(title, "capture.bar.field");
  await d.key("return");

  await d.waitFor(async () => (await d.call("lekon.inbox.titles")).includes(title), {
    desc: "capture to reach the inbox",
  });
  await d.waitFor(async () => d.find(await d.tree(), "capture.bar.field") === undefined, {
    desc: "capture bar to close",
  });
  log(`inbox holds "${title}"`);
};
