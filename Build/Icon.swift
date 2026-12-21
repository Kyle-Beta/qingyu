import CoreGraphics
import Foundation
import ImageIO

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ v: UInt32) -> CGColor {
  CGColor(
    red: CGFloat(v >> 16) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255,
    alpha: 1)
}
func block(_ tag: String, _ bytes: Data) -> Data {
  var data = Data(tag.utf8)
  withUnsafeBytes(of: UInt32(bytes.count + 8).bigEndian) { data.append(contentsOf: $0) }
  data.append(bytes)
  return data
}
var icons = Data()
let types = ["icp4", "ic11", "icp5", "ic12", "ic07", "ic13", "ic08", "ic14", "ic09", "ic10"]
for (i, base) in [16, 32, 128, 256, 512].enumerated() {
  for scale in [1, 2] {
    let w = base * scale
    let c = CGContext(
      data: nil, width: w, height: w, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: CGFloat(w) / 1024, y: CGFloat(w) / 1024)
    func tile(_ rect: CGRect, _ radius: CGFloat, _ a: UInt32, _ b: UInt32) {
      c.saveGState()
      let path = CGPath(
        roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
      c.setShadow(
        offset: CGSize(width: 0, height: -16), blur: 25, color: CGColor(gray: 0, alpha: 0.38))
      c.addPath(path)
      c.fillPath()
      c.addPath(path)
      c.clip()
      let grad = CGGradient(
        colorsSpace: space, colors: [rgb(a), rgb(b)] as CFArray, locations: nil)!
      c.drawLinearGradient(
        grad, start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.minY),
        options: [])
      c.restoreGState()
    }
    tile(CGRect(x: 100, y: 100, width: 824, height: 824), 185, 0x282828, 0x060606)
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    IslandMark.draw(c, in: CGRect(x: 217, y: 355, width: 590, height: 314),
                    color: CGColor(gray: 1, alpha: 1))
    c.endTransparencyLayer()
    let png = NSMutableData()
    let dest = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, c.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest))
    icons += block(types[2 * i + scale - 1], png as Data)
  }
}
try block("icns", icons).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
