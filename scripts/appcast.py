#!/usr/bin/env python3
"""Maintains the Sparkle update feed for scripts/release.sh.

  appcast.py add --feed FILE --bundle-id ID --version V --build N --url URL
                 --length BYTES --signature SIG --minimum-system V
      Creates FILE if needed and puts this build first. Running it again for the
      same build replaces that entry.
  appcast.py check --feed FILE --bundle-id ID
      Exits 1 unless FILE is a feed this script wrote for that bundle id.
"""
import argparse
from email.utils import formatdate
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)


def channel_title(bundle_id):
    # The title marks whose feed this is, so one app's updates never land in another's feed.
    return f"Lekon updates ({bundle_id})"


def load(path, bundle_id):
    """Returns (tree, channel), or raises ValueError if the file is some other feed."""
    try:
        tree = ET.parse(path)
    except ET.ParseError as error:
        raise ValueError(f"{path} is not well-formed XML: {error}")
    channel = tree.getroot().find("channel") if tree.getroot().tag == "rss" else None
    title = channel.findtext("title") if channel is not None else None
    if title != channel_title(bundle_id):
        raise ValueError(f"{path} has the title {title!r}, expected {channel_title(bundle_id)!r}")
    return tree, channel


def add(arguments):
    path = Path(arguments.feed)
    if path.exists():
        tree, channel = load(path, arguments.bundle_id)
    else:
        root = ET.Element("rss", {"version": "2.0"})
        channel = ET.SubElement(root, "channel")
        ET.SubElement(channel, "title").text = channel_title(arguments.bundle_id)
        tree = ET.ElementTree(root)
    for item in channel.findall("item"):
        if item.findtext(f"{{{SPARKLE}}}version") == arguments.build:
            channel.remove(item)
    item = ET.Element("item")
    ET.SubElement(item, "title").text = arguments.version
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, f"{{{SPARKLE}}}version").text = arguments.build
    ET.SubElement(item, f"{{{SPARKLE}}}shortVersionString").text = arguments.version
    ET.SubElement(item, f"{{{SPARKLE}}}minimumSystemVersion").text = arguments.minimum_system
    ET.SubElement(item, "enclosure", {
        "url": arguments.url, "length": str(arguments.length), "type": "application/octet-stream",
        f"{{{SPARKLE}}}edSignature": arguments.signature,
    })
    first = next((index for index, child in enumerate(channel) if child.tag == "item"), len(channel))
    channel.insert(first, item)
    ET.indent(tree)
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as file:
        tree.write(file, encoding="utf-8", xml_declaration=True)
        file.write(b"\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("add", "check"):
        command = commands.add_parser(name)
        command.add_argument("--feed", required=True)
        command.add_argument("--bundle-id", required=True)
        if name == "add":
            command.add_argument("--version", required=True)
            command.add_argument("--build", required=True)
            command.add_argument("--url", required=True)
            command.add_argument("--length", required=True, type=int)
            command.add_argument("--signature", required=True)
            command.add_argument("--minimum-system", required=True)
    arguments = parser.parse_args()
    try:
        if arguments.command == "add":
            add(arguments)
        else:
            load(arguments.feed, arguments.bundle_id)
    except ValueError as error:
        print(f"appcast.py: {error}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
