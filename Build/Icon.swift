import CoreGraphics
import Foundation
import ImageIO

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let output = URL(fileURLWithPath: CommandLine.arguments[1])
let sizes = [16, 32, 128, 256, 512]
let icon: CGImageDestination?
if output.pathExtension == "icns" {
  icon = CGImageDestinationCreateWithURL(output as CFURL, "com.apple.icns" as CFString, sizes.count * 2, nil)!
} else {
  icon = nil
  try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
}
for base in sizes {
  for scale in [1, 2] {
    let w = base * scale
    let c = CGContext(
      data: nil, width: w, height: w, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let unit = CGFloat(w) / 1024
    c.scaleBy(x: unit, y: unit)
    // Concentric corners keep the white border equally wide along the curves.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let radius: CGFloat = 176
    let border: CGFloat = 52
    let inset = tile.insetBy(dx: border, dy: border)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * unit), blur: 22 * unit,
                color: CGColor(gray: 0, alpha: 0.24))
    c.setFillColor(CGColor(gray: 1, alpha: 1))
    c.addPath(CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil))
    c.fillPath()
    c.restoreGState()
    c.setFillColor(CGColor(srgbRed: 0.10, green: 0.10, blue: 0.11, alpha: 1))
    c.addPath(CGPath(roundedRect: inset, cornerWidth: radius - border,
                     cornerHeight: radius - border, transform: nil))
    c.fillPath()

    // The mountain carries more weight at the lower left. Shift the artwork
    // slightly up and right and scale both axes together to keep the sun round.
    let landscape = IslandMark.landscapeBounds
    let zoom = (inset.width * 13 / 18) / landscape.width
    c.translateBy(x: inset.midX + 18, y: inset.midY + 10)
    c.scaleBy(x: zoom, y: zoom)
    c.translateBy(x: -landscape.midX, y: -landscape.midY)
    c.setFillColor(CGColor(gray: 1, alpha: 1))
    IslandMark.drawLandscape(c)
    let image = c.makeImage()!
    if let icon {
      // Distinguish e.g. 16pt @2x from 32pt @1x in the same ICNS.
      let dpi = 72 * scale
      CGImageDestinationAddImage(icon, image,
        [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    } else {
      let suffix = scale == 2 ? "@2x" : ""
      let url = output.appendingPathComponent("icon_\(base)x\(base)\(suffix).png")
      let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
      CGImageDestinationAddImage(dest, image, nil)
      precondition(CGImageDestinationFinalize(dest))
    }
  }
}
if let icon { precondition(CGImageDestinationFinalize(icon)) }
