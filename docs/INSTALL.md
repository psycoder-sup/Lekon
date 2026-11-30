# Install Lekon

Lekon needs a Mac with Apple silicon and macOS 14 or later.

## Install

1. Download [Lekon.dmg](https://github.com/psycoder-sup/Lekon/releases/latest/download/Lekon.dmg), the latest release. Every version, with its notes, is on the [releases page](https://github.com/psycoder-sup/Lekon/releases).
2. Open the disk image and drag **Lekon** onto **Applications**.
3. Eject the disk image, then open Lekon from Applications.

The first time, macOS says Lekon was downloaded from the internet and asks you to confirm. Choose **Open**. Lekon is signed and checked by Apple, so you should not see a warning that it cannot be opened. If you do, the download is damaged; delete it and download it again.

## First launch

Lekon opens on an empty Inbox. Press **Command-Shift-L** in any app to capture a thought, or use **File > Capture…** in Lekon.

Your data stays on your Mac, in `~/Library/Application Support/app.lekon.mac/lekon.sqlite`. Lekon has no account and no sync.

## Connect your assistant

Lekon comes with a helper that lets an assistant such as Claude read your Inbox and file things for you. Lekon never changes your assistant's settings itself: you confirm in the assistant, or copy one thing across.

Install Lekon first, then open **Lekon > Settings… > Assistant** (Command-comma).

**Claude Desktop.** Choose **Connect to Claude Desktop**. Claude Desktop opens on the Lekon extension; choose **Install** there. Then ask Claude to "capture buy milk in Lekon". If Claude Desktop is not on your Mac, Lekon says so and links to its download.

You can also download `Lekon-<version>.mcpb` from the [releases page](https://github.com/psycoder-sup/Lekon/releases/latest) and double-click it. It is the same extension. Either way Lekon must be installed: the extension holds no helper of its own and starts the one inside the Lekon app, wherever you keep the app. Without Lekon, Claude Desktop reports that the server could not start and its log says to install Lekon.

If you added Lekon to Claude Desktop by hand before, remove the `"lekon"` entry from **Settings > Developer > Edit Config** so Claude does not see Lekon twice.

**Claude Code.** Choose **Copy Command**, paste it into Terminal, and press Return. Start a new Claude Code session and ask it to "capture buy milk in Lekon".

**Other MCP clients.** Choose **Copy MCP Config** and paste it into the client's MCP configuration. If the file already lists servers, add only the `"lekon"` entry to `"mcpServers"`. Quit and reopen the client.

The two copy actions are also in the **Lekon** menu. The command and the configuration contain the helper's location inside the app. If you move Lekon, copy them again. The Claude Desktop extension keeps working after a move.

The assistant works while Lekon is closed.

## Updates

Lekon checks for updates by itself once you allow it, and **Lekon > Check for Updates…** checks now. After an update, start a new assistant session so it uses the updated helper. The Claude Desktop extension needs no update of its own: it always starts the helper of the Lekon you have. An assistant that is still running the old helper is told to update and cannot change anything.

## Suggestions (optional)

Suggestions are off until you turn them on in **Lekon > Settings… > Suggestions**. They use the Claude Code you already installed and signed in to, under your own plan. The pane explains what is sent.

## Uninstall

Drag Lekon from Applications to the Trash. To delete your data as well, delete `~/Library/Application Support/app.lekon.mac`. Remove the `lekon` entry from your assistant: for Claude Code with `claude mcp remove lekon`, for Claude Desktop under **Settings > Extensions**.
