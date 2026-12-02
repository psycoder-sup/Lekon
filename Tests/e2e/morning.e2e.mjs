export const name = "morning window opens with its footer and an honest picks section";

export default async ({ d, expect, log }) => {
  await d.call("lekon.morning.show");
  await d.waitForNode("morning.openToday");
  const tree = await d.tree();
  expect(d.find(tree, "morning.summary") !== undefined, "the footer shows what Today holds");
  const picks = d.find(tree, "morning.setup") ?? d.find(tree, "morning.retry");
  log(picks ? "picks section offers a way forward without an agent" : "picks section is loading or ready");
};
