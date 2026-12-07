import AppKit
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 80, y: 80, width: size - 160, height: size - 160)
let path = NSBezierPath(roundedRect: rect, xRadius: 190, yRadius: 190)
NSGradient(colors: [NSColor(calibratedRed: 0.10, green: 0.36, blue: 0.85, alpha: 1),
                    NSColor(calibratedRed: 0.05, green: 0.70, blue: 0.62, alpha: 1)])!.draw(in: path, angle: -60)
let cfg = NSImage.SymbolConfiguration(pointSize: 520, weight: .medium)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
let sym = (NSImage(systemSymbolName: "network.badge.shield.half.filled", accessibilityDescription: nil)
           ?? NSImage(systemSymbolName: "network", accessibilityDescription: nil))!.withSymbolConfiguration(cfg)!
let s = sym.size
sym.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height))
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
