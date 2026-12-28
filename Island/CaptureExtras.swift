import AppKit
import NaturalLanguage
import ScreenCaptureKit

// Browsers may expose a frame with unpainted tiles during fast scrolling.
// Sample again before committing motion, with a deadline for continuous scrolling.
struct ScrollFrameGate {
  private var previous = [UInt8]()
  private var pendingSince: TimeInterval?

  mutating func ready(_ image: CGImage, at now: TimeInterval) -> Bool {
    let n = 64
    var sample = [UInt8](repeating: 0, count: n * n)
    let ok = sample.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(
        data: buffer.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
      else { return false }
      context.interpolationQuality = .low
      context.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
      return true
    }
    defer { previous = sample }
    if ok, !previous.isEmpty {
      var changes = 0
      for i in sample.indices where abs(Int(sample[i]) - Int(previous[i])) > 5 {
        changes += 1
        if changes >= 32 {
          if pendingSince == nil { pendingSince = now }
          if let start = pendingSince, now - start < 0.3 { return false }
          break
        }
      }
    }
    pendingSince = nil
    return true
  }
}

// Detect a scrollbar only when a narrow, otherwise uniform edge contains a
// coherent thumb moving opposite the document. Keep the original strips so
// later edge content can veto trimming rather than losing real pixels.
struct ScrollGutter {
  private struct Thumb {
    let width: Int
    let center: Double
    let length: Int
    let documentOffset: Int
    let polarity: Int
  }
  private var safeWidth = Int.max
  private var candidate: Thumb?
  private var confirmedWidth = 0
  var trim: Int { confirmedWidth <= safeWidth ? confirmedWidth : 0 }

  mutating func observe(_ frame: CGImage, offset: Int, upward: Bool) {
    let h = frame.height
    let band = min(48, frame.width / 12)
    guard band >= 4, h >= 100,
          let edge = frame.cropping(to: CGRect(x: frame.width - band, y: 0, width: band, height: h)),
          let gray = CGContext(data: nil, width: band, height: h, bitsPerComponent: 8,
            bytesPerRow: band, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
    else { safeWidth = 0; return }
    gray.interpolationQuality = .none
    gray.draw(edge, in: CGRect(x: 0, y: 0, width: band, height: h))
    guard let bytes = gray.data?.assumingMemoryBound(to: UInt8.self) else { safeWidth = 0; return }
    // A single filled run with a flat track on either side. A document column
    // with text, multiple shapes or variable background is not a safe gutter.
    func classify(_ x: Int) -> (flat: Bool, run: Range<Int>?, sign: Int) {
      var hist = [Int](repeating: 0, count: 256)
      for y in 0..<h { hist[Int(bytes[y * band + x])] += 1 }
      let bg = hist.indices.max { hist[$0] < hist[$1] }!
      var start: Int?, end = 0, count = 0, sign = 0, irregular = false
      for y in 0..<h {
        let delta = Int(bytes[y * band + x]) - bg
        if abs(delta) <= 8 { continue }
        if abs(delta) < 12 { continue }
        if start != nil {
          if y - end > 3 || (delta > 0 ? 1 : -1) != sign { irregular = true }
        } else { start = y; sign = delta > 0 ? 1 : -1 }
        end = y + 1
        count += 1
      }
      guard let start else { return (true, nil, 0) }
      let length = end - start
      guard !irregular, length >= max(12, band / 2), length <= h * 2 / 3,
            count >= length * 9 / 10 else { return (false, nil, 0) }
      return (false, start..<end, sign)
    }
    var safe = 0, thumbColumns = 0, thumbWidth = 0
    var ref: Range<Int>?, polarity = 0
    for x in stride(from: band - 1, through: 0, by: -1) {
      let c = classify(x)
      if c.flat {
        safe += 1
        // Do not bridge flat space between unrelated columns.
        if ref != nil { break }
        continue
      }
      guard let run = c.run else { break }
      if let ref {
        let tolerance = max(4, ref.count / 8)
        guard c.sign == polarity, abs(run.lowerBound - ref.lowerBound) <= tolerance,
              abs(run.upperBound - ref.upperBound) <= tolerance else { break }
      } else {
        // A thumb must touch the edge or lie within a small blank margin.
        guard safe <= min(16, band / 2) else { break }
        ref = run
        polarity = c.sign
      }
      safe += 1
      thumbColumns += 1
      thumbWidth = safe
    }
    safeWidth = min(safeWidth, safe)
    guard thumbColumns >= 2, let ref, ref.count >= thumbColumns * 3 else { return }
    let next = Thumb(width: thumbWidth, center: Double(ref.lowerBound + ref.upperBound) / 2,
                     length: ref.count, documentOffset: offset, polarity: polarity)
    if let prev = candidate, offset > prev.documentOffset {
      // Bitmap rows start at the top. Downward scrolling moves
      // document pixels up but the thumb down (and vice versa).
      let delta = next.center - prev.center
      let comparable = next.polarity == prev.polarity
        && abs(next.width - prev.width) <= 4
        && abs(next.length - prev.length) <= max(4, prev.length / 8)
      // Very long pages may move the thumb less than two pixels per step.
      // Compare against the last meaningful position, not each individual frame.
      if comparable, abs(delta) < 2 { return }
      let moved = upward ? delta <= -2 : delta >= 2
      if comparable, moved, abs(delta) < Double(offset - prev.documentOffset) {
        confirmedWidth = max(confirmedWidth, next.width, prev.width)
      }
    }
    candidate = next
  }
}

// Compare full-height grayscale strips. Reject ambiguous matches rather than adding duplicate rows.
struct ScrollMosaic {
  private(set) var upward = false
  mutating func setDirection(up: Bool) {
    guard !extended else { return }
    upward = up
  }
  var refineEdges = false
  private(set) var crop: CGRect?
  private var strips: [CGImage] = []
  // Keep the last viewport intact. Cut only inside the moving overlap on the next match.
  private var viewport: CGImage?
  private var cut = 0
  private var gutter = ScrollGutter()
  private var sourceWidth: Int { viewport?.width ?? 0 }
  var width: Int { max(0, sourceWidth - gutter.trim) }
  private var last = [UInt8]()
  private(set) var height = 0
  private(set) var segmentCount = 0
  var viewportHeight: Int { viewport?.height ?? 0 }
  private let columns = 96
  // Infer fixed page chrome from the first moving pair. Accept a tighter frame only
  // after the normal overlap matcher finds an unambiguous vertical translation.
  mutating func append(_ raw: CGImage) -> String {
    if let crop {
      guard let part = raw.cropping(to: crop) else { return "画面尺寸已改变" }
      return stitch(part)
    }
    if refineEdges, !extended, let previous = viewport, previous.width == raw.width,
      previous.height == raw.height,
      let rect = Self.movingRect(previous, raw), let a = previous.cropping(to: rect),
      let b = raw.cropping(to: rect)
    {
      var trial = ScrollMosaic()
      trial.setDirection(up: upward)
      _ = trial.stitch(a)
      _ = trial.stitch(b)
      if trial.extended {
        trial.crop = rect
        self = trial
        return status
      }
    }
    return stitch(raw)
  }

