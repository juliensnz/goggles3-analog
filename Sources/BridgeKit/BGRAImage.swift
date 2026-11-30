import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A BGRA8888 image with **straight** (not premultiplied) alpha, rows top to bottom, no padding.
/// It is the pixel layout of the goggles' GFX1 plane (ARGB8888 little-endian = B, G, R, A in memory).
public struct BGRAImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]? = nil) {
        self.width = width
        self.height = height
        self.pixels = pixels ?? [UInt8](repeating: 0, count: width * height * 4)
        precondition(self.pixels.count == width * height * 4)
    }

    public var bytesPerRow: Int { width * 4 }

    @inline(__always) public func offset(_ x: Int, _ y: Int) -> Int { (y * width + x) * 4 }

    public func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[offset(x, y) + 3] }

    /// Straight → premultiplied, for Core Graphics.
    public func premultiplied() -> [UInt8] {
        var out = pixels
        for i in stride(from: 0, to: out.count, by: 4) {
            let a = UInt16(out[i + 3])
            for c in 0..<3 { out[i + c] = UInt8((UInt16(out[i + c]) * a + 127) / 255) }
        }
        return out
    }

    /// Premultiplied BGRA (what a Core Graphics bitmap holds) → straight.
    public static func fromPremultiplied(width: Int, height: Int, _ bytes: [UInt8]) -> BGRAImage {
        var out = bytes
        for i in stride(from: 0, to: out.count, by: 4) {
            let a = UInt16(out[i + 3])
            guard a > 0, a < 255 else { continue }
            for c in 0..<3 { out[i + c] = UInt8(min(255, (UInt16(out[i + c]) * 255 + a / 2) / a)) }
        }
        return BGRAImage(width: width, height: height, pixels: out)
    }

    public func cgImage() -> CGImage? {
        let data = Data(premultiplied()) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: BGRAImage.bitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    public static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                                | CGBitmapInfo.byteOrder32Little.rawValue)

    /// Draws `cg` into a fresh image of the given size (scaled to fill).
    public static func from(_ cg: CGImage, width: Int, height: Int) -> BGRAImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: bitmapInfo.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return fromPremultiplied(width: width, height: height, bytes)
    }

    public static func load(_ url: URL, width: Int, height: Int) -> BGRAImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return from(cg, width: width, height: height)
    }

    public func writePNG(to url: URL) throws {
        guard let cg = cgImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Source-over of `top` at (x, y) onto an opaque copy of self: what the goggles' plane blend does.
    public func compositing(_ top: BGRAImage, x: Int, y: Int) -> BGRAImage {
        var out = self
        for ty in 0..<top.height where y + ty < height {
            for tx in 0..<top.width where x + tx < width {
                let s = top.offset(tx, ty), d = out.offset(x + tx, y + ty)
                let a = Int(top.pixels[s + 3])
                for c in 0..<3 {
                    out.pixels[d + c] = UInt8((Int(top.pixels[s + c]) * a + Int(out.pixels[d + c]) * (255 - a) + 127) / 255)
                }
                out.pixels[d + 3] = 255
            }
        }
        return out
    }

    /// A grey checkerboard, to see transparency in previews.
    public static func checkerboard(width: Int, height: Int, cell: Int = 16) -> BGRAImage {
        var img = BGRAImage(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                let v: UInt8 = (x / cell + y / cell) % 2 == 0 ? 90 : 140
                let o = img.offset(x, y)
                img.pixels[o] = v; img.pixels[o + 1] = v; img.pixels[o + 2] = v; img.pixels[o + 3] = 255
            }
        }
        return img
    }
}
