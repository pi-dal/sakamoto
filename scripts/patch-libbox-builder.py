#!/usr/bin/env python3
"""Patch the pinned upstream libbox builder for the private sakamoto bindings.

Usage: patch-libbox-builder.py <sing-box copy> <apple|android> <version tag>

Both targets: fix the native version tag, bind the local Go packages into the
same Go runtime, and route archive builds through the size-policy go wrapper.
Apple only: drop the USB/IP service tag. No generator or subscription path
can produce a USB/IP service (sing-box subscriptions keep only outbounds), and
the NetworkExtension runs under a 50 MiB ceiling. Outbound tags such as
with_naive_outbound, with_openvpn and with_openconnect stay: a sing-box
subscription may carry those node types.
"""
from pathlib import Path
import json
import sys

PACKAGES = {
    "apple": ["mobilecore", "mobileexperiment", "mobilegen", "mobilelocation"],
    "android": ["mobilecore", "mobileexperiment"],
}
APPLE_UNUSED_TAGS = ["with_usbip"]
TAG_LINE = ('sharedTags = append(sharedTags, "with_gvisor", "with_quic", "with_wireguard", "with_utls", '
            '"with_naive_outbound", "with_clash_api", "with_usbip", "with_openvpn", "with_openconnect", '
            '"badlinkname", "tfogo_checklinkname0")')
MARKER = "// sakamoto builder patch"


def replace_once(source: str, anchor: str, replacement: str, what: str) -> str:
    if source.count(anchor) != 1:
        raise RuntimeError(f"Upstream builder drift: {what}")
    return source.replace(anchor, replacement)


def patch(root: Path, target: str, tag: str) -> None:
    if target not in PACKAGES:
        raise ValueError("target must be apple or android")
    path = root / "cmd/internal/build_libbox/main.go"
    source = path.read_text()
    if MARKER in source:
        if f"{MARKER}: {target}\n" not in source:
            raise RuntimeError("Builder already patched for another target; use a fresh copy")
        return
    imports = "".join(f'\n\t_ "github.com/pi-dal/sakamoto/pkg/{name}"' for name in PACKAGES[target])
    bound = "".join(f', "github.com/pi-dal/sakamoto/pkg/{name}"' for name in PACKAGES[target])
    function = "func buildApple() {" if target == "apple" else "func buildAndroid() {"
    source = replace_once(source, 'currentTag, err := build_shared.ReadTag()\n\tif err != nil {\n\t\tcurrentTag = "unknown"\n\t}',
                          "currentTag := " + json.dumps(tag), "native version tag")
    source = replace_once(source, '_ "github.com/sagernet/gomobile"', '_ "github.com/sagernet/gomobile"' + imports, "imports")
    anchor = 'args = append(args, "./experimental/libbox")'
    if source.count(anchor) != 2:
        raise RuntimeError("Upstream builder drift: bind targets")
    position = source.index(function) if target == "apple" else 0
    source = source[:position] + source[position:].replace(anchor, 'args = append(args, "./experimental/libbox"' + bound + ")", 1)
    source = replace_once(source, function, function + f"\n\t{MARKER}: {target}\n"
                          '\tif wrapper := os.Getenv("SAKAMOTO_MOBILE_GO_BIN"); wrapper != "" {\n'
                          '\t\tif err := os.Setenv("PATH", wrapper+string(os.PathListSeparator)+os.Getenv("PATH")); err != nil {\n'
                          '\t\t\tpanic(err)\n\t\t}\n\t}', "builder function")
    if target == "apple":
        kept = [t for t in json.loads("[" + TAG_LINE.split("(sharedTags, ", 1)[1].rstrip(")") + "]") if t not in APPLE_UNUSED_TAGS]
        source = replace_once(source, TAG_LINE, "sharedTags = append(sharedTags, " + ", ".join(json.dumps(t) for t in kept) + ")", "shared tags")
    path.write_text(source)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    patch(Path(sys.argv[1]), sys.argv[2], sys.argv[3])