  private static func movingRect(_ a: CGImage, _ b: CGImage) -> CGRect? {
    let w = a.width
    let h = a.height
    guard w >= 64, h >= 100, w * h <= 24_000_000 else { return nil }
    func raster(_ image: CGImage) -> CGContext? {
      guard
        let buffer = CGContext(
          data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
      else { return nil }
      buffer.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return buffer
    }
    guard let old = raster(a), let new = raster(b),
      let p = old.data?.assumingMemoryBound(to: UInt8.self),
      let q = new.data?.assumingMemoryBound(to: UInt8.self)
    else { return nil }
    defer { withExtendedLifetime((old, new)) {} }
    var xs = [Int](repeating: 0, count: w)
    var ys = [Int](repeating: 0, count: h)
    var total = 0
    for y in 0..<h {
      for x in 0..<w {
        let i = y * w + x
        if abs(Int(p[i]) - Int(q[i])) >= 5 {
          xs[x] += 1
          total += 1
        }
      }
    }
    guard total > w * h / 300 else { return nil }
    // Ignore isolated changes from hover indicators, carets and overlay scrollbars.
    func band(_ counts: [Int], _ cross: Int, runLimit: Int, minSpan: Int) -> Range<Int>? {
      let threshold = max(2, cross / 300)
      let n = counts.count
      var lo = n
      var hi = 0
      var run = 0
      for i in 0..<n {
        run = counts[i] >= threshold ? run + 1 : 0
        if run >= min(runLimit, max(4, n / 30)) {
          lo = min(lo, i - run + 1)
          hi = i + 1
        }
      }
      guard hi - lo >= min(n / 5, minSpan) else { return nil }
      return lo..<hi
    }
    // Text can occupy only a small fraction of a wide document.
    guard let x = band(xs, h, runLimit: 12, minSpan: 48) else { return nil }
    // A changing scrollbar track can span the entire height, including both fixed bars.
    // Measure row motion inside the document, ignoring thin controls at its edges.
    let inset = min(32, x.count / 12)
    let interior = (x.lowerBound + inset)..<(x.upperBound - inset)
    func movingRows(_ range: Range<Int>) -> Range<Int>? {
      for row in 0..<h {
        var changes = 0
        for col in range {
          let i = row * w + col
          if abs(Int(p[i]) - Int(q[i])) >= 5 { changes += 1 }
        }
        ys[row] = changes
      }
      return band(ys, range.count, runLimit: 3, minSpan: 80)
    }
    guard let y = movingRows(interior) else { return nil }
    // A stationary divider is better evidence of a pane boundary than the
    // first moving glyph. Search from each edge, keeping the document side
    // of a thin line. A small amount of motion outside can be a hover repaint.
    func divider(_ counts: [Int], across: Range<Int>, rows: Bool, reversed: Bool) -> Int? {
      let extent = counts.count
      let limit = counts.reduce(0, +) / (rows ? 30 : 5)
      let step = rows ? w : 1
      let samples = Array(stride(from: across.lowerBound, to: across.upperBound,
                                 by: max(1, across.count / 96)))
      var outside = 0
      var result: Int?
      for distance in 1..<extent {
        let boundary = reversed ? extent - distance : distance
        let outer = reversed ? boundary : boundary - 1
        let inner = reversed ? boundary - 1 : boundary
        outside += counts[outer]
        if outside > limit { break }
        guard distance >= 8, counts[outer] < across.count / 10 else { continue }
        // Do not replace an established boundary with the first moving
        // column of the document. Even a 1–4 px strip may be page padding.
        // With no padding even a sparse line may touch a fixed sidebar.
        // The active-row check below rules out a scrolling line-number gutter.
        let movingEdge = !rows && result == nil && counts[inner] >= across.count / 10
        let thinLine = result.map { distance - $0 <= 4 } ?? false
        guard movingEdge || (rows && thinLine) || counts[inner] < across.count / 10 else { continue }
        var stable = 0
        for j in samples {
          let i = rows ? boundary * w + j : j * w + boundary
          let oldDelta = Int(p[i]) - Int(p[i - step])
          let newDelta = Int(q[i]) - Int(q[i - step])
          if abs(oldDelta) >= 6 && abs(newDelta) >= 6
            && (movingEdge || thinLine || oldDelta * newDelta > 0) {
            stable += 1
          }
        }
        guard stable * 5 >= samples.count * 4 else { continue }
        // A narrow column of line numbers can account for little of the total
        // change but moves along the entire page. Keep it on the document side.
        if !rows, outside > 0 {
          let columns = (reversed ? boundary..<w : 0..<boundary).clamped(to: x)
          var active = 0
          for row in samples {
            if columns.contains(where: { col in
              let i = row * w + col
              return abs(Int(p[i]) - Int(q[i])) >= 5
            }) { active += 1 }
          }
          if active * 3 > samples.count { break }
        }
        result = distance
      }
      return result
    }
    // Do not mistake a document's plain margins for sidebars or trim future lines.
    // Estimate the paper color across the viewport instead of using a single glyph.
    var colors = [Int]()
    for row in stride(from: y.lowerBound, to: y.upperBound, by: max(1, y.count / 20)) {
      for col in stride(from: x.lowerBound, to: x.upperBound, by: max(1, x.count / 20)) {
        colors.append(Int(p[row * w + col]))
      }
    }
    let sorted = colors.sorted()
    var reference = sorted[sorted.count / 2]
    // Dense text may account for more than half of the sampled pixels.
    // A consistent background is stronger evidence of the paper color.
    var run = 0
    for (index, value) in sorted.enumerated() {
      run = index > 0 && sorted[index - 1] == value ? run + 1 : 1
      if run * 4 >= sorted.count {
        reference = value
        break
      }
    }
    func edge(_ counts: [Int], motion: Range<Int>, across: Range<Int>, rows: Bool, reversed: Bool) -> Int {
      let extent = counts.count
      let length = reversed ? extent - motion.upperBound : motion.lowerBound
      let line = divider(counts, across: across, rows: rows, reversed: reversed)
      let start = line ?? 0
      if !rows, start > 0, start < length {
        // A contrasting, stationary region between a fixed sidebar and
        // moving content is document padding. Ignore lines drawn *within*
        // the sidebar if both sides still share its background.
        let outer = reversed ? w - 6 : 5
        let inner = reversed ? w - 1 - start : start
        var contrast = 0
        for row in across {
          if abs(Int(p[row * w + inner]) - Int(p[row * w + outer])) >= 6 { contrast += 1 }
        }
        if contrast * 5 >= across.count * 4 { return start }
      }
      guard length - start >= 4, length >= 8 else { return start }
      var ink = 0
      for i in stride(from: start + 1, to: length - 1, by: 2) {
        let offset = reversed ? extent - i - 1 : i
        for j in stride(from: across.lowerBound, to: across.upperBound, by: 3) {
          let value = Int(p[rows ? offset * w + j : j * w + offset])
          if abs(reference - value) > 30 { ink += 1 }
        }
      }
      return ink > (length - start) * across.count / 100 ? length : start
    }
    let left = edge(xs, motion: x, across: y, rows: false, reversed: false)
    var right = edge(xs, motion: x, across: y, rows: false, reversed: true)
    // Re-measure row motion after removing sidebars. Changes to their highlight
    // or scrollbar must not extend the document through a fixed header or footer.
    let start = max(left, interior.lowerBound)
    let end = min(w - right, interior.upperBound)
    guard end > start else { return nil }
    let columns = start..<end
    guard let body = columns == interior ? y : movingRows(columns) else { return nil }
    let top = edge(ys, motion: body, across: columns, rows: true, reversed: false)
    let bottom = edge(ys, motion: body, across: columns, rows: true, reversed: true)
    // A native scroll track may be blank in screenshots. Only remove a narrow
    // gutter when both horizontal separators end at exactly the same column.
    if right == 0, top > 0, bottom > 0 {
      func gutter(at row: Int) -> Int? {
        for distance in 0...min(52, w / 8) {
          let i = row * w + (w - 1 - distance)
          if abs(Int(p[i]) - Int(p[i - w])) >= 6 && abs(Int(q[i]) - Int(q[i - w])) >= 6 {
            return distance
          }
        }
        return nil
      }
      if let width = gutter(at: top), width >= 8, gutter(at: h - bottom) == width,
        x.upperBound <= w - width
      {
        right = width
      }
    }
    guard left + right + top + bottom > 0, w - left - right >= 48, h - top - bottom >= 80 else {
      return nil
    }
    return CGRect(x: left, y: top, width: w - left - right, height: h - top - bottom)
  }

  private mutating func stitch(_ frame: CGImage) -> String {
    let h = frame.height
    let w = frame.width
    let n = columns
    guard h >= 80, w >= 48 else { return "请扩大选区" }
    var bytes = [UInt8](repeating: 0, count: n * h)
    let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let c = CGContext(
          data: buffer.baseAddress, width: n, height: h, bitsPerComponent: 8, bytesPerRow: n,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
      else { return false }
      c.interpolationQuality = .high
      c.draw(frame, in: CGRect(x: 0, y: 0, width: n, height: h))
      return true
    }
    guard ok else { return "画面读取失败" }
    var shift = h
    var seam = 0
    if let viewport {
      guard last.count == bytes.count, viewport.width == w else { return "画面尺寸已改变" }
      func changed(_ y: Int) -> Bool {
        let base = y * n
        var delta = 0
        for x in 3..<(n - 3) {
          delta += abs(Int(last[base + x]) - Int(bytes[base + x]))
          if delta > 32 { return true }
        }
        return false
      }
      guard let top = (0..<h).first(where: changed),
        let bottom = (0..<h).last(where: changed), bottom - top >= 12
      else { return status }
      // Discard identical rows at both edges when scoring sticky navigation bars.
      let end = bottom + 1
      let span = end - top
      let minOverlap = max(24, min(128, span / 6))
      guard span > minOverlap else { return status }
      func score(_ delta: Int, _ rows: Int, _ step: Int) -> Double {
        var sum = 0
        var count = 0
        for i in 0..<rows {
          let y = top + (2 * i + 1) * (span - delta) / (2 * rows)
          let previous = (upward ? y : y + delta) * n
          let current = (upward ? y + delta : y) * n
          for x in stride(from: 3, to: n - 3, by: step) {
            sum += abs(Int(last[previous + x]) - Int(bytes[current + x]))
            count += 1
          }
        }
        return Double(sum) / Double(count)
      }
      let stationary = score(0, 96, 2)
      guard stationary > 0.18 else { return status }
      // Ignore localized hover and scroller changes without treating them as lost overlap.
      if span < h / 5 && score(0, 96, 1) < 6 { return status }
      let matches = (1...(span - minOverlap)).map { ($0, score($0, 48, 5)) }.sorted { $0.1 < $1.1 }
      let best = matches.prefix(16).map { ($0.0, score($0.0, 160, 1)) }.sorted { $0.1 < $1.1 }
      guard let first = best.first, first.1 < 3, first.1 < stationary * 0.45,
        !best.contains(where: { abs($0.0 - first.0) > 2 && $0.1 < first.1 + 0.15 })
      else { return "未拼接，请往回滚动一点" }
      shift = first.0
      // cut and seam are measured from the trailing edge of the viewport.
      seam = max(cut, (upward ? h - end : top) + shift + (span - shift) / 2)
      guard seam <= (upward ? h - top : end) else { return "请回滚到预览末尾" }
    }
    guard height + shift <= 32000, (height + shift) * w <= 50_000_000 else { return "已达上限，请完成" }
    if let viewport {
      if seam > cut {
        let size = seam - cut
        guard
          let part = viewport.cropping(
            to: CGRect(x: 0, y: upward ? h - seam : cut, width: w, height: size)),
          let copy = Self.context(w, size)
        else { return "内存不足" }
        copy.draw(part, in: CGRect(x: 0, y: 0, width: w, height: size))
        guard let piece = copy.makeImage() else { return "内存不足" }
        strips.append(piece)
      }
      cut = seam - shift
    }
    gutter.observe(frame, offset: height + shift, upward: upward)
    viewport = frame
    last = bytes
    height += shift
    segmentCount += 1
    return status
  }
  var status: String { "已截取 \(height) px · 请向\(upward ? "上":"下")滚动" }
  var extended: Bool { height > (viewport?.height ?? 0) }
  private static func context(_ w: Int, _ h: Int) -> CGContext? {
    CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  }
  @discardableResult
  func draw(in c: CGContext, cancelled: () -> Bool = { false }) -> Bool {
    guard let viewport else { return false }
    // Disable edge antialiasing at adjoining strip boundaries, retaining image interpolation.
    c.saveGState()
    defer { c.restoreGState() }
    c.setShouldAntialias(false)
    c.clip(to: CGRect(x: 0, y: 0, width: width, height: height))
    let clip = c.boundingBoxOfClipPath
    var y = height
    for part in strips {
      guard !cancelled() else { return false }
      y -= part.height
      let r = CGRect(
        x: 0, y: upward ? height - y - part.height : y, width: sourceWidth, height: part.height)
      if clip.intersects(r) { c.draw(part, in: r) }
    }
    guard !cancelled() else { return false }
    c.saveGState()
    c.clip(to: CGRect(x: 0, y: upward ? height - y : 0, width: width, height: y))
    c.draw(
      viewport,
      in: CGRect(
        x: 0, y: upward ? height - viewport.height : 0, width: sourceWidth, height: viewport.height))
    c.restoreGState()
    return !cancelled()
  }
  func render(cancelled: () -> Bool = { false }) -> CGImage? {
    guard extended, !cancelled(), let c = Self.context(width, height),
      draw(in: c, cancelled: cancelled) else { return nil }
    return c.makeImage()
  }

  // The snapshot owns immutable CGImages. No AppKit views cross executors.
  func compose() async -> CGImage? {
    render { Task.isCancelled }
  }
}

private final class ScrollMask: NSView {
  var selection = CGRect.zero
  override func draw(_ dirtyRect: NSRect) {
    NSColor.black.withAlphaComponent(0.42).setFill()
    bounds.fill()
    let line = NSBezierPath(rect: selection.insetBy(dx: -1.5, dy: -1.5))
    line.lineWidth = 3
    ButtonTheme.current.nsColor.setStroke()
    line.stroke()
    NSColor.white.setStroke()
    NSBezierPath(rect: selection.insetBy(dx: -3.5, dy: -3.5)).stroke()
  }
}
private final class ScrollThumbnail: NSView {
  var mosaic = ScrollMosaic()
  var overview = false
  var showViewport = true
  var nativeScale: CGFloat?
  override func draw(_ dirtyRect: NSRect) {
    guard mosaic.width > 0, mosaic.height > 0, let c = NSGraphicsContext.current?.cgContext else { return }
    let width = CGFloat(mosaic.width)
    let height = CGFloat(mosaic.height)
    let ratio = nativeScale ?? (overview ? min(bounds.width / width, bounds.height / height) : bounds.width / width)
    let origin = CGPoint(x: (bounds.width - width * ratio) / 2, y: (bounds.height - height * ratio) / 2)
    c.saveGState()
    c.interpolationQuality = .high
    c.translateBy(x: origin.x, y: origin.y)
    c.scaleBy(x: ratio, y: ratio)
    mosaic.draw(in: c)
    c.restoreGState()
    // Show just the live viewport in the preview. This outline never reaches the export.
    if showViewport && mosaic.extended {
      let visibleHeight = CGFloat(mosaic.viewportHeight) * ratio
      let y = origin.y + (mosaic.upward ? height * ratio - visibleHeight : 0)
      let rect = CGRect(x: origin.x, y: y, width: width * ratio, height: visibleHeight)
      ButtonTheme.current.nsColor.setStroke()
      let outline = NSBezierPath(rect: rect.insetBy(dx: 0.8, dy: 0.8))
      outline.lineWidth = 1.6
      outline.stroke()
    }
  }
}

enum ScrollCaptureError: Error { case unavailable, changed }

// A filter survives across many samples. A window may disappear, move or stop
// sharing in the meantime. Never add the exposed background to the mosaic.
struct ScrollSource: Sendable {
  let id: CGWindowID
  let owner: pid_t?
  let frame: CGRect

