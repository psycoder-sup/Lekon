export const name = "a synthesized click on native AppKit buttons opens and cancels the capture sheet";

// The toolbar's Capture button and the sheet's Cancel button are AppKit controls: a mouse-down runs a
// tracking loop that ends only on a mouse-up, so lekon.main.click must deliver the up through the event
// queue or the request never returns.
const button = (windows, d, label) => d.find(windows, (node) => node.role === "AXButton" && node.label === label);
const mainWindow = (windows) => windows.find((w) => w.identifier?.startsWith("main-"));

async function click(d, node) {
  const { frame } = node;
  await d.call("lekon.main.click", { x: frame.x + frame.width / 2, y: frame.y + frame.height / 2 }, 5000);
}

export default async ({ d, expect, log }) => {
  const capture = button(await d.tree(), d, "Capture");
  expect(capture).toBeTruthy();
  await click(d, capture);
  const cancel = await d.waitFor(
    async () => {
      const main = mainWindow(await d.tree());
      return main && button([main], d, "Cancel capture");
    },
    { desc: "the toolbar's Capture button to open the capture sheet" }
  );
  log("Capture opened the sheet");

  await click(d, cancel);
  await d.waitFor(async () => !button([mainWindow(await d.tree())], d, "Cancel capture"), { desc: "Cancel to close the sheet" });
  log("Cancel closed it");
};
