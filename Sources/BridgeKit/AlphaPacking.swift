import Foundation

/// The bridge's packed-alpha pane format (`PANE_BGRA`, format 1): one opaque frame twice the pane width, colour on
/// the left, straight alpha as grey on the right. The encoder turns grey `a` into BT.709 limited-range luma
/// 16 + 219·a/255, which is exactly the bridge's "16 transparent, 235 opaque".
public enum AlphaPacking {
    /// Colour of fully transparent pixels. The card is dark, so dark bleed (4:2:0 chroma, deblocking) is invisible.
    static let clear: (b: UInt8, g: UInt8, r: UInt8) = (12, 10, 8)

    public static func pack(_ pane: BGRAImage) -> BGRAImage {
        let w = pane.width
        var out = BGRAImage(width: w * 2, height: pane.height)
        for y in 0..<pane.height {
            for x in 0..<w {
                let s = pane.offset(x, y)
                let a = pane.pixels[s + 3]
                let c = out.offset(x, y), m = out.offset(x + w, y)
                if a == 0 {
                    out.pixels[c] = clear.b; out.pixels[c + 1] = clear.g; out.pixels[c + 2] = clear.r
                } else {
                    out.pixels[c] = pane.pixels[s]; out.pixels[c + 1] = pane.pixels[s + 1]; out.pixels[c + 2] = pane.pixels[s + 2]
                }
                out.pixels[c + 3] = 255
                out.pixels[m] = a; out.pixels[m + 1] = a; out.pixels[m + 2] = a; out.pixels[m + 3] = 255
            }
        }
        return out
    }

    /// What the bridge reconstructs from a decoded packed frame (full-range RGB out of the decoder): colour from
    /// the left half, alpha from the right half's green (closest to luma).
    public static func unpack(_ packed: BGRAImage) -> BGRAImage {
        precondition(packed.width % 2 == 0)
        let w = packed.width / 2
        var out = BGRAImage(width: w, height: packed.height)
        for y in 0..<packed.height {
            for x in 0..<w {
                let c = packed.offset(x, y), m = packed.offset(x + w, y), d = out.offset(x, y)
                out.pixels[d] = packed.pixels[c]; out.pixels[d + 1] = packed.pixels[c + 1]; out.pixels[d + 2] = packed.pixels[c + 2]
                out.pixels[d + 3] = packed.pixels[m + 1]
            }
        }
        return out
    }
}