  // Only a display composite can contain other windows. A window-only sample
  // needs just its own record, even if another window is covering it.
  static func validate(_ source: Self?, composite: CGRect?, windows: [[String: Any]]?) throws {
    guard let windows else { throw ScrollCaptureError.unavailable }
    if let source {
      guard let current = windows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == source.id }),
        current[kCGWindowIsOnscreen as String] as? Bool == true,
        source.owner == nil || current[kCGWindowOwnerPID as String] as? pid_t == source.owner,
        let info = current[kCGWindowBounds as String] as? [String: Any],
        CGRect(dictionaryRepresentation: info as CFDictionary) == source.frame
      else { throw ScrollCaptureError.changed }
      guard let sharing = current[kCGWindowSharingState as String] as? Int, sharing > 0
      else { throw ScrollCaptureError.unavailable }
    } else if composite == nil {
      throw ScrollCaptureError.changed
    }
    if let composite, !CapturePrivacy.visibleBlocks(windows, display: composite).isEmpty {
      throw ScrollCaptureError.unavailable
    }
  }

  static func check(_ source: Self?, composite: CGRect?) async throws {
    try Task.checkCancellation()
    let list: CFArray?
    if let source, composite == nil {
      list = CGWindowListCopyWindowInfo(.optionIncludingWindow, source.id)
    } else {
      list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
    }
    try validate(source, composite: composite, windows: list as? [[String: Any]])
  }
}

