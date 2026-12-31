// Draws the app icon: swift Support/icon.swift <folder.iconset>
import AppKit

let folder = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for (points, scale) in [16, 32, 128, 256, 512].flatMap({ size in [1, 2].map { (size, $0) } }) {
    let side = CGFloat(points * scale)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side), bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let tile = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.1, dy: side * 0.1)
    let shape = NSBezierPath(roundedRect: tile, xRadius: side * 0.18, yRadius: side * 0.18)
    NSGradient(starting: NSColor(red: 0.35, green: 0.85, blue: 0.75, alpha: 1),
               ending: NSColor(red: 0.08, green: 0.35, blue: 0.75, alpha: 1))!.draw(in: shape, angle: -70)
    let style = NSImage.SymbolConfiguration(pointSize: side * 0.36, weight: .semibold).applying(.init(paletteColors: [.white]))
    let symbol = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: nil)!.withSymbolConfiguration(style)!
    symbol.draw(in: NSRect(x: (side - symbol.size.width) / 2, y: (side - symbol.size.height) / 2,
                           width: symbol.size.width, height: symbol.size.height))
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(filePath: folder).appending(path: name))
}
