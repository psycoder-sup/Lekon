export const name = "a click on a sidebar row's center opens that row, and Today is drawn where it is laid out, right under the title bar";

// Each row and the page title it opens. A click synthesized at the row's accessibility frame center
// lands where the pointer would, so a row that draws or hit-tests offset from its frame opens a neighbour.
const ROWS = [
  ["sidebar.inbox", "Inbox"],
  ["sidebar.next_action", "Next actions"],
  ["sidebar.done", "Done"],
  ["sidebar.search", "Search"],
  ["sidebar.projects", "Projects"],
  ["sidebar.contexts", "Contexts"],
  ["sidebar.dropped", "Dropped"],
  ["sidebar.today", "Today"],
];

export default async ({ d, expect, log }) => {
  await d.call("lekon.navigate", { destination: "today" });
  const windows = await d.tree();
  const today = d.find(windows, "sidebar.today");
  const toggle = d.find(windows, (node) => node.role === "AXButton" && /^(Hide|Show) Sidebar$/.test(node.label ?? ""));
  expect(today).toBeTruthy();
  expect(toggle).toBeTruthy();
  // The sidebar list starts 6 points below the title bar; a list that also scrolled under it would leave a title-bar-tall gap.
  const gap = today.frame.y - (toggle.frame.y + toggle.frame.height);
  log(`gap between the title bar and Today: ${gap}`);
  expect(gap >= 0 && gap <= 12).toBe(true);
  // Today is the list's first row, so AppKit draws it at the top of the list's document. Its accessibility frame follows SwiftUI's
  // layout, where clicks and hover land, so the two must agree; on macOS 27 an inset applied twice drew it a title bar lower.
  const { documentTop } = await d.call("lekon.main.sidebar");
  log(`Today drawn at ${documentTop}, laid out at ${today.frame.y}`);
  expect(Math.abs(documentTop - today.frame.y) <= 1).toBe(true);

  for (const [id, title] of ROWS) {
    const { frame } = d.find(await d.tree(), id);
    await d.call("lekon.main.click", { x: frame.x + frame.width / 2, y: frame.y + frame.height / 2 });
    await d.waitFor(async () => d.find(await d.tree(), "page.title")?.value === title, {
      desc: `${id} to open ${title}, not a neighbouring row`,
    });
    log(`${id} → ${title}`);
  }
};