@MainActor final class ScrollSession: NSObject {
  let panel = EditorPanel(
    contentRect: CGRect(x: 0, y: 0, width: 400, height: 44),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
  let label = NSTextField(labelWithString: "正在准备滚动截图…")
  var done: ((NSImage?) -> Void)?
  private var task: Task<Void, Never>?
  private var shades: [NSPanel] = []
  private let thumbnail = ScrollThumbnail()
  private let preview = NSScrollView()
  private let titleLabel = NSTextField(labelWithString: "长截图")
  private let sizeLabel = NSTextField(labelWithString: "")
  private let statusIcon = NSImageView()
  var readPosition: (@Sendable (CGPoint) -> Double?)?
  var validateTarget: (@Sendable (CGPoint) -> Bool)?
  private var reachedEdge = false
  private let zoomButton = NSButton()
  private let finishButton = NSButton()
  private let cancelButton = NSButton()
  private let autoUp = NSButton()
  private let autoDown = NSButton()
  var onEscape: (() -> Void)?
  var refineEdges = false
  var detected = false
  var lockOuterViewport = false
  var autoTargetAvailable = true
  private var autoRunning = false
  private var autoNotice: String?
  private var target = CGPoint.zero
  var scrollPoint: CGPoint?
  var sourceWindow: ScrollSource?
  private var sourceFailure: String?
  private var targetWindow = 0
  private var manuallyPaused = false
  private var distance: Int32 = 0
  private var lastStep: TimeInterval?
  private var nextStep: TimeInterval = 0
  private var direction: String { mosaic.upward ? "上" : "下" }
  private func updateButtons() {
    zoomButton.isEnabled = !finishing && mosaic.width > 0
    for b in [autoUp, autoDown] {
      let up = b === autoUp
      let selected = up == mosaic.upward
      b.isEnabled = autoTargetAvailable && !finishing && sourceFailure == nil && mosaic.width > 0 && (selected || !mosaic.extended)
      if selected && autoRunning {
        b.title = "暂停"
      } else if selected && manuallyPaused {
        b.title = up ? "继续向上" : "继续向下"
      } else {
        b.title = up ? "自动向上" : "自动向下"
      }
      let symbol = autoRunning && selected ? "pause.fill" : (up ? "arrow.up" : "arrow.down")
      b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      b.setAccessibilityLabel(b.title)
      b.imagePosition = .imageLeading
      b.bezelColor = autoRunning && selected ? ButtonTheme.current.nsColor : nil
      if !autoTargetAvailable {
        b.toolTip = "未找到外层独立滚动位置，请手动拖动最外层滚动条"
      } else if let sourceFailure {
        b.toolTip = sourceFailure
      } else if mosaic.extended && !selected {
        b.toolTip = "已开始拼接，切换方向请取消后重新开始"
      } else if selected && autoRunning {
        b.toolTip = "暂停自动滚动，保留当前长图"
      } else if selected && manuallyPaused {
        b.toolTip = "从当前选区继续滚动"
      } else {
        b.toolTip = "自动滚动选中区域，再次点击暂停"
      }
    }
  }
  private func pause(_ reason: String? = nil) {
    autoRunning = false
    lastStep = nil
    autoNotice = reason
    updateButtons()
  }
  @objc private func toggleAuto(_ sender: NSButton) {
    guard autoTargetAvailable, !expanded, !finishing, sourceFailure == nil, mosaic.width > 0 else { return }
    let up = sender === autoUp
    guard !mosaic.extended || up == mosaic.upward else { return }
    if autoRunning && up == mosaic.upward {
      manuallyPaused = true
      pause("已暂停，可继续向" + direction + "滚动")
      label.stringValue = autoNotice ?? "已暂停"
      return
    }
    manuallyPaused = false
    reachedEdge = false
    thumbnail.mosaic.setDirection(up: up)
    guard CGPreflightPostEventAccess() else {
      pause("自动滚动需要开启辅助功能权限")
      return
    }
    guard targetWindow > 0,
      NSWindow.windowNumber(at: target, belowWindowWithWindowNumber: 0) == targetWindow
    else {
      pause("选区窗口已改变，请重新框选")
      return
    }
    autoRunning = true
    lastStep = nil
    autoNotice = nil
    nextStep = ProcessInfo.processInfo.systemUptime + 0.55
    updateButtons()
  }
  // Issue only one scroll at a time. Require an accepted overlap before advancing again.
  private func advance(updated: Bool, warning: Bool) async {
    guard autoRunning, !expanded, !finishing else { return }
    let now = ProcessInfo.processInfo.systemUptime
    if warning {
      pause("拼接暂停，请回滚至预览位置")
      return
    }
    if updated {
      lastStep = nil
      nextStep = now + 0.35
    }
    if let lastStep {
      if now - lastStep > 1.25 {
        // No movement can also mean lost focus. Confirm the endpoint with the
        // target's own scrollbar before describing a successful end of page.
        let position: Double?
        if let readPosition {
          let point = target
          position = await Task.detached(priority: .utility) { readPosition(point) }.value
        } else {
          position = nil
        }
        guard !Task.isCancelled, autoRunning, self.lastStep == lastStep else { return }
        reachedEdge = Self.atEdge(position, upward: mosaic.upward)
        let edge = mosaic.upward ? "顶部" : "底部"
        if reachedEdge {
          pause("已到" + edge + (mosaic.extended ? "，可完成截图" : "，请反向滚动"))
        } else {
          pause(mosaic.extended ? "页面未移动，可完成或继续" : "页面未移动，请检查选区")
        }
      }
      return
    }
    guard now >= nextStep, missedFrames == 0 else { return }
    guard NSWindow.windowNumber(at: target, belowWindowWithWindowNumber: 0) == targetWindow else {
      pause("窗口变化，自动滚动已暂停")
      return
    }
    // A moving page can expose a new inner list at the original wheel
    // point. Re-check the nearest scroller before sending another event.
    if let validateTarget {
      let point = target
      let valid = await Task.detached(priority: .utility) { validateTarget(point) }.value
      guard !Task.isCancelled, autoRunning, !expanded, !finishing, target == point else { return }
      guard valid, NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == targetWindow else {
        pause("外层滚动位置已变化，请手动拖动最外层滚动条")
        return
      }
    }
    // The provisional window can be much taller than the scrollable pane.
    // Keep enough overlap to measure its actual edges on the first step.
    let step = refineEdges && !lockOuterViewport && !mosaic.extended ? min(distance, 48) : distance
    guard CGPreflightPostEventAccess(),
      let event = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
        wheel1: mosaic.upward ? step : -step, wheel2: 0, wheel3: 0)
    else {
      pause("请检查辅助功能权限")
      return
    }
    event.flags = []
    event.location = CGPoint(x: target.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - target.y)
    event.post(tap: .cghidEventTap)
    lastStep = now
  }
  static func atEdge(_ position: Double?, upward: Bool) -> Bool {
    guard let position, (0...1).contains(position) else { return false }
    return upward ? position <= 0.00001 : position >= 0.99999
  }
  nonisolated static func targetPoint(_ point: CGPoint, in rect: CGRect) -> CGPoint {
    guard rect.contains(point) else { return CGPoint(x: rect.midX, y: rect.midY) }
    return CGPoint(x: max(rect.minX + 4, min(point.x, rect.maxX - 4)),
                   y: max(rect.minY + 4, min(point.y, rect.maxY - 4)))
  }
  private var expanded = false
  private var compact = false
  private var normal = CGRect.zero
  private var visible = CGRect.zero
  private var mosaic: ScrollMosaic { thumbnail.mosaic }
  private var monitor: Any?
  private var finishing = false
  private var missedFrames = 0
  private var scale: CGFloat = 1
  static func windowPixels(_ region: CGRect, in window: CGRect, scale: CGFloat) -> CGRect {
    let local = region.offsetBy(dx: -window.minX, dy: -window.minY)
    return CGRect(x: (local.minX * scale).rounded(), y: (local.minY * scale).rounded(),
                  width: (local.width * scale).rounded(), height: (local.height * scale).rounded())
  }
  func startLive(screen: NSScreen, display: SCDisplay, rect: CGRect) {
    let area = SCStreamConfiguration()
    area.sourceRect = CGRect(
      x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
    area.width = Int(rect.width * screen.backingScaleFactor)
    area.height = Int(rect.height * screen.backingScaleFactor)
    area.showsCursor = false
    var filter: SCContentFilter?
    let globalRect = area.sourceRect.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
    // Some layered windows only render in the display composite. Keep this
    // choice fixed after the first moving frame updates the detection status.
    let source = sourceWindow
    let preferWindow = detected && refineEdges
    let composite = preferWindow ? nil : globalRect
    var windowCrop: CGRect?
    var lastCrop: CGRect?

    start(screen: screen, rect: rect) { [weak panel, weak self] in
      if windowCrop == nil && self?.mosaic.crop != lastCrop {
        lastCrop = self?.mosaic.crop
        filter = nil
      }
      if filter == nil {
        let live = try await SCShareableContent.excludingDesktopWindows(
          false, onScreenWindowsOnly: true)
        guard let panel else { throw CancellationError() }
        // Keep overlays and unrelated windows out of automatically detected captures.
        if preferWindow {
          guard let source, let window = live.windows.first(where: { $0.windowID == source.id }),
            window.frame == source.frame, window.frame.contains(globalRect)
          else { throw ScrollCaptureError.changed }
          // A desktop-independent capture can ignore sourceRect and scale from
          // the window origin. Request unscaled content and crop in pixel space.
          let factor = screen.backingScaleFactor
          windowCrop = Self.windowPixels(globalRect, in: window.frame, scale: factor)
          area.sourceRect = .zero
          area.width = Int((window.frame.width * factor).rounded())
          area.height = Int((window.frame.height * factor).rounded())
          area.ignoreShadowsSingleWindow = true
          filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
          let excluded = live.windows.filter {
            Int($0.windowID) == panel.windowNumber
              || ($0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
                && $0.windowLayer > 0)
          }
          guard excluded.contains(where: { Int($0.windowID) == panel.windowNumber }) else {
            throw CancellationError()
          }
          filter = SCContentFilter(display: display, excludingWindows: excluded)
        }
      }
      try await ScrollSource.check(source, composite: composite)
      try Task.checkCancellation()
      let frame = try await SCScreenshotManager.captureImage(contentFilter: filter!, configuration: area)
      try await ScrollSource.check(source, composite: composite)
      guard let windowCrop else { return frame }
      guard windowCrop.maxX <= CGFloat(frame.width), windowCrop.maxY <= CGFloat(frame.height),
        let selected = frame.cropping(to: windowCrop)
      else { throw ScrollCaptureError.changed }
      return selected
    }
  }
  func start(screen: NSScreen, rect: CGRect, sample: @escaping () async throws -> CGImage) {
    scale = screen.backingScaleFactor
    let f = screen.visibleFrame.insetBy(dx: 10, dy: 10)
    visible = f
    let r = rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
    target = CGPoint(x: r.midX, y: r.midY)
    if let scrollPoint {
      target = CGPoint(x: screen.frame.minX + scrollPoint.x, y: screen.frame.minY + scrollPoint.y)
    }
    distance = Int32(min(240, max(12, rect.height * 0.32)))
    targetWindow = sourceWindow.map { Int($0.id) } ?? NSWindow.windowNumber(at: target, belowWindowWithWindowNumber: 0)
    let width: CGFloat = 268
    let height = min(f.height, max(392, min(540, r.height)))
    let top = min(f.maxY, max(f.minY + height, r.maxY))
    if f.maxX - r.maxX >= width + 12 || r.minX - f.minX >= width + 12 {
      let x = f.maxX - r.maxX >= width + 12 ? r.maxX + 12 : r.minX - width - 12
      normal = CGRect(x: x, y: top - height, width: width, height: height)
    } else {
      compact = true
      let w = min(472, f.width)
      let h: CGFloat = 140
      let y = r.minY - f.minY >= h + 10 ? r.minY - h - 10 : min(f.maxY - h, r.maxY + 10)
      var x = min(f.maxX - w, max(f.minX, r.midX - w / 2))
      if CGRect(x: x, y: y, width: w, height: h).insetBy(dx: -8, dy: -8).contains(target) {
        x = target.x > f.midX ? f.minX : f.maxX - w
      }
      normal = CGRect(x: x, y: y, width: w, height: h)
    }
    thumbnail.mosaic.refineEdges = refineEdges && !lockOuterViewport
    positionMasks(screen: screen, rect: r)
    preparePanel(sample: sample, screen: screen, original: r)
  }
  private func positionMasks(screen: NSScreen, rect r: CGRect) {
    // Leave the capture area physically uncovered so the underlying window receives scrolling.
    let screenBounds = screen.frame
    for (index, edge) in [
      CGRect(
        x: screenBounds.minX, y: r.maxY, width: screenBounds.width,
        height: screenBounds.maxY - r.maxY),
      CGRect(
        x: screenBounds.minX, y: screenBounds.minY, width: screenBounds.width,
        height: r.minY - screenBounds.minY),
      CGRect(x: screenBounds.minX, y: r.minY, width: r.minX - screenBounds.minX, height: r.height),
      CGRect(x: r.maxX, y: r.minY, width: screenBounds.maxX - r.maxX, height: r.height),
    ].enumerated() {
      let shade =
        index < shades.count
        ? shades[index]
        : NSPanel(
          contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
          defer: false)
      if index == shades.count { shades.append(shade) }
      guard edge.width >= 1, edge.height >= 1 else {
        shade.orderOut(nil)
        continue
      }
      shade.setFrame(edge, display: false)
      shade.backgroundColor = .clear
      shade.isOpaque = false
      shade.ignoresMouseEvents = true
      shade.hasShadow = false
      shade.level = .screenSaver
      shade.hidesOnDeactivate = false
      shade.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      let mask = ScrollMask(frame: CGRect(origin: .zero, size: edge.size))
      mask.selection = r.offsetBy(dx: -edge.minX, dy: -edge.minY)
      shade.contentView = mask
      shade.orderFrontRegardless()
    }
  }
  private func preparePanel(
    sample: @escaping () async throws -> CGImage, screen: NSScreen, original: CGRect
  ) {
    panel.level = .screenSaver
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isMovableByWindowBackground = true
    panel.hasShadow = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    let body = NSView()
    panel.contentView = body
    body.wantsLayer = true
    body.layer?.cornerRadius = 17
    body.layer?.cornerCurve = .continuous
    body.layer?.masksToBounds = true
    body.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(1).cgColor
    titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
    sizeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    sizeLabel.textColor = .secondaryLabelColor
    label.font = .systemFont(ofSize: 12)
    label.textColor = .secondaryLabelColor
    label.lineBreakMode = .byTruncatingTail
    label.maximumNumberOfLines = 1
    statusIcon.setAccessibilityElement(false)
    statusIcon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
    preview.hasVerticalScroller = true
    preview.autohidesScrollers = true
    preview.scrollerStyle = .overlay
    preview.backgroundColor = .controlBackgroundColor
    preview.documentView = thumbnail
    preview.wantsLayer = true
    preview.layer?.cornerRadius = 9
    preview.layer?.cornerCurve = .continuous
    preview.layer?.masksToBounds = true
    preview.toolTip = "边框标出当前画面在长图中的位置"
    for (button, title, action) in [
      (zoomButton, "放大", #selector(toggleZoom)), (cancelButton, "取消", #selector(cancel)),
      (finishButton, "完成", #selector(finish)),
      (autoUp, "自动向上", #selector(toggleAuto(_:))),
      (autoDown, "自动向下", #selector(toggleAuto(_:))),
    ] {
      button.title = title
      button.bezelStyle = .rounded
      button.target = self
      button.action = action
      body.addSubview(button)
    }
    updateButtons()
    finishButton.bezelColor = ButtonTheme.current.nsColor
    finishButton.keyEquivalent = "\r"
    finishButton.isEnabled = false
    cancelButton.toolTip = "返回调整选区 · Esc 退出截图"
    body.addSubview(titleLabel)
    body.addSubview(statusIcon)
    body.addSubview(sizeLabel)
    body.addSubview(label)
    body.addSubview(preview)
    layoutControls()
    panel.title = "滚动长截图"
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(panel)
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      guard let self, self.panel.isKeyWindow else { return e }
      if e.keyCode == 53 {
        if e.isARepeat { return nil }
        self.handleEscape()
        return nil
      }
      if e.keyCode == 36 || e.keyCode == 76 {
        self.finish()
        return nil
      }
      return e
    }
    task = Task { [weak self] in
      var gate = ScrollFrameGate()
      while !Task.isCancelled {
        if self?.expanded == true {
          try? await Task.sleep(for: .milliseconds(100))
          continue
        }
        do {
          let frame = try await sample()
          guard !Task.isCancelled, let self else { return }
          if self.expanded { continue }
          if self.refineEdges, !gate.ready(frame, at: ProcessInfo.processInfo.systemUptime) {
            try? await Task.sleep(for: .milliseconds(65))
            continue
          }
          let before = self.mosaic.height
          let priorCrop = self.mosaic.crop
          let result = self.thumbnail.mosaic.append(frame)
          let trimmed = priorCrop == nil && self.mosaic.crop != nil
          if trimmed, let crop = self.mosaic.crop {
            let adjusted = CGRect(
              x: original.minX + crop.minX / self.scale, y: original.maxY - crop.maxY / self.scale,
              width: crop.width / self.scale, height: crop.height / self.scale)
            self.positionMasks(screen: screen, rect: adjusted)
            self.target = Self.targetPoint(self.target, in: adjusted)
            self.detected = true
            self.distance = Int32(min(240, max(12, adjusted.height * 0.32)))
          }
          let updated = trimmed || self.mosaic.height > before
          self.missedFrames = result == self.mosaic.status ? 0 : self.missedFrames + 1
          let warn = self.missedFrames >= 4
          if updated {
            self.reachedEdge = false
            if !self.manuallyPaused { self.autoNotice = nil }
            self.updateButtons()
          }
          await self.advance(updated: updated, warning: warn)
          guard !Task.isCancelled, !self.expanded else { continue }
          self.label.stringValue =
            self.autoNotice
            ?? (warn
              ? result
              : (self.autoRunning
                ? "正在自动向" + self.direction + "滚动"
                : (!self.autoTargetAvailable
                  ? "请手动拖动最外层滚动条"
                  : (self.lockOuterViewport ? "已锁定外层 · 向"
                    : self.detected && !self.mosaic.extended ? "已识别滚动区 · 向" : "在选区内向")
                    + self.direction + "滚动")))
          self.updateStatusIcon(warning: warn)
          self.label.toolTip = self.label.stringValue
          if updated {
            self.titleLabel.stringValue = self.mosaic.extended
              ? "长截图 · " + String(self.mosaic.segmentCount) + " 段" : "长截图"
            self.sizeLabel.stringValue = "\(self.mosaic.width) × \(self.mosaic.height) px"
            self.finishButton.isEnabled = self.mosaic.extended
            self.layoutImage()
          }
          if self.finishing {
            self.complete(self.mosaic)
            return
          }
        } catch {
          guard !Task.isCancelled else { return }
          guard let self else { return }
          switch error {
          case ScrollCaptureError.unavailable: self.sourceFailure = "此窗口不允许截取，请更换窗口"
          case ScrollCaptureError.changed: self.sourceFailure = "窗口已变化，请重新框选"
          default: break
          }
          if self.sourceFailure != nil {
            self.manuallyPaused = false
            if !self.expanded { self.zoomButton.toolTip = "放大预览" }
          }
          self.pause()
          self.updateStatusIcon(warning: true)
          self.label.stringValue = self.sourceFailure ?? "读取失败，请检查录屏权限"
          self.label.toolTip = self.label.stringValue
          if self.finishing {
            self.complete(self.mosaic)
            return
          }
          if self.sourceFailure != nil {
            self.task = nil
            return
          }
        }
        try? await Task.sleep(for: .milliseconds(105))
      }
    }
  }
  private func updateStatusIcon(warning: Bool) {
    let symbol: String
    let color: NSColor
    if expanded && sourceFailure == nil {
      symbol = "magnifyingglass"
      color = .secondaryLabelColor
    } else if warning {
      symbol = "exclamationmark.triangle.fill"
      color = .systemOrange
    } else if reachedEdge {
      symbol = "checkmark.circle.fill"
      color = .systemGreen
    } else if autoRunning {
      symbol = mosaic.upward ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
      color = ButtonTheme.current.nsColor
    } else if autoNotice != nil {
      symbol = "pause.circle"
      color = .secondaryLabelColor
    } else {
      symbol = "rectangle.expand.vertical"
      color = ButtonTheme.current.nsColor
    }
    statusIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    statusIcon.contentTintColor = color
    label.textColor = warning ? .systemOrange : .labelColor
  }

  private func layoutControls() {
    let small = compact && !expanded
    var frame = normal
    if expanded {
      let w = min(visible.width, max(540, CGFloat(mosaic.width) / scale + 28))
      let h = min(visible.height, max(360, CGFloat(mosaic.height) / scale + 126))
      frame = CGRect(x: visible.midX - w / 2, y: visible.midY - h / 2, width: w, height: h)
    }
    panel.setFrame(frame, display: true)
    let w = frame.width
    let h = frame.height
    let left: CGFloat = small ? 134 : 14
    let available = w - left - 14
    titleLabel.frame = CGRect(x: left, y: h - 30, width: available - 78, height: 19)
    sizeLabel.frame = CGRect(x: left, y: h - 48, width: available - 78, height: 17)
    zoomButton.frame = CGRect(x: w - 90, y: h - 46, width: 80, height: 32)
    zoomButton.title = expanded ? "返回" : "放大"
    zoomButton.image = NSImage(systemSymbolName: expanded
      ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
      accessibilityDescription: nil)
    zoomButton.setAccessibilityLabel(zoomButton.title)
    zoomButton.imagePosition = .imageLeading
    zoomButton.toolTip = expanded ? "返回小窗" : (sourceFailure == nil ? "放大预览并暂停滚动" : "放大预览")
    let statusY: CGFloat = small ? 17 : expanded ? 23 : 94
    statusIcon.frame = CGRect(x: left, y: statusY, width: 16, height: 18)
    let actionsWidth: CGFloat = small ? 141 : expanded ? 192 : 0
    label.frame = CGRect(x: left + 21, y: statusY - 1, width: available - 21 - actionsWidth, height: 20)
    let actionWidth = small ? 68 : expanded ? 92 : (available - 6) / 2
    let actionY: CGFloat = expanded ? 14 : 8
    cancelButton.frame = CGRect(x: w - 15 - actionWidth * 2, y: actionY, width: actionWidth, height: 34)
    finishButton.frame = CGRect(x: w - 10 - actionWidth, y: actionY, width: actionWidth, height: 34)
    autoUp.isHidden = expanded
    autoDown.isHidden = expanded
    let half = (available - 6) / 2
    autoUp.frame = CGRect(x: left - 4, y: small ? 51 : 50, width: half + 8, height: 34)
    autoDown.frame = CGRect(x: left + half + 2, y: small ? 51 : 50, width: half + 8, height: 34)
    thumbnail.overview = small
    thumbnail.nativeScale = expanded ? 1 / scale : nil
    preview.hasHorizontalScroller = expanded
    thumbnail.showViewport = !expanded
    preview.hasVerticalScroller = !small
    if small {
      preview.frame = CGRect(x: 12, y: 12, width: 108, height: h - 24)
    } else {
      let bottom: CGFloat = expanded ? 62 : 124
      preview.frame = CGRect(x: 14, y: bottom, width: w - 28, height: h - bottom - 60)
    }
    updateStatusIcon(warning: sourceFailure != nil)
    layoutImage()
  }
  private func layoutImage() {
    guard mosaic.width > 0 else { return }
    let size = preview.contentSize
    let width = expanded ? max(size.width, CGFloat(mosaic.width) / scale) : size.width
    let height = expanded ? ceil(CGFloat(mosaic.height) / scale)
      : ceil(width * CGFloat(mosaic.height) / CGFloat(mosaic.width))
    thumbnail.setFrameSize(CGSize(width: width,
      height: thumbnail.overview ? size.height : max(size.height, height)))
    thumbnail.needsDisplay = true
    thumbnail.scroll(CGPoint(x: 0, y: mosaic.upward ? max(0, thumbnail.bounds.height - size.height) : 0))
  }
  func handleEscape() {
    // A screenshot-owned scrolling session always exits in one Escape,
    // even in expanded preview or while final composition is in flight.
    if let exit = onEscape {
      done = nil
      stop(nil)
      exit()
    } else if expanded && !finishing {
      toggleZoom()
    } else {
      cancel()
    }
  }

  @objc private func toggleZoom() {
    guard mosaic.width > 0, !finishing else { return }
    if !expanded { normal = panel.frame }
    if autoRunning { manuallyPaused = true }
    pause(manuallyPaused ? "已暂停，可继续向" + direction + "滚动" : autoNotice)
    expanded.toggle()
    missedFrames = 0
    label.textColor = .secondaryLabelColor
    if let sourceFailure {
      label.stringValue = sourceFailure + (expanded && mosaic.extended ? " · 可完成已有截图" : "")
    } else {
      label.stringValue =
        expanded ? "已暂停 · 滚动查看细节，返回继续截图" : (autoNotice ?? "在选区内向" + direction + "滚动")
    }
    label.toolTip = label.stringValue
    layoutControls()
  }
  @objc func finish() {
    guard mosaic.extended, !finishing else { return }
    if expanded || task == nil {
      complete(mosaic)
      return
    }
    finishing = true
    pause()
    finishButton.isEnabled = false
    label.stringValue = "正在获取最后一帧…"
  }
  func complete(_ snapshot: ScrollMosaic) {
    finishing = true
    pause()
    finishButton.isEnabled = false
    label.stringValue = "正在合成长图…"
    task?.cancel()
    task = Task { [weak self] in
      let cg = await snapshot.compose()
      guard let self, !Task.isCancelled else { return }
      self.task = nil
      guard let cg else {
        self.finishing = false
        self.updateButtons()
        self.finishButton.isEnabled = true
        self.label.stringValue = "合成长图失败，请重试"
        return
      }
      let size = CGSize(width: CGFloat(cg.width) / self.scale, height: CGFloat(cg.height) / self.scale)
      self.stop(NSImage(cgImage: cg, size: size))
    }
  }
  @objc func cancel() { stop(nil) }
  func stop(_ image: NSImage?) {
    pause()
    task?.cancel()
    task = nil
    if let monitor {
      NSEvent.removeMonitor(monitor)
      self.monitor = nil
    }
    shades.forEach { $0.orderOut(nil) }
    shades.removeAll()
    panel.orderOut(nil)
    onEscape = nil
    let completion = done
    done = nil
    completion?(image)
  }
}

final class PinCropView: NSView {
  var start: CGPoint?
  var rect = CGRect.zero
  override func draw(_ dirtyRect: NSRect) {
    let mask = NSBezierPath(rect: bounds)
    mask.appendRect(rect)
    mask.windingRule = .evenOdd
    NSColor.black.withAlphaComponent(0.48).setFill()
    mask.fill()
    if !rect.isEmpty {
      ButtonTheme.current.nsColor.setStroke()
      let outline = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
      outline.lineWidth = 2
      outline.stroke()
    }
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor,
    ]
    for hint: NSString in ["拖动裁剪 · 回车确认 · Esc 取消", "回车确认 · Esc 取消", "↩ 确认"] {
      let size = hint.size(withAttributes: attrs)
      let tag = CGRect(x: 6, y: 6, width: ceil(size.width) + 16, height: ceil(size.height) + 8)
      guard bounds.insetBy(dx: 6, dy: 6).contains(tag) else { continue }
      let box = tag.intersects(rect) ? tag.offsetBy(dx: 0, dy: bounds.height - tag.height - 12) : tag
      guard !box.intersects(rect) else { return }
      IslandGlass.drawSurface(box)
      hint.draw(at: CGPoint(x: box.minX + 8, y: box.minY + 4), withAttributes: attrs)
      break
    }
  }
  func select(_ event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    if event.type == .leftMouseDown { start = p }
    guard let a = start else { return }
    rect = CGRect(x: min(a.x, p.x), y: min(a.y, p.y), width: abs(p.x - a.x), height: abs(p.y - a.y))
      .intersection(bounds)
    needsDisplay = true
  }
}
