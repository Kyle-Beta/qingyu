import CoreGraphics
import Foundation
import ImageIO

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let w = base * scale
    let c = CGContext(
      data: nil, width: w, height: w, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let unit = CGFloat(w) / 1024
    c.scaleBy(x: unit, y: unit)
    // Keep the mark's cutouts white on every desktop background.
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * unit), blur: 22 * unit,
                color: CGColor(gray: 0, alpha: 0.24))
    c.setFillColor(CGColor(gray: 1, alpha: 1))
    c.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                     cornerWidth: 144, cornerHeight: 144, transform: nil))
    c.fillPath()
    c.restoreGState()
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    IslandMark.draw(c, in: CGRect(x: 197, y: 344, width: 630, height: 336),
                    color: CGColor(srgbRed: 0.15, green: 0.15, blue: 0.15, alpha: 1), appIcon: true)
    c.endTransparencyLayer()
    let suffix = scale == 2 ? "@2x" : ""
    let url = directory.appendingPathComponent("icon_\(base)x\(base)\(suffix).png")
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, c.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest))
  }
}
