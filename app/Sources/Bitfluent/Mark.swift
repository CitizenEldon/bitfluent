import AppKit
import SwiftUI

extension Color {
    init(light: NSColor, dark: NSColor) {
        self.init(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }

    private static func hex(_ value: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// The turquoise accent: fills and selection.
    static let brand = Color(light: hex(0x0A7B8A), dark: hex(0x0B7D8C))
    /// The accent for text and symbols on a plain background.
    static let brandInk = Color(light: hex(0x076674), dark: hex(0x56CDDD))
    static let good = Color(light: hex(0x15772F), dark: hex(0x3DD968))
    static let caution = Color(light: hex(0xB85F00), dark: hex(0xFFB340))
    static let bad = Color(light: hex(0xD42A20), dark: hex(0xFF6961))
    static let star = Color(light: hex(0xB85F00), dark: hex(0xFFB340))
}

/// The "Settle" mark, rambling speech settling into a clear line, in an 18-point box.
enum Mark {
    static let wave: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 2, y: 9))
        for (cx, cy, x) in [(3.5, 1.5, 5.0), (6.125, 14.6, 7.25), (7.925, 5.64, 8.6), (8.94, 10.68, 9.275), (9.41, 8.33, 9.545)] {
            p.addQuadCurve(to: CGPoint(x: x, y: 9), control: CGPoint(x: cx, y: cy))
        }
        return p
    }()

    static let line: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 9.5, y: 9))
        p.addLine(to: CGPoint(x: 16, y: 9))
        return p
    }()

    /// Strokes the mark into `rect` of a context whose y axis points down.
    static func draw(in context: CGContext, rect: CGRect, color: CGColor, waveAlpha: CGFloat = 1, lineWidth: CGFloat = 1.6) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / 18, y: rect.height / 18)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(color.copy(alpha: color.alpha * waveAlpha) ?? color)
        context.addPath(wave)
        context.strokePath()
        context.setStrokeColor(color)
        context.addPath(line)
        context.strokePath()
        context.restoreGState()
    }

    /// The menu-bar glyph, a template image. `waveAlpha` fades the rough stroke while a rewrite runs.
    static func menuBarImage(waveAlpha: CGFloat = 1) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: context, rect: rect, color: .black, waveAlpha: waveAlpha)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The app icon: the mark in white on a turquoise rounded square.
    static func appIcon(pixels: Int) -> CGImage? {
        let size = CGFloat(pixels)
        guard let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.translateBy(x: 0, y: size)
        context.scaleBy(x: 1, y: -1)  // y down, as in the mark's own coordinates

        let tile = CGRect(x: size * 100 / 1024, y: size * 100 / 1024, width: size * 824 / 1024, height: size * 824 / 1024)
        let shape = CGPath(roundedRect: tile, cornerWidth: tile.width * 0.2266, cornerHeight: tile.width * 0.2266, transform: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.03, color: CGColor(gray: 0, alpha: 0.3))
        context.addPath(shape)
        context.setFillColor(CGColor(srgbRed: 0.05, green: 0.58, blue: 0.64, alpha: 1))
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(shape)
        context.clip()
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a) }
        let body = CGGradient(colorsSpace: space, colors: [rgb(0x62, 0xD8, 0xDD), rgb(0x0E, 0x94, 0xA4), rgb(0x07, 0x5B, 0x6C)] as CFArray, locations: [0, 0.5, 1])!
        // A 160° CSS gradient: top-left-ish to bottom-right-ish.
        context.drawLinearGradient(
            body, start: CGPoint(x: tile.midX - tile.width * 0.17, y: tile.minY), end: CGPoint(x: tile.midX + tile.width * 0.17, y: tile.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        let shine = CGGradient(colorsSpace: space, colors: [rgb(255, 255, 255, 0.5), rgb(255, 255, 255, 0)] as CFArray, locations: [0, 0.6])!
        context.translateBy(x: tile.minX + tile.width * 0.3, y: tile.minY - tile.height * 0.1)
        context.scaleBy(x: 1.2, y: 0.7)
        context.drawRadialGradient(shine, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: tile.width, options: [])
        context.restoreGState()

        context.setShadow(offset: CGSize(width: 0, height: -size * 0.006), blur: size * 0.012, color: rgb(0, 40, 50, 0.3))
        context.beginTransparencyLayer(auxiliaryInfo: nil)  // one shadow for the whole mark
        draw(in: context, rect: tile.insetBy(dx: tile.width * 0.17, dy: tile.height * 0.17), color: CGColor(gray: 1, alpha: 1), lineWidth: 1.7)
        context.endTransparencyLayer()
        return context.makeImage()
    }

    /// Writes the PNGs of an `.iconset` folder, for `iconutil` (used by build.sh).
    static func writeIconset(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                guard let image = appIcon(pixels: points * scale),
                    let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { continue }
                try png.write(to: folder.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
            }
        }
    }
}

private nonisolated struct MarkPart: Shape {
    let path: Path
    func path(in rect: CGRect) -> Path {
        path.applying(CGAffineTransform(scaleX: rect.width / 18, y: rect.height / 18))
    }
}

/// The mark in the current foreground colour. While `busy`, the rough stroke pulses.
struct MarkView: View {
    var busy = false
    var size: CGFloat = 18
    var lineWidth: CGFloat = 1.6
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let style = StrokeStyle(lineWidth: lineWidth * size / 18, lineCap: .round, lineJoin: .round)
        ZStack {
            MarkPart(path: Path(Mark.wave)).stroke(style: style).opacity(busy && dim ? 0.35 : 1)
            MarkPart(path: Path(Mark.line)).stroke(style: style)
        }
        .frame(width: size, height: size)
        .onAppear {
            guard busy, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { dim = true }
        }
        .accessibilityHidden(true)
    }
}

/// The app icon as a view, for the first-run welcome page. `size` is the visible tile's width.
struct AppIconView: View {
    var size: CGFloat = 48
    var body: some View {
        let full = size * 1024 / 824  // the icon canvas has a margin around the tile
        if let image = Mark.appIcon(pixels: Int(full * 2)) {
            Image(decorative: image, scale: 2).frame(width: full, height: full).padding(-(full - size) / 2)
        }
    }
}
