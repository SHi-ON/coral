import CoreGraphics
import Foundation
import ImageIO

/// The app's icon, drawn here so that building Coral needs no asset tool: a coral branch in a
/// shield on a light tile. This file is its source; edit the shapes and `coral install` draws them
/// into `Coral.icns`. Coordinates are in a 1024 point square with the origin at the top left.
public enum AppIcon {
    public static let fileName = "Coral.icns"

    /// The sizes of an icns file: points and pixels per point.
    static let sizes: [(points: Int, scale: Int)] = [16, 32, 128, 256, 512].flatMap {
        [($0, 1), ($0, 2)]
    }

    public static func write(to file: URL) throws {
        guard
            let destination = CGImageDestinationCreateWithURL(
                file as CFURL, "com.apple.icns" as CFString, sizes.count, nil)
        else { throw AppBundleError("the app icon could not be created") }
        for size in sizes {
            let dpi = 72 * size.scale
            CGImageDestinationAddImage(
                destination, try image(pixels: size.points * size.scale),
                [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw AppBundleError("the app icon could not be written")
        }
    }

    /// One square rendering. Up to 32 pixels the shield would blur into the branch, so the branch
    /// stands alone there, larger and heavier.
    static func image(pixels: Int) throws -> CGImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let gradient = CGGradient(
                colorsSpace: space,
                colors: [color(space, 0xFFA17D), color(space, 0xF34D50)] as CFArray, locations: nil)
        else { throw AppBundleError("the app icon could not be drawn") }
        context.scaleBy(x: CGFloat(pixels) / 1024, y: -CGFloat(pixels) / 1024)
        context.translateBy(x: 0, y: -1024)

        context.addPath(
            CGPath(
                roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                cornerWidth: 188, cornerHeight: 188, transform: nil))
        context.setFillColor(color(space, 0xFFF7ED))
        context.fillPath()

        let small = pixels <= 32
        for stroke in small ? smallMark() : mark() {
            context.addPath(
                stroke.path.copy(
                    strokingWithWidth: stroke.width, lineCap: .round, lineJoin: .round, miterLimit: 10))
        }
        context.clip()
        context.drawLinearGradient(
            gradient, start: CGPoint(x: 512, y: small ? 200 : 208),
            end: CGPoint(x: 512, y: small ? 824 : 816),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        guard let image = context.makeImage() else {
            throw AppBundleError("the app icon could not be drawn")
        }
        return image
    }

    private static func color(_ space: CGColorSpace, _ rgb: Int) -> CGColor {
        let parts = [rgb >> 16, rgb >> 8, rgb].map { CGFloat($0 & 0xFF) / 255 }
        return CGColor(colorSpace: space, components: parts + [1])!
    }

    private typealias Stroke = (path: CGPath, width: CGFloat)

    /// The shield and the branch, on a grid of 64 units placed in the middle of the tile.
    private static func mark() -> [Stroke] {
        var place = CGAffineTransform(a: 11.25, b: 0, c: 0, d: 11.25, tx: 152, ty: 152)
        func stroke(_ width: CGFloat, _ draw: (CGMutablePath) -> Void) -> Stroke {
            let path = CGMutablePath()
            draw(path)
            return (path.copy(using: &place) ?? path, width * 11.25)
        }
        return [
            stroke(4) { path in
                path.move(to: point(32, 5))
                path.addCurve(to: point(51, 13), control1: point(39, 10), control2: point(45, 12))
                path.addQuadCurve(to: point(54, 18), control: point(54, 14))
                path.addLine(to: point(54, 30))
                path.addQuadCurve(to: point(32, 59), control: point(54, 47))
                path.addQuadCurve(to: point(10, 30), control: point(10, 47))
                path.addLine(to: point(10, 18))
                path.addQuadCurve(to: point(13, 13), control: point(10, 14))
                path.addCurve(to: point(32, 5), control1: point(19, 12), control2: point(25, 10))
                path.closeSubpath()
            },
            stroke(4.4) { trunk($0) },
            stroke(3.6) { path in
                branches(path)
                path.move(to: point(35, 25))
                path.addQuadCurve(to: point(43, 18), control: point(41, 23))
            },
            stroke(2.8) { path in
                path.move(to: point(24, 34))
                path.addQuadCurve(to: point(21, 25), control: point(24, 29))
            },
        ]
    }

    private static func smallMark() -> [Stroke] {
        var place = CGAffineTransform(a: 19, b: 0, c: 0, d: 19, tx: -96, ty: -68)
        let trunkPath = CGMutablePath()
        trunk(trunkPath)
        let branchPath = CGMutablePath()
        branches(branchPath)
        return [
            (trunkPath.copy(using: &place) ?? trunkPath, 6.4 * 19),
            (branchPath.copy(using: &place) ?? branchPath, 5 * 19),
        ]
    }

    private static func trunk(_ path: CGMutablePath) {
        path.move(to: point(32, 46))
        path.addCurve(to: point(35, 24), control1: point(30, 38), control2: point(33, 30))
        path.addQuadCurve(to: point(35, 15), control: point(37, 19))
    }

    private static func branches(_ path: CGMutablePath) {
        path.move(to: point(32, 38))
        path.addQuadCurve(to: point(19, 29), control: point(22, 35))
        path.move(to: point(32, 30))
        path.addQuadCurve(to: point(25, 20), control: point(25, 26))
        path.move(to: point(33, 35))
        path.addQuadCurve(to: point(45, 25), control: point(42, 32))
    }

    private static func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
}
