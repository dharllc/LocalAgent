// Draws the app icon and writes every size of it. scripts/build.sh makes the app's .icns
// from these files.
//
//   swift scripts/make-icon.swift            write assets/AppIcon.appiconset (run in electron/)
//   swift scripts/make-icon.swift <folder>   write the same files somewhere else
//
// The icon is drawn here, in code, so it can be changed and made again without a design
// tool: a speech bubble (the app is a chat) holding a chip (the model runs on this Mac),
// on the rounded square macOS icons sit on. Everything is laid out on a 1024-point canvas
// and scaled to each size.
import AppKit

let canvas: CGFloat = 1024

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        red: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func draw(in context: CGContext) {
    let space = CGColorSpaceCreateDeviceRGB()

    // The plate: the 824-point rounded square of a macOS icon, with its soft shadow.
    let plate = roundedRect(CGRect(x: 100, y: 100, width: 824, height: 824), radius: 185)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: color(0x000000, alpha: 0.3))
    context.addPath(plate)
    context.setFillColor(color(0x1B1F5E))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(plate)
    context.clip()
    let background = CGGradient(
        colorsSpace: space,
        colors: [color(0x4C5FE0), color(0x1A1D5C)] as CFArray,
        locations: [0, 1]
    )!
    context.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // A little light from above, so the plate is not flat.
    let light = CGGradient(
        colorsSpace: space,
        colors: [color(0xFFFFFF, alpha: 0.22), color(0xFFFFFF, alpha: 0)] as CFArray,
        locations: [0, 1]
    )!
    context.drawRadialGradient(
        light,
        startCenter: CGPoint(x: 512, y: 960),
        startRadius: 0,
        endCenter: CGPoint(x: 512, y: 960),
        endRadius: 620,
        options: []
    )
    context.restoreGState()

    // The bubble, with its tail at the bottom left.
    let bubble = CGMutablePath()
    bubble.addPath(roundedRect(CGRect(x: 242, y: 392, width: 540, height: 372), radius: 112))
    bubble.move(to: CGPoint(x: 356, y: 410))
    bubble.addLine(to: CGPoint(x: 318, y: 272))
    bubble.addLine(to: CGPoint(x: 492, y: 410))
    bubble.closeSubpath()
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x0A0C33, alpha: 0.45))
    // One layer, so the shadow is cast by the whole shape and not by its outline onto its fill.
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    context.setFillColor(color(0xFFFFFF))
    context.setStrokeColor(color(0xFFFFFF))
    context.setLineWidth(20)
    context.setLineJoin(.round)
    context.addPath(bubble)
    context.drawPath(using: .fillStroke)
    context.endTransparencyLayer()
    context.restoreGState()

    // The chip: a body, three pins on each side, and a core.
    let ink = color(0x2B33A6)
    let center = CGPoint(x: 512, y: 578)
    let body: CGFloat = 168
    let pinLength: CGFloat = 40
    let pinWidth: CGFloat = 20
    context.setFillColor(ink)
    for offset in [-52, 0, 52] as [CGFloat] {
        let reach = body / 2 + pinLength
        let across = CGRect(x: center.x - reach, y: center.y + offset - pinWidth / 2, width: reach * 2, height: pinWidth)
        let along = CGRect(x: center.x + offset - pinWidth / 2, y: center.y - reach, width: pinWidth, height: reach * 2)
        context.addPath(roundedRect(across, radius: pinWidth / 2))
        context.addPath(roundedRect(along, radius: pinWidth / 2))
    }
    context.fillPath()
    let bodyRect = CGRect(x: center.x - body / 2, y: center.y - body / 2, width: body, height: body)
    context.addPath(roundedRect(bodyRect, radius: 36))
    context.fillPath()
    context.setFillColor(color(0xFFFFFF))
    context.addPath(roundedRect(bodyRect.insetBy(dx: 50, dy: 50), radius: 14))
    context.fillPath()
}

func png(pixels: Int) -> Data {
    let context = CGContext(
        data: nil,
        width: pixels,
        height: pixels,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.interpolationQuality = .high
    context.scaleBy(x: CGFloat(pixels) / canvas, y: CGFloat(pixels) / canvas)
    draw(in: context)
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

let arguments = CommandLine.arguments.dropFirst()
let folder = URL(
    filePath: arguments.first ?? "assets/AppIcon.appiconset",
    directoryHint: .isDirectory
)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(points).png" : "icon_\(points)@2x.png"
        try png(pixels: points * scale).write(to: folder.appending(path: name))
        images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try json.write(to: folder.appending(path: "Contents.json"))
print("Wrote \(images.count) images to \(folder.path)")
