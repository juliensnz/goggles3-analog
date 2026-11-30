import Foundation

/// Bilinear scaling of one 8-bit plane, split across cores by bands of rows. Softer than vImage's Lanczos, which analog
/// doesn't notice, and a fraction of its time: fixed-point weights, one vertical blend per output row into a small row
/// buffer, then one horizontal blend.
enum BilinearPlane {
    /// Scales `src` (`w`×`h`, stride `w`) into the `dw`×`dh` rectangle at `dst` (stride `dstStride`).
    static func scale(_ src: UnsafePointer<UInt8>, _ w: Int, _ h: Int,
                      into dst: UnsafeMutablePointer<UInt8>, dstStride: Int, _ dw: Int, _ dh: Int, bands: Int = 4) {
        // Horizontal taps, shared by every row: source index and the weight of the right-hand pixel (0…256).
        var xs = [Int32](repeating: 0, count: dw), xw = [UInt16](repeating: 0, count: dw)
        let sx = Double(w) / Double(dw)
        for x in 0..<dw {
            let f = max(0, (Double(x) + 0.5) * sx - 0.5)
            let i = min(Int(f), w - 1)
            xs[x] = Int32(min(i, w - 2))
            xw[x] = i >= w - 1 ? 256 : UInt16((f - Double(i)) * 256)
        }
        let sy = Double(h) / Double(dh)
        let srcAddr = Int(bitPattern: src), dstAddr = Int(bitPattern: dst)
        xs.withUnsafeBufferPointer { xsb in
            xw.withUnsafeBufferPointer { xwb in
                let xsA = Int(bitPattern: xsb.baseAddress), xwA = Int(bitPattern: xwb.baseAddress)
                DispatchQueue.concurrentPerform(iterations: bands) { band in
                    let s = UnsafePointer<UInt8>(bitPattern: srcAddr)!, d = UnsafeMutablePointer<UInt8>(bitPattern: dstAddr)!
                    let xsP = UnsafePointer<Int32>(bitPattern: xsA)!, xwP = UnsafePointer<UInt16>(bitPattern: xwA)!
                    let row = UnsafeMutablePointer<UInt16>.allocate(capacity: w)
                    defer { row.deallocate() }
                    let y0 = band * dh / bands, y1 = (band + 1) * dh / bands
                    for y in y0..<y1 {
                        let f = max(0, (Double(y) + 0.5) * sy - 0.5)
                        let r = min(Int(f), h - 1), r2 = min(r + 1, h - 1)
                        let wy = UInt16((f - Double(r)) * 256), iy = 256 - wy
                        let a = s + r * w, b = s + r2 * w
                        for x in 0..<w { row[x] = UInt16(a[x]) &* iy &+ UInt16(b[x]) &* wy }   // ×256
                        let out = d + y * dstStride
                        for x in 0..<dw {
                            let i = Int(xsP[x]), wx = UInt32(xwP[x])
                            let v = UInt32(row[i]) &* (256 - wx) &+ UInt32(row[i + 1]) &* wx       // ×65536
                            out[x] = UInt8(truncatingIfNeeded: (v &+ 32768) >> 16)
                        }
                    }
                }
            }
        }
    }
}
