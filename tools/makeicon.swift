import AppKit

func baseImage() -> NSImage {
    let s: CGFloat = 1024
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let inset = s * 0.045
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.2, yRadius: s * 0.2)
    let grad = NSGradient(colors: [
        NSColor(srgbRed: 0.16, green: 0.38, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 0.45, green: 0.20, blue: 0.85, alpha: 1)
    ])!
    grad.draw(in: path, angle: -45)
    NSColor(white: 1, alpha: 0.96).setFill()
    let heights: [CGFloat] = [0.26, 0.42, 0.60, 0.74, 0.60, 0.42, 0.26]
    let barW = s * 0.052
    let gap = s * 0.026
    let total = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
    var x = (s - total) / 2
    for h in heights {
        let bh = s * h
        let r = NSRect(x: x, y: (s - bh) / 2, width: barW, height: bh)
        NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2).fill()
        x += barW + gap
    }
    img.unlockFocus()
    return img
}

func png(_ base: NSImage, size: Int) -> Data {
    let s = CGFloat(size)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    NSGraphicsContext.current?.imageInterpolation = .high
    base.draw(in: NSRect(x: 0, y: 0, width: s, height: s),
              from: NSRect(x: 0, y: 0, width: 1024, height: 1024),
              operation: .copy, fraction: 1)
    img.unlockFocus()
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
}

let base = baseImage()
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let specs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, size) in specs {
    try! png(base, size: size).write(to: dir.appendingPathComponent("\(name).png"))
}
print("icons written")
