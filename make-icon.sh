#!/bin/bash
# Draws the app icon (a white battery-with-bolt SF Symbol on a green squircle) and packs
# it into Ampli.icns. Ampli.icns is committed; rerun this only to change the icon.
set -euo pipefail
cd "$(dirname "$0")"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

swift - "$WORK/icon.png" <<'SWIFT'
import AppKit
let size = 1024.0
let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
    // macOS icon grid: the squircle fills ~80% of the canvas, centered.
    let body = rect.insetBy(dx: size * 0.1, dy: size * 0.1)
    NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225).addClip()
    NSGradient(starting: NSColor(srgbRed: 0.30, green: 0.80, blue: 0.45, alpha: 1),
               ending: NSColor(srgbRed: 0.05, green: 0.45, blue: 0.25, alpha: 1))!.draw(in: body, angle: -90)
    let symbol = NSImage(systemSymbolName: "battery.100percent.bolt", accessibilityDescription: nil)!
        .withSymbolConfiguration(.init(pointSize: size * 0.32, weight: .semibold).applying(.init(paletteColors: [.white])))!
    symbol.draw(in: NSRect(x: (size - symbol.size.width) / 2, y: (size - symbol.size.height) / 2,
                           width: symbol.size.width, height: symbol.size.height))
    return true
}
let rep = NSBitmapImageRep(cgImage: image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
rep.size = NSSize(width: size, height: size)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
SWIFT

mkdir "$WORK/Ampli.iconset"
for px in 16 32 128 256 512; do
    sips -z $px $px "$WORK/icon.png" --out "$WORK/Ampli.iconset/icon_${px}x${px}.png" >/dev/null
    sips -z $((px * 2)) $((px * 2)) "$WORK/icon.png" --out "$WORK/Ampli.iconset/icon_${px}x${px}@2x.png" >/dev/null
done
iconutil -c icns "$WORK/Ampli.iconset" -o Ampli.icns
echo "wrote Ampli.icns"
