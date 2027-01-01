import AppKit
import Combine
import Darwin
import ImageIO
import UniformTypeIdentifiers

enum ClipKind: Hashable, Codable {
  case text, link, image, files
}

// A pasteboard item belongs to a single transaction. Keep just the supported
// representations, never an NSPasteboardItem or its data provider.
enum ClipPayload: Equatable, Codable {
  case text(String, url: String?, formats: [String: Data])
  case files([URL])
  case image(Data, type: String)

  // Classification only. Review and submit the exact original text, including
  // long addresses and invisible characters before or within the scheme.
  fileprivate static func schemePrefix(_ text: String) -> String {
    let first = text.utf8.drop(while: { $0 <= 32 }).startIndex
    var prefix = ""
    for scalar in text.unicodeScalars[first...] {
      // Browsers also remove embedded ASCII tabs and line breaks in URLs.
      if scalar.properties.isDefaultIgnorableCodePoint || scalar == "\t" || scalar == "\n" || scalar == "\r" {
        continue
      }
      if prefix.isEmpty && (scalar.properties.isWhitespace || scalar.value <= 32) { continue }
      guard scalar.isASCII else { break }
      prefix.unicodeScalars.append(scalar)
      if prefix.utf8.count == 8 { break }
    }
    return prefix.lowercased()
  }

  static func hasAddressPrefix(_ text: String) -> Bool {
    let scheme = schemePrefix(text)
    return ["https://", "http://", "ftp://", "mailto:"].contains { scheme.hasPrefix($0) }
  }

  // The filename is searchable and the URL can enter an encrypted backup.
  // Apply the same screening to public.file-url and public.url with a raster.
  fileprivate static func screenedFile(_ raw: String) -> URL? {
    // A Finder file reference may contain only an ID until it is resolved.
    guard let url = PasteboardFiles.localURL(raw), !containsAPIKey(raw, url: url.path) else { return nil }
    return url
  }

  // Look at each representation without rendering untrusted HTML or loading links.
  static func containsAPIKey(_ value: String, url: String?, formats: [String: Data] = [:]) -> Bool {
    screenedFormats(value, url: url, formats: formats, allowPlainCopy: false) == nil
  }

  // Keep the raw detector conservative. An independent string can sometimes
  // be saved on its own, but never with the ambiguous HTML attached.
  fileprivate static func screenedFormats(
    _ value: String, url: String?, formats: [String: Data], allowPlainCopy: Bool
  ) -> [String: Data]? {
    func matches(_ text: String) -> Bool {
      var copy = text
      return copy.withUTF8 { containsKey($0) }
    }
    if matches(value) { return nil }
    // Canonically equivalent strings can contain different credential bytes.
    if let url, !ClipItem.sameUTF8(url, value), matches(url) { return nil }
    var safe = formats
    for (type, data) in formats {
      switch data.withUnsafeBytes({ screenFormat($0.bindMemory(to: UInt8.self), type) }) {
      case .keep: continue
      case .reject: return nil
      case .ambiguous:
        guard allowPlainCopy, url == nil, formats.count == 1, matchesPlainCopy(value, data)
        else { return nil }
      case .isolatedIdeograph: break
      }
      safe.removeValue(forKey: type)
    }
    return safe
  }

  // Recreate a literal wrapper from the already screened string. Require
  // byte equality, including byte order. No attributes, escapes, hidden
  // content, or HTML parser. A BOM alone proves nothing.
  private static func matchesPlainCopy(_ value: String, _ data: Data) -> Bool {
    guard value.contains("sk-") else { return false }
    var ideograph = false
    for scalar in value.unicodeScalars {
      switch scalar.value {
      case 0x4e00...0x9fff: ideograph = true
      case 32, 45, 48...57, 65...90, 95, 97...122: continue
      default:
        guard "，。！？；：、（）“”‘’《》【】".unicodeScalars.contains(scalar) else { return false }
      }
    }
    guard ideograph else { return false }
    let encoding: String.Encoding
    let bom: Int
    switch Array(data.prefix(2)) {
    case [0xff, 0xfe]: encoding = .utf16LittleEndian; bom = 2
    case [0xfe, 0xff]: encoding = .utf16BigEndian; bom = 2
    case [0x3c, 0]: encoding = .utf16LittleEndian; bom = 0
    case [0, 0x3c]: encoding = .utf16BigEndian; bom = 0
    default: return false
    }
    var bytes = data.dropFirst(bom)
    // Some producers terminate the single paragraph with a line ending.
    let little = encoding == .utf16LittleEndian
    if bytes.suffix(2).elementsEqual(little ? [10, 0] : [0, 10]) { bytes = bytes.dropLast(2) }
    if bytes.suffix(2).elementsEqual(little ? [13, 0] : [0, 13]) { bytes = bytes.dropLast(2) }
    let overhead = bytes.count / 2 - value.utf16.count
    for tag in ["p", "span", "div"] {
      let open = "<\(tag)>", close = "</\(tag)>"
      guard overhead == open.utf8.count + close.utf8.count,
        (open + value + close).data(using: encoding) == bytes else { continue }
      // Resolve only ideographs inside a wide ASCII token. Another narrow
      // or mixed-width prefix must still trip the original projection.
      return bytes.withUnsafeBytes {
        !foldedHTMLHasKey($0.bindMemory(to: UInt8.self), little: little, matchingPlain: true)
      }
    }
    return false
  }

  // Search the original bytes in place. A multi-megabyte HTML or RTF copy
  // usually has very few escapes that can contribute to a key.
  private static func find(_ byte: UInt8, in bytes: UnsafeBufferPointer<UInt8>, from start: Int = 0) -> Int? {
    guard start < bytes.count, let base = bytes.baseAddress else { return nil }
    if base[start] == byte { return start }
    guard let hit = memchr(base + start, Int32(byte), bytes.count - start) else { return nil }
    return hit - UnsafeMutableRawPointer(mutating: base)
  }

  private static func literalKey(_ bytes: UnsafeBufferPointer<UInt8>, allowAdjacent: Bool = false) -> Bool {
    func word(_ b: UInt8) -> Bool {
      (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || b == 95
    }
    // Preserve the boundary before "s", but skip invisible scalars *inside*
    // a candidate. Only decode at most 22 gaps per candidate, in place.
    func skipHidden(_ i: inout Int) {
      while i < bytes.count && bytes[i] >= 0xc2 {
        var decoder = UTF8()
        var remaining = bytes[i...].makeIterator()
        guard case .scalarValue(let scalar) = decoder.decode(&remaining),
          scalar.properties.isDefaultIgnorableCodePoint else { return }
        i += scalar.utf8.count
      }
    }
    guard let first = find(UInt8(ascii: "s"), in: bytes), first <= bytes.count - 23 else { return false }
    candidate: for i in first...(bytes.count - 23) where bytes[i] == UInt8(ascii: "s") {
      if bytes[i + 1] != UInt8(ascii: "k") && bytes[i + 1] < 0xc2 { continue }
      if i > 0 && word(bytes[i-1]) && !allowAdjacent { continue }
      var j = i + 1
      if bytes[j] >= 0xc2 { skipHidden(&j) }
      guard j < bytes.count && bytes[j] == UInt8(ascii: "k") else { continue }
      j += 1
      if j < bytes.count && bytes[j] >= 0xc2 { skipHidden(&j) }
      guard j < bytes.count && bytes[j] == UInt8(ascii: "-") else { continue }
      for _ in 0..<20 {
        j += 1
        if j < bytes.count && bytes[j] >= 0xc2 { skipHidden(&j) }
        guard j < bytes.count && (word(bytes[j]) || bytes[j] == 45) else { continue candidate }
      }
      return true
    }
    return false
  }

  private static func digit(_ c: UInt8) -> UInt8? {
    switch c {
    case 48...57: return c - 48
    case 65...70: return c - 55
    case 97...102: return c - 87
    default: return nil
    }
  }

  static func hexByte(_ high: UInt8, _ low: UInt8) -> UInt8? {
    guard let hi = digit(high), let lo = digit(low) else { return nil }
    return (hi << 4) | lo
  }

  // HTML permits leading zeroes and a numeric reference without a semicolon.
  // Consume the whole digit run without overflowing or allocating a String.
  private static func number(_ bytes: UnsafeBufferPointer<UInt8>, at index: inout Int,
                             radix: Int = 10) -> Int? {
    let start = index
    var value = 0
    while index < bytes.count, let d = digit(bytes[index]), d < radix {
      value = value * radix + Int(d)
      guard value <= 0x10ffff else { return nil }
      index += 1
    }
    return index > start ? value : nil
  }

  private static func htmlEntity(_ bytes: UnsafeBufferPointer<UInt8>, at index: inout Int) -> Int? {
    if bytes[index] == UInt8(ascii: "#") {
      index += 1
      let hex = index < bytes.count && (bytes[index] == UInt8(ascii: "x") || bytes[index] == UInt8(ascii: "X"))
      if hex { index += 1 }
      guard let value = number(bytes, at: &index, radix: hex ? 16 : 10) else { return nil }
      if index < bytes.count && bytes[index] == UInt8(ascii: ";") { index += 1 }
      return value
    }
    // Named references used by credentials, URL escapes and inline display rules.
    let tail = bytes[index...]
    func named(_ name: String, _ unit: Int) -> Int? {
      guard tail.starts(with: name.utf8) else { return nil }
      index += name.utf8.count
      return unit
    }
    switch bytes[index] {
    case UInt8(ascii: "z"): return named("zwj;", 0x200d) ?? named("zwnj;", 0x200c)
    case UInt8(ascii: "s"):
      return named("shy;", 0xad) ?? named("shy", 0xad) ?? named("semi;", 59) ?? named("sol;", 47)
    case UInt8(ascii: "c"): return named("colon;", 58)
    case UInt8(ascii: "e"): return named("excl;", 33)
    case UInt8(ascii: "b"): return named("bsol;", 92)
    case UInt8(ascii: "Z"): return named("ZeroWidthSpace;", 0x200b)
    case UInt8(ascii: "l"): return named("lrm;", 0x200e) ?? named("lowbar;", 95)
    case UInt8(ascii: "r"): return named("rlm;", 0x200f)
    case UInt8(ascii: "a"): return named("af;", 0x2061) ?? named("ast;", 42) ?? named("apos;", 39)
    case UInt8(ascii: "m"): return named("midast;", 42)
    case UInt8(ascii: "q"): return named("quot;", 34)
    case UInt8(ascii: "Q"): return named("QUOT;", 34)
    case UInt8(ascii: "A"): return named("ApplyFunction;", 0x2061)
    case UInt8(ascii: "i"): return named("it;", 0x2062) ?? named("ic;", 0x2063)
    case UInt8(ascii: "I"): return named("InvisibleTimes;", 0x2062) ?? named("InvisibleComma;", 0x2063)
    case UInt8(ascii: "N"):
      if let simple = named("NewLine;", 10) ?? named("NoBreak;", 0x2060) { return simple }
      return named("NegativeMediumSpace;", 0x200b) ?? named("NegativeThickSpace;", 0x200b)
        ?? named("NegativeThinSpace;", 0x200b) ?? named("NegativeVeryThinSpace;", 0x200b)
    case UInt8(ascii: "U"): return named("UnderBar;", 95)
    case UInt8(ascii: "p"): return named("percnt;", 37)
    case UInt8(ascii: "T"): return named("Tab;", 9)
    default: return nil
    }
  }

  // Skip unchanged spans with memchr and only allocate on a valid escape.
  private static func decode(_ bytes: UnsafeBufferPointer<UInt8>, marker: UInt8) -> [UInt8]? {
    // After rich-text decoding an "s" must be literal or come from %73.
    // Even an escaped "7" (%37) still contains a 7. Avoid walking long
    // sequences of percent signs when no key can start anywhere.
    if marker == UInt8(ascii: "%"), find(UInt8(ascii: "s"), in: bytes) == nil,
      find(UInt8(ascii: "7"), in: bytes) == nil { return nil }
    var decoded = [UInt8]()
    var start = 0, search = 0
    while let i = find(marker, in: bytes, from: search), i + 1 < bytes.count {
      var end = i + 1
      search = end
      let value: UInt8?
      var second: UInt8?
      var hidden: UnicodeScalar?
      switch marker {
      case UInt8(ascii: "&"):
        if bytes[end] == UInt8(ascii: "f"), bytes[end...].starts(with: "fjlig;".utf8) {
          value = UInt8(ascii: "f")
          second = UInt8(ascii: "j")
          end += 6
        } else if let unit = htmlEntity(bytes, at: &end) {
          if let scalar = UnicodeScalar(unit), scalar.properties.isDefaultIgnorableCodePoint {
            hidden = scalar
            value = nil
          } else { value = UInt8(exactly: unit) }
        } else { continue }
      default:
        guard end + 1 < bytes.count else { continue }
        value = hexByte(bytes[end], bytes[end + 1])
        end += 2
      }
      guard value != nil || hidden != nil else { continue }
      if start == 0 { decoded.reserveCapacity(bytes.count) }
      if i > start { decoded.append(contentsOf: bytes[start..<i]) }
      if let hidden { decoded.append(contentsOf: hidden.utf8) }
      if let value { decoded.append(value) }
      if let second { decoded.append(second) }
      start = end
      search = end
    }
    guard start > 0 else { return nil }
    decoded.append(contentsOf: bytes[start...])
    return decoded
  }

  // Project RTF locally. A Unicode fallback counts RTF characters, so \'hh
  // consumes one fallback slot. \uc is scoped to its enclosing group.
  private static func joinedRTF(_ bytes: UnsafeBufferPointer<UInt8>) -> [UInt8] {
    func letter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
    var text = [UInt8]()
    text.reserveCapacity(bytes.count)
    var i = 0, skip = 0, fallback = 1
    var groups = [Int]()
    var highSurrogate: (unit: Int, end: Int)?
    // Ignorable destinations (e.g. comments) are absent from rendered words.
    // Still screen their decoded content independently for hyperlink fields.
    var destination: (depth: Int, start: Int)?
    var fields = [UInt8]()
    func emit(_ byte: UInt8) {
      if skip > 0 { skip -= 1 } else { text.append(byte) }
    }
    func completesUTF8() -> Bool {
      let n = text.count
      return n > 0 && (0xc2...0xdf).contains(text[n - 1])
        || n > 1 && (0xe0...0xef).contains(text[n - 2])
        || n > 2 && (0xf0...0xf4).contains(text[n - 3])
    }
    while i < bytes.count {
      let byte = bytes[i]
      i += 1
      switch byte {
      case 10, 13: continue
      case UInt8(ascii: "{"):
        skip = 0
        groups.append(fallback)
      case UInt8(ascii: "}"):
        skip = 0
        if let field = destination, field.depth == groups.count {
          fields.append(32)
          fields.append(contentsOf: text[field.start...])
          text.removeSubrange(field.start...)
          destination = nil
        }
        fallback = groups.popLast() ?? 1
      case UInt8(ascii: "\\") where i < bytes.count:
        guard letter(bytes[i]) else {
          let symbol = bytes[i]
          i += 1
          if symbol == 42, destination == nil, !groups.isEmpty, i >= 3, bytes[i - 3] == 123 {
            destination = (groups.count, text.count)
          } else if symbol == 39, i + 1 < bytes.count, let hex = hexByte(bytes[i], bytes[i + 1]) {
            // In ANSI RTF the soft hyphen is one character, including when
            // it is the fallback for a preceding Unicode control.
            if hex == 0xad, skip == 0, !completesUTF8() {
              text.append(contentsOf: [0xc2, 0xad])
            } else { emit(hex) }
            i += 2
          } else if symbol == 123 || symbol == 125 || symbol == 92 {
            emit(symbol)
          } else if symbol == 126 || symbol == 95 {  // Nonbreaking space or hyphen.
            emit(32)
          } else if skip > 0 { skip -= 1 }
          continue
        }
        let start = i
        while i < bytes.count && letter(bytes[i]) { i += 1 }
        let control = bytes[start..<i]
        let negative = i + 1 < bytes.count && bytes[i] == 45 && (48...57).contains(bytes[i + 1])
        if negative { i += 1 }
        var value = 0
        while i < bytes.count && (48...57).contains(bytes[i]) {
          value = min(65_536, value * 10 + Int(bytes[i]) - 48)
          i += 1
        }
        if i < bytes.count && bytes[i] == 32 { i += 1 }
        if skip > 0 { skip -= 1; continue }
        // Single-letter styling controls (e.g. bold and italic) are common.
        if control.count == 1 && control.first != 117 { continue }
        if control.elementsEqual("uc".utf8) {
          fallback = negative ? 1 : value
        } else if control.elementsEqual("u".utf8) {
          // RTF encodes supplementary variation selectors as two signed
          // UTF-16 controls. Keep a delimiter for any unpaired surrogate.
          var unit = negative ? 65_536 - value : value
          if let high = highSurrogate, high.end == text.count, text.last == 32,
            (0xdc00...0xdfff).contains(unit) {
            unit = 0x10000 + ((high.unit - 0xd800) << 10) + (unit - 0xdc00)
            text.removeLast()
          }
          highSurrogate = (0xd800...0xdbff).contains(unit) ? (unit, text.count + 1) : nil
          if let scalar = UnicodeScalar(unit), scalar.properties.isDefaultIgnorableCodePoint {
            text.append(contentsOf: scalar.utf8)
          } else { text.append(unit < 128 ? UInt8(unit) : 32) }
          skip = fallback
        } else if control.elementsEqual("par".utf8) || control.elementsEqual("line".utf8)
          || control.elementsEqual("tab".utf8) || control.elementsEqual("emspace".utf8)
          || control.elementsEqual("enspace".utf8)
          || control.elementsEqual("cell".utf8) || control.elementsEqual("row".utf8)
          || control.elementsEqual("page".utf8) || control.elementsEqual("bullet".utf8)
          || control.elementsEqual("emdash".utf8) || control.elementsEqual("endash".utf8)
          || control.elementsEqual("ldblquote".utf8) || control.elementsEqual("rdblquote".utf8)
          || control.elementsEqual("lquote".utf8) || control.elementsEqual("rquote".utf8)
        {
          text.append(32)
        }
      default: emit(byte)
      }
    }
    text.append(contentsOf: fields)
    return text
  }

  // Read HTML text nodes without loading documents or external resources.
  // Join inline runs and comments, but preserve block and whitespace boundaries.
  private static let blocks: Set<String> = [
    "address", "article", "aside", "blockquote", "br", "dd", "div", "dl", "dt", "fieldset",
    "details", "figure", "figcaption", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
    "header", "hr", "li", "main", "nav", "ol", "p", "pre", "section", "summary", "table",
    "td", "th", "tr", "ul",
  ]
  private static let voidElements: Set<String> = [
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
    "param", "source", "track", "wbr",
  ]
  private static let urlAttributes: Set<String> = [
    "href", "src", "action", "formaction", "cite", "poster", "data", "xlink:href",
  ]

  // Both HTML and CSS exclude vertical tab from ASCII whitespace.
  private static func whitespace(_ c: UInt8) -> Bool {
    c == 32 || c == 9 || c == 10 || c == 12 || c == 13
  }

  // Read only simple inline declarations without rendering a document
  // or following URLs. Later declarations of equal priority win, including
  // a visible display overriding an earlier "none".
  private static func hidesInlineContent(_ style: UnsafeBufferPointer<UInt8>) -> Bool {
    guard style.count >= 12, find(110, in: style) != nil || find(78, in: style) != nil
      || find(92, in: style) != nil else { return false }
    var i = 0
    func comment() -> Bool {
      guard i + 1 < style.count, style[i] == 47, style[i + 1] == 42 else { return false }
      i += 2
      while i + 1 < style.count && !(style[i] == 42 && style[i + 1] == 47) { i += 1 }
      i = min(i + 2, style.count)
      return true
    }
    func token() -> String {
      while i < style.count {
        if whitespace(style[i]) { i += 1 }
        else if !comment() { break }
      }
      guard i < style.count, style[i] != 59 else { return "" }
      let start = i
      if style[i] == 58 || style[i] == 33 {
        i += 1
        return style[start] == 58 ? ":" : "!"
      }
      while i < style.count && (style[i] == 45 || (97...122).contains(style[i] | 32)) { i += 1 }
      guard i - start <= 24 else { return "?" }
      var word = String(decoding: style[start..<i], as: UTF8.self).lowercased()
      guard i < style.count && style[i] == 92 else { return word.isEmpty ? "?" : word }
      // CSS identifiers can escape a letter directly or as up to six
      // hexadecimal digits followed by one optional whitespace character.
      while i < style.count {
        var unit = Int(style[i])
        if unit == 92, i + 1 < style.count {
          i += 1
          if digit(style[i]) == nil {
            unit = Int(style[i])
            i += 1
          } else {
            unit = 0
            let end = min(style.count, i + 6)
            while i < end, let nibble = digit(style[i]) {
              unit = unit * 16 + Int(nibble)
              i += 1
            }
            if i < style.count && whitespace(style[i]) {
              if style[i] == 13 && i + 1 < style.count && style[i + 1] == 10 { i += 1 }
              i += 1
            }
          }
        } else if unit == 45 || (97...122).contains(unit | 32) {
          i += 1
        } else { break }
        guard (unit == 45 || (97...122).contains(unit | 32)), word.utf8.count < 24 else { return "?" }
        word.unicodeScalars.append(UnicodeScalar(unit | 32)!)
      }
      return word.isEmpty ? "?" : word
    }
    var hidden = false, important = false
    while i < style.count {
      if token() == "display", token() == ":" {
        let value = token()
        let priority = token()
        let forced = priority == "!" && token() == "important" && token().isEmpty
        if forced || (!important && priority.isEmpty) {
          switch value {
          case "none", "inline", "block", "inline-block", "flex", "inline-flex", "grid", "inline-grid",
               "contents", "table", "table-cell", "inline-table", "list-item", "flow-root", "inherit",
               "initial", "revert", "unset":
            hidden = value == "none"
            important = forced
          default: break
          }
        }
      }
      // Semicolons in quoted strings, comments or function arguments are data.
      var quote: UInt8?, depth = 0
      while i < style.count {
        if quote == nil && comment() { continue }
        let b = style[i]
        i += 1
        if b == 92 { if i < style.count { i += 1 } }
        else if quote != nil { if b == quote { quote = nil } }
        else if b == 34 || b == 39 { quote = b }
        else if b == 40 { depth += 1 }
        else if b == 41 && depth > 0 { depth -= 1 }
        else if b == 59 && depth == 0 { break }
      }
    }
    return hidden
  }

  private static func projectedHTMLHasKey(_ bytes: UnsafeBufferPointer<UInt8>, allowAdjacent: Bool) -> Bool {
    var text = [UInt8]()
    // Preserve the original projection for screening hidden content too.
    // Lazily build the visible projection only for complete hidden subtrees.
    var visible = [UInt8]()
    var hiddenTag = "", depth = 0, startHidden = 0, resume = 0
    // Repeated inline runs often share the same style. Keep only a range
    // into this immutable source, never the contents of another copy.
    var lastStyle: (range: Range<Int>, hidden: Bool)?
    var i = 0
    func name() -> String {
      let start = i
      while i < bytes.count, !whitespace(bytes[i]), bytes[i] != 61,
            bytes[i] != 47, bytes[i] != 62 { i += 1 }
      guard i - start <= 16 else { return "" }
      return String(decoding: bytes[start..<i], as: UTF8.self).lowercased()
    }
    while let tag = find(60, in: bytes, from: i) {
      text.append(contentsOf: bytes[i..<tag])
      i = tag + 1
      if bytes[i...].starts(with: "!--".utf8) {
        i += 3
        while let end = find(62, in: bytes, from: i) {
          i = end + 1
          if bytes[end - 1] == 45 && bytes[end - 2] == 45 { break }
        }
        continue
      }
      let closing = i < bytes.count && bytes[i] == 47
      if closing { i += 1 }
      guard i < bytes.count, (65...90).contains(bytes[i]) || (97...122).contains(bytes[i]) else {
        text.append(60)
        continue
      }
      // Of the one-letter tags only <p> is a block. Skip allocating a
      // name for simple tags when no hidden ancestor needs to match it.
      if depth == 0 && i + 1 < bytes.count && bytes[i + 1] == 62 {
        if bytes[i] == 80 || bytes[i] == 112 { text.append(32) }
        i += 2
        continue
      }
      let element = name()
      let position = text.count
      if blocks.contains(element) { text.append(32) }
      var hidden = element == "script" || element == "style" || element == "template"
      while i < bytes.count && bytes[i] != 62 {
        if whitespace(bytes[i]) || bytes[i] == 47 { i += 1; continue }
        let attribute = name()
        if attribute == "hidden" { hidden = true }
        while i < bytes.count && whitespace(bytes[i]) { i += 1 }
        guard i < bytes.count, bytes[i] == 61 else { continue }
        i += 1
        while i < bytes.count && whitespace(bytes[i]) { i += 1 }
        guard i < bytes.count else { break }
        let quote = bytes[i] == 34 || bytes[i] == 39 ? bytes[i] : nil
        if quote != nil { i += 1 }
        let start = i
        if let quote { i = find(quote, in: bytes, from: i) ?? bytes.count }
        else { while i < bytes.count && !whitespace(bytes[i]) && bytes[i] != 62 { i += 1 } }
        if !hidden && depth == 0 && attribute == "style" {
          // Entity expansion precedes CSS tokenization, exactly once.
          let raw = UnsafeBufferPointer(rebasing: bytes[start..<i])
          if let lastStyle, lastStyle.range.count == raw.count,
            bytes[lastStyle.range].elementsEqual(raw) {
            hidden = lastStyle.hidden
          } else {
            if let decoded = decode(raw, marker: 38) {
              hidden = decoded.withUnsafeBufferPointer(hidesInlineContent)
            } else { hidden = hidesInlineContent(raw) }
            lastStyle = (start..<i, hidden)
          }
        } else if i - start >= 23 && urlAttributes.contains(attribute) {
          let raw = UnsafeBufferPointer(rebasing: bytes[start..<i])
          // Only URL attributes strip tabs/newlines after entity expansion.
          if let decoded = decode(raw, marker: 38) {
            if decoded.withUnsafeBufferPointer({ urlHasKey($0, allowAdjacent: allowAdjacent) }) { return true }
          } else if urlHasKey(raw, allowAdjacent: allowAdjacent) { return true }
        }
        if quote != nil && i < bytes.count { i += 1 }
      }
      if i < bytes.count { i += 1 }
      if depth > 0 && element == hiddenTag {
        depth += closing ? -1 : 1
        if depth == 0 {
          visible.append(contentsOf: text[resume..<startHidden])
          resume = text.count
        }
      } else if depth == 0 && hidden && !closing && !element.isEmpty && !voidElements.contains(element) {
        hiddenTag = element
        depth = 1
        startHidden = position
      }
    }
    guard i > 0 else { return false }
    text.append(contentsOf: bytes[i...])
    func matches(_ content: UnsafeBufferPointer<UInt8>) -> Bool {
      if let decoded = decode(content, marker: 38) {
        return decoded.withUnsafeBufferPointer { containsKey($0, allowAdjacent: allowAdjacent) }
      }
      return containsKey(content, allowAdjacent: allowAdjacent)
    }
    if text.withUnsafeBufferPointer(matches) { return true }
    guard resume != 0 else { return false }
    visible.append(contentsOf: text[resume...])
    return visible.withUnsafeBufferPointer(matches)
  }

  private static func urlHasKey(_ bytes: UnsafeBufferPointer<UInt8>, allowAdjacent: Bool) -> Bool {
    guard find(9, in: bytes) != nil || find(10, in: bytes) != nil || find(13, in: bytes) != nil
    else { return false }
    return bytes.filter { $0 != 9 && $0 != 10 && $0 != 13 }
      .withUnsafeBufferPointer { containsKey($0, allowAdjacent: allowAdjacent) }
  }

  // Avoid parsing every tag of a large copy for a word such as "mask-free".
  // Use only when no entity, percent or RTF character escape can supply a
  // prefix byte. Keep possible formatting and URL whitespace splits.
  private static func possiblePrefix(_ bytes: UnsafeBufferPointer<UInt8>, rtf: Bool) -> Bool {
    func split(_ b: UInt8) -> Bool {
      if b == 10 || b == 13 || b >= 0xc2 { return true }
      return rtf ? (b == 92 || b == 123 || b == 125) : (b == 60 || b == 9)
    }
    for i in 0...(bytes.count - 23) where bytes[i] == 115 {
      if i > 0 {
        let prev = bytes[i - 1]
        if (65...90).contains(prev) || (97...122).contains(prev) { continue }
      }
      if split(bytes[i + 1]) { return true }
      if bytes[i + 1] == 107, bytes[i + 2] == 45 || split(bytes[i + 2]) { return true }
    }
    return false
  }

  // Folding UTF-16 to bytes can turn 中 (U+4E2D) into "-N". Keep the
  // mixed-encoding projection, except for an isolated ideograph *inside*
  // an otherwise aligned wide token. A BOM or wide tags alone never exempt
  // narrow prefixes, percent escapes, entities or unrelated runs.
  private static func foldedHTMLHasKey(
    _ bytes: UnsafeBufferPointer<UInt8>, little: Bool, matchingPlain: Bool = false
  ) -> Bool {
    func unit(_ i: Int) -> Int {
      let a = Int(bytes[i]), b = Int(bytes[i + 1])
      return little ? a | (b << 8) : (a << 8) | b
    }
    func token(_ value: Int) -> Bool {
      (65...90).contains(value) || (97...122).contains(value) || (48...57).contains(value)
        || value == 95 || value == 45
    }
    var compact = [UInt8]()
    compact.reserveCapacity(bytes.count / 2)
    var body = 0
    var prefix = 0
    var replaced = false
    for i in stride(from: 0, to: bytes.count, by: 2) {
      let value = unit(i)
      if value == 0 { return true }
      if body > 0, (0x4e00...0x9fff).contains(value),
        matchingPlain || (body >= 3 && i + 5 < bytes.count && token(unit(i + 2)) && token(unit(i + 4))) {
        // Suppress only the proven wide prefix. A separator such as 歳
        // can itself supply the bytes "sk" of a second, mixed-width key.
        compact[prefix] = 32
        replaced = true
      }
      if value == 45 && i >= 4 && unit(i - 4) == 115 && unit(i - 2) == 107 {
        prefix = compact.count - 2
        body = 1
      } else if body > 0 && body < 21 && token(value) {
        body += 1
      } else { body = 0 }
      if bytes[i] != 0 { compact.append(bytes[i]) }
      if bytes[i + 1] != 0 { compact.append(bytes[i + 1]) }
    }
    guard replaced else { return true }
    return compact.withUnsafeBufferPointer { projection in
      // Folding can erase word boundaries. Require a complete second
      // credential even when an escape or its prefix spans code units.
      containsKey(projection, format: NSPasteboard.PasteboardType.html.rawValue, allowAdjacent: true)
    }
  }

  private enum FormatScreen { case keep, reject, ambiguous, isolatedIdeograph }

  // Invalid code units elsewhere in a copy must not hide a valid run.
  // Only materialize a repaired view when strict Foundation decoding fails.
  private static func repairedWideText(_ bytes: UnsafeBufferPointer<UInt8>, little: Bool) -> String {
    let units = stride(from: 0, to: bytes.count, by: 2).map { i -> UInt16 in
      let a = UInt16(bytes[i]), b = UInt16(bytes[i + 1])
      return little ? a | (b << 8) : (a << 8) | b
    }
    return String(decoding: units, as: UTF16.self)
  }

  // A NUL can end one word and more NULs can split the next credential.
  // Join all fragments as before. In the second view, preserve a boundary
  // before possible starts, even when a percent escape or entity is split.
  // Use an ignorable scalar so an interior boundary won't truncate the key.
  private static func boundaryKey(
    _ bytes: UnsafeBufferPointer<UInt8>, format: String?, wide: Bool = false
  ) -> Bool {
    if format == nil, find(37, in: bytes) == nil,
      find(45, in: bytes) == nil || find(107, in: bytes) == nil || find(115, in: bytes) == nil { return false }
    let littleHTML = wide && ((bytes[0] == 60 && bytes[1] == 0)
      || (bytes[0] == 0xff && bytes[1] == 0xfe))
    // A wide word such as "mask-…" has padding both immediately before
    // and inside the suffix. Check the entire token, not just the first
    // few pairs. A transition to narrow payload bytes stays ambiguous.
    func paddedWord(_ i: Int) -> Bool {
      guard i >= 2, bytes[i - 2] == 0, i + 5 < bytes.count,
        bytes[i + 2] == 0, bytes[i + 4] == 0 else { return false }
      // All 23 characters, including a possibly escaped prefix, must
      // stay wide. Permit only a single isolated double-byte ideograph.
      let body = i + 6
      guard body + 38 < bytes.count else { return false }
      var isolated = false
      for j in stride(from: body, through: body + 38, by: 2) where bytes[j] != 0 {
        guard !isolated, (0x4e...0x9f).contains(bytes[j]), j + 2 < bytes.count,
          bytes[j + 2] == 0 else { return false }
        isolated = true
      }
      return true
    }
    var projected = [UInt8]()
    var start = 0
    for i in 1..<(bytes.count - 1) where bytes[i] == 0 {
      if bytes[i - 1] <= 32 && bytes[i - 1] != 0 { continue }
      switch bytes[i + 1] {
      case 115, 37, 38, 60, 92: break  // s, percent or rich-text escapes
      default: continue
      }
      if wide && paddedWord(i) { continue }
      // In aligned little-endian markup, a low zero and a high 's'
      // form a single ideograph (猀) before wide text. Preserve the
      // original raw and folded checks; do not add a word break there.
      if littleHTML && i.isMultiple(of: 2) && bytes[i + 1] == 115
        && i + 5 < bytes.count && bytes[i + 3] == 0 && bytes[i + 5] == 0 { continue }
      // A %33 or &#51; after "%7" completes %73. Only an encoded 's'
      // or '%' can itself begin the credential, never these inner digits.
      if bytes[i + 1] == 37, i + 3 < bytes.count,
        let unit = hexByte(bytes[i + 2], bytes[i + 3]), unit != 115 && unit != 37 { continue }
      if bytes[i + 1] == 38, i + 2 < bytes.count {
        var end = i + 2
        if let unit = htmlEntity(bytes, at: &end), unit != 115 && unit != 37 { continue }
      }
      if start == 0 { projected.reserveCapacity(bytes.count) }
      for byte in bytes[start..<i] where byte != 0 { projected.append(byte) }
      projected.append(0xc2)  // U+00AD
      projected.append(0xad)
      start = i + 1
    }
    guard start != 0 else { return false }
    for byte in bytes[start...] where byte != 0 { projected.append(byte) }
    return projected.withUnsafeBufferPointer { containsKey($0, format: format) }
  }

  // A narrow fragment can shift a run even when the BOM, tags and
  // total count all look aligned. Only decode a view with a possible
  // prefix. Require evidence of hidden content for an extra alignment.
  private static func wideViews(
    _ bytes: UnsafeBufferPointer<UInt8>, requireGap: Bool
  ) -> (little: Bool, big: Bool) {
    // A possible prefix starts with an ASCII 's', an entity or a URL
    // escape. URL whitespace, tags, NULs and ignorable characters can
    // separate the prefix. An all-ASCII run needs no shifted projection.
    func afterS(_ unit: Int) -> Bool {
      unit == 107 || unit == 60 || unit == 0 || unit == 9 || unit == 10 || unit == 13 || unit >= 128
    }
    var little = false, big = false, gap = !requireGap
    var i = 0
    while i < bytes.count - 2 {
      let a = Int(bytes[i]), b = Int(bytes[i + 1])
      i += 2
      if a != 0 && b != 0 { gap = true; continue }
      let unit = a | b
      if unit == 0 || unit >= 128 { gap = true; continue }
      guard unit == 37 || unit == 38 || unit == 115 else { continue }
      // As in possiblePrefix, a literal letter immediately before "s"
      // precludes a word boundary; encoded prefixes are checked separately.
      if unit == 115 && i >= 4 {
        let lo = Int(bytes[i - 4]), hi = Int(bytes[i - 3])
        let previous = b == 0 ? lo | (hi << 8) : hi | (lo << 8)
        if (97...122).contains(previous | 32) { continue }
      }
      if b == 0 && !little {
        little = unit != 115 || afterS(Int(bytes[i]) | (Int(bytes[i + 1]) << 8))
      } else if a == 0 && !big {
        big = unit != 115 || afterS(Int(bytes[i + 1]) | (Int(bytes[i]) << 8))
      }
      if little && big && gap { break }
    }
    return (little && gap, big && gap)
  }

  // In raw HTML a NUL inside a style declaration invalidates the token.
  // Joining bytes first could turn an ineffective override into a visible
  // display rule. Only parse narrow markup; ordinary wide tags have a NUL
  // next to '<' and are decoded separately below.
  private static func narrowMarkupHasKey(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
    guard find(61, in: bytes) != nil else { return false }
    for i in 0..<(bytes.count - 1) where bytes[i] == 60 && (97...122).contains(bytes[i + 1] | 32) {
      return projectedHTMLHasKey(bytes, allowAdjacent: false)
    }
    return false
  }

  private static func screenFormat(_ bytes: UnsafeBufferPointer<UInt8>, _ format: String) -> FormatScreen {
    guard bytes.count >= 23 else { return .keep }
    guard find(0, in: bytes) != nil else { return containsKey(bytes, format: format) ? .reject : .keep }
    let html = format == NSPasteboard.PasteboardType.html.rawValue
    // Without entities or URL escapes, HTML needs all three ASCII
    // prefix bytes even when tags, UTF-16 or NULs separate them.
    if html, find(37, in: bytes) == nil, find(38, in: bytes) == nil,
      find(115, in: bytes) == nil || find(107, in: bytes) == nil || find(45, in: bytes) == nil {
      return .keep
    }
    // Removing a NUL can erase a word boundary. Only look for lost
    // boundaries if the joined HTML contains a candidate even without
    // requiring a word boundary. Keep the original check on every hit.
    let compact = bytes.filter { $0 != 0 }
    let possible = !html || compact.withUnsafeBufferPointer {
      containsKey($0, format: format, allowAdjacent: true)
    }
    let folded = possible && compact.withUnsafeBufferPointer { containsKey($0, format: format) }
    // A NUL can delimit a narrow key even when another part of the same
    // document had a folded match.
    if literalKey(bytes) || escapedKey(bytes, rich: true) { return .reject }
    if html && narrowMarkupHasKey(bytes) { return .reject }
    let boundary = possible && !folded && boundaryKey(bytes, format: format, wide: html)
    guard html else { return folded || boundary ? .reject : .keep }
    // A word with ten ideographs can project to 20 ASCII bytes before
    // the document reaches the minimum length of a wide credential.
    if bytes.count < 46 {
      if boundary { return .ambiguous }
      return folded ? .reject : .keep
    }
    // Check decoded text too. U+200B becomes 0B 20 when folded. Check both
    // alignments for leading/trailing bytes, but never grant a plain-text
    // exception based on repaired input.
    var ambiguous = folded
    let odd = bytes.count % 2
    for offset in 0...(folded ? 0 : 1) {
      let tail = (bytes.count - offset) % 2
      let chunk = UnsafeBufferPointer(rebasing: bytes[offset..<(bytes.count - tail)])
      let views = wideViews(chunk, requireGap: offset == 1 && odd == 0)
      for little in [true, false] where little ? views.little : views.big {
        let strict = String(bytes: chunk, encoding: little ? .utf16LittleEndian : .utf16BigEndian)
        var text = strict ?? repairedWideText(chunk, little: little)
        if text.withUTF8({ containsKey($0, format: format) }) {
          // Shifting by a byte can turn the low byte of 乳 into "s".
          // A literal match alone is already covered by the folded view.
          if offset == 0 || text.unicodeScalars.contains(where: {
            $0.value == 0 || $0.properties.isDefaultIgnorableCodePoint
          }) { return .reject }
        }
        if ambiguous, offset == 0, odd == 0, strict != nil,
          text.drop(while: { $0.isWhitespace || $0 == "\u{feff}" }).first == "<" {
          ambiguous = foldedHTMLHasKey(bytes, little: little)
        }
      }
    }
    // A synthetic break inside a word such as "task-中华..." can put
    // its suffix at a token boundary. Never retain that HTML. Only the
    // independent byte-matching plain copy may survive the new projection.
    if boundary { return .ambiguous }
    guard folded else { return .keep }
    return ambiguous ? .ambiguous : .isolatedIdeograph
  }

  private static func containsKey(
    _ bytes: UnsafeBufferPointer<UInt8>, format: String? = nil, allowAdjacent: Bool = false
  ) -> Bool {
    guard bytes.count >= 23 else { return false }
    if find(0, in: bytes) != nil {
      if bytes.filter({ $0 != 0 }).withUnsafeBufferPointer({
        containsKey($0, format: format, allowAdjacent: allowAdjacent)
      }) || boundaryKey(bytes, format: format) { return true }
      // A decoded wide document can contain an actual NUL as well.
      // Read its style attributes before folding the text between tags.
      if format == NSPasteboard.PasteboardType.html.rawValue && narrowMarkupHasKey(bytes) { return true }
    }
    let rtf = format == NSPasteboard.PasteboardType.rtf.rawValue
    if format != nil && !allowAdjacent {
      // Avoid projecting multi-megabyte copies with no possible prefix.
      // A nonliteral character must come from %, &, RTF hex or RTF Unicode.
      let escaped = find(37, in: bytes) != nil || find(38, in: bytes) != nil
        || (rtf && (find(39, in: bytes) != nil || find(117, in: bytes) != nil))
      if !escaped && (find(45, in: bytes) == nil || find(115, in: bytes) == nil
                      || find(107, in: bytes) == nil || !possiblePrefix(bytes, rtf: rtf)) { return false }
    }
    if literalKey(bytes, allowAdjacent: allowAdjacent) { return true }
    if format != nil {
      if rtf {
        if joinedRTF(bytes).withUnsafeBufferPointer({ containsKey($0) }) { return true }
      } else if projectedHTMLHasKey(bytes, allowAdjacent: allowAdjacent) { return true }
    }
    return escapedKey(bytes, rich: format != nil, allowAdjacent: allowAdjacent)
  }

  private static func escapedKey(
    _ bytes: UnsafeBufferPointer<UInt8>, rich: Bool, allowAdjacent: Bool = false
  ) -> Bool {
    // Also inspect raw attributes and up to two layers of percent encoding.
    var decoded: [UInt8]?
    let percent = UInt8(ascii: "%")
    let markers = rich ? [UInt8(ascii: "&"), percent, percent] : [percent, percent]
    for marker in markers {
      let next: [UInt8]?
      if let decoded {
        next = decoded.withUnsafeBufferPointer { decode($0, marker: marker) }
      } else {
        next = decode(bytes, marker: marker)
      }
      guard let next else {
        if marker == percent { break }
        continue
      }
      if next.withUnsafeBufferPointer({ literalKey($0, allowAdjacent: allowAdjacent) }) { return true }
      decoded = next
    }
    return false
  }
}

enum ClipSuggestion: Equatable {
  case web(URL), mail(URL), path(String), color(Int, Int, Int), json, code
  var title: String {
    switch self {
    case .web: return "打开网页"
    case .mail: return "撰写邮件"
    case .path: return "在访达中显示"
    case .color: return "复制 RGB"
    case .json: return "复制格式化 JSON"
    case .code: return "复制 Markdown 代码块"
    }
  }
  var category: String {
    switch self {
    case .web: return "网址"
    case .mail: return "邮箱"
    case .path: return "文件路径"
    case .color: return "颜色"
    case .json: return "JSON"
    case .code: return "代码"
    }
  }
  // Only match indentation within a line. Consuming newlines here rescans the
  // rest of a blank block at every line start during polling and restore.
  private static let codeMatcher = try? NSRegularExpression(
    pattern: #"(?m)^\h*(?:func |def |class |function |import |#include |(?:const|let|var) [\w$]+\s*[:=]|public (?:class|static)|select .+ from )"#,
    options: .caseInsensitive)

  static func classify(_ raw: String) -> Self? {
    guard raw.utf8.count <= 65_536 else { return nil }
    let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
    if text.hasPrefix("#"), [4,7].contains(text.count) {
      let hex = String(text.dropFirst())
      let full = hex.count == 3 ? hex.map { "\($0)\($0)" }.joined() : hex
      if full.allSatisfy({ $0.isHexDigit }), let n = Int(full,radix:16) {
        return .color(n >> 16, (n >> 8) & 255, n & 255)
      }
    }
    let safeTarget = !raw.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint }
    if safeTarget, let url = webURL(text) { return .web(url) }
    let explicitMail = text.lowercased().hasPrefix("mailto:")
    let mailbox = explicitMail ? String(text.dropFirst(7)) : text
    if safeTarget, mailbox.utf8.count <= 254, mailbox.contains("@"),
      mailbox.range(of: #"^[a-zA-Z0-9._%+\-]+@[a-zA-Z0-9.\-]+\.[a-zA-Z]{2,}$"#,options:.regularExpression) != nil,
      let url = URL(string:"mailto:"+mailbox, encodingInvalidCharacters: false) { return .mail(url) }
    if safeTarget, let path = localPath(text) { return .path(path) }
    if text.hasPrefix("{") || text.hasPrefix("["),
      (try? JSONSerialization.jsonObject(with:Data(text.utf8))) != nil { return .json }
    if text.hasPrefix("#!/") || codeMatcher?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
      return .code
    }
    return nil
  }
  // Normalize only the action target, never the stored clipboard bytes. No DNS
  // lookup, disk access or URL launch occurs while classifying history.
  private static func webURL(_ text: String) -> URL? {
    guard text.utf8.count < 8192, !text.isEmpty,
      !text.unicodeScalars.contains(where: {
        $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint
          || $0.value < 32 || $0.value == 127 || $0 == "\\"
      }), text.range(of: #"%(?![0-9A-Fa-f]{2})"#, options: .regularExpression) == nil
    else { return nil }
    let lower = text.lowercased()
    let explicit = ["http://", "https://", "ftp://"].contains { lower.hasPrefix($0) }
    let target: String
    if explicit { target = text }
    else {
      // Bare hosts need a strong domain signal. Do not turn ordinary filenames,
      // code identifiers, email addresses or relative routes into browser actions.
      guard !text.contains("://"), !text.contains("@"),
        let host = text.split(whereSeparator: { "/?#:".contains($0) }).first,
        text.first != "/", text.first != ".", text.first != "#",
        host.range(of: #"^(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$"#,
                   options: .regularExpression) != nil
      else { return nil }
      let suffix = host.split(separator: ".").last?.lowercased() ?? ""
      // A finite common suffix set is intentional: arbitrary extension-like
      // strings must not acquire a network action. www is a positive signal.
      let common = ["com", "org", "net", "edu", "gov", "cn", "uk", "de", "jp", "hk", "io", "ai", "dev", "co", "info", "me", "tech", "xyz", "online", "site"]
      guard host.lowercased().hasPrefix("www.") || common.contains(suffix) else { return nil }
      target = "https://" + text
    }
    // Foundation encodes international host/path characters; the strict checks
    // above prevent it from quietly repairing invalid whitespace or credentials.
    guard let url = URL(string: target), let scheme = url.scheme?.lowercased(),
      ["http", "https", "ftp"].contains(scheme), let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil,
      url.port.map({ (1...65535).contains($0) }) ?? true,
      !host.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint || $0.value < 33 || $0.value == 127 }),
      !host.contains("%"), validHost(host)
    else { return nil }
    return url
  }

  private static func validHost(_ host: String) -> Bool {
    if host.contains(":") {
      var address = in6_addr()
      return host.withCString { inet_pton(AF_INET6, $0, &address) == 1 }
    }
    let name = host.hasSuffix(".") ? String(host.dropLast()) : host
    guard !name.isEmpty, name.utf8.count <= 253 else { return false }
    let labels = name.split(separator: ".", omittingEmptySubsequences: false)
    if labels.count == 4, labels.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) {
      var address = in_addr()
      return name.withCString { inet_pton(AF_INET, $0, &address) == 1 }
    }
    func alphaNumeric(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) }
    return labels.allSatisfy { label in
      let bytes = label.utf8
      guard bytes.count <= 63, let first = bytes.first, let last = bytes.last,
        alphaNumeric(first), alphaNumeric(last) else { return false }
      return bytes.allSatisfy { alphaNumeric($0) || $0 == 45 }
    }
  }

  private static func localPath(_ text: String) -> String? {
    guard text.utf8.count <= 4096, !text.isEmpty,
      !text.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || $0.properties.isDefaultIgnorableCodePoint })
    else { return nil }
    var path = text
    var quoted = false
    if let first = path.first, first == "\"" || first == "'", path.last == first, path.count > 2 {
      path = String(path.dropFirst().dropLast())
      quoted = true
    }
    if path.lowercased().hasPrefix("file:") {
      return PasteboardFiles.localURL(path)?.path
    }
    if path.hasPrefix("~/") { return path }
    guard path.hasPrefix("/"), !path.hasPrefix("//") else { return nil }
    if path == "/" { return path }
    // Distinguish explicit macOS filesystem roots from ambiguous routes such
    // as /api/v1/users or regex literals. Existence is checked on invocation,
    // not while polling a pasteboard (which may name a network volume).
    let roots: Set<String> = ["Users", "Volumes", "Applications", "System", "Library", "private", "tmp", "var", "etc", "usr", "bin", "sbin", "opt", "dev", "cores", "home", "mnt"]
    guard let root = path.split(separator: "/").first, roots.contains(String(root)) else { return nil }
    // Unquoted executable plus arguments is command text, not a filename.
    if !quoted, path.contains(" "), ["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/"].contains(where: { path.hasPrefix($0) }) { return nil }
    return path
  }

  // A single source for the card, search and restored history. Suspicious
  // obfuscated address prefixes retain their existing review-only link label;
  // malformed plain URLs and multi-line text have no automatic open action.
  static func details(_ value: String, url: String?) -> (kind: ClipKind, title: String, detail: String, searchable: String, suggestion: Self?) {
    let address = url ?? value
    let tip = classify(address)
    let trimmed = address.utf8.count <= 8192 ? address.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    let explicit = ["http://", "https://", "ftp://", "mailto:"].contains { trimmed.lowercased().hasPrefix($0) }
    let suspicious = ClipPayload.hasAddressPrefix(address) && (!explicit || (address.utf8.count <= 8192 && address.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint }))
    var kind: ClipKind = .text
    var host: String?
    if case .web(let target) = tip { kind = .link; host = target.host }
    else if case .mail = tip, trimmed.lowercased().hasPrefix("mailto:") { kind = .link }
    else if suspicious { kind = .link }
    let display = url == nil || kind == .text && tip == nil ? value : address
    return (kind, String(display.prefix(200)), kind == .link ? (host ?? "链接") : "\(value.count) 个字符", value == address ? value : value + "\n" + address, tip)
  }

  @MainActor func openTarget() -> Bool? {
    switch self {
    case .web(let url), .mail(let url): return NSWorkspace.shared.open(url)
    case .path(let path):
      let local = (path as NSString).expandingTildeInPath
      guard FileManager.default.fileExists(atPath:local) else { return false }
      NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:local)])
      return true
    default: return nil
    }
  }

  func output(_ original: String) -> String? {
    switch self {
    case .web, .mail, .path: return nil
    case let .color(r,g,b): return "rgb(\(r), \(g), \(b))"
    case .json:
      guard let object = try? JSONSerialization.jsonObject(with:Data(original.utf8)),
        let data = try? JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else { return nil }
      return String(decoding:data,as:UTF8.self)
    case .code:
      let fence = String(repeating:"\u{60}",count:max(3,(original.split(whereSeparator:{ $0 != "\u{60}" }).map(\.count).max() ?? 0)+1))
      return fence+"\n"+original+"\n"+fence
    }
  }
}

struct ClipItem: Identifiable {
  fileprivate(set) var id = UUID()
  let kind: ClipKind
  fileprivate(set) var title: String
  fileprivate(set) var detail: String
  let searchable: String
  // A repeat copy reuses the card ID but may come from a different app.
  // Pinning and thumbnail updates preserve this revision.
  fileprivate(set) var searchRevision = UUID()
  fileprivate(set) var date = Date()
  // Reusing a card changes its position, never its copy time or expiry.
  fileprivate(set) var recency: UInt64 = 0
  fileprivate(set) var pinned = false
  fileprivate(set) var thumbnail: NSImage?
  fileprivate var thumbnailIsFullSize = false
  fileprivate(set) var isImagePreview = false
  fileprivate(set) var isPreviewPending = false
  var canPreview: Bool {
    if isImagePreview { return thumbnail != nil }
    if kind == .files { return !isPreviewPending && !filePreviewUnavailable }
    return kind == .text || kind == .link
  }
  fileprivate(set) var filePreviewUnavailable = false
  var needsThumbnail: Bool { isPreviewPending }
  var hasImageCard: Bool { isImagePreview || isPreviewPending || kind == .image }
  fileprivate(set) var previewFile: ClipImages.FileSource?
  fileprivate(set) var sourceIcon: NSImage? = nil
  fileprivate(set) var sourceName: String?
  fileprivate(set) var sourceBundleID: String?
  let payload: ClipPayload
  let byteCount: Int
  var suggestion: ClipSuggestion? = nil

  // A Finder image is still a file when pasted. Links and text share the
  // same writer, even though the strip renders them as different card types.
  static func canMerge(_ items: [Self]) -> Bool {
    guard let first = items.first else { return false }
    return items.dropFirst().allSatisfy { item in
      switch (first.payload, item.payload) {
      case (.text, .text), (.files, .files), (.image, .image): true
      default: false
      }
    }
  }

  // Undo needs the original copy identity, never an extra cache of decoded images.
  var undoSnapshot: Self {
    guard isImagePreview, thumbnail != nil else { return self }
    var item = self
    item.thumbnail = nil
    item.thumbnailIsFullSize = false
    item.isPreviewPending = true
    return item
  }

  var isLongImagePreview: Bool {
    guard let size = thumbnail?.size, size.width > 0 else { return false }
    return size.height / size.width >= 2.5
  }

  @MainActor
  func enlargedImage() async -> NSImage? {
    guard !Task.isCancelled else { return nil }
    // A small image is already decoded at its full resolution. Reopening the
    // file here can show a different image if the original was replaced.
    if thumbnailIsFullSize, let thumbnail { return thumbnail }
    // The displayed thumbnail remains a safe fallback when the source was
    // replaced or a different image is now first in a mixed file selection.
    if case .files = payload, previewFile == nil { return nil }
    guard let result = await ClipImages.shared.load(payload, maxPixel: isLongImagePreview ? 32_000 : 1_600, original: previewFile),
      !Task.isCancelled
    else { return nil }
    return NSImage(cgImage: result.image, size: .zero)
  }

  // Copying the same paths again reuses the card ID. A menu must stay
  // attached to the copy it displayed, including across thumbnail updates.
  func isSameCopy(as other: Self) -> Bool {
    id == other.id && searchRevision == other.searchRevision
  }

  // Exact bytes, not Unicode-normalized equality. Native UTF-8 storage
  // lets the platform compare long shared prefixes without per-byte iteration.
  // Bridged/noncontiguous strings retain the original iterator fallback.
  static func sameUTF8(_ a: String, _ b: String) -> Bool {
    guard a.utf8.count == b.utf8.count else { return false }
    return a.utf8.withContiguousStorageIfAvailable { left in
      b.utf8.withContiguousStorageIfAvailable { right in
        guard !left.isEmpty else { return true }
        guard let lhs = left.baseAddress, let rhs = right.baseAddress else { return false }
        if lhs == rhs { return true }
        // Long copies often share a template with a different suffix. Reject
        // those before paging through the prefix, but compare every byte on a hit.
        if left.count >= 256 {
          let prefix = left.count - 64
          guard memcmp(lhs + prefix, rhs + prefix, 64) == 0 else { return false }
          return memcmp(lhs, rhs, prefix) == 0
        }
        return memcmp(lhs, rhs, left.count) == 0
      } ?? a.utf8.elementsEqual(b.utf8)
    } ?? a.utf8.elementsEqual(b.utf8)
  }

  func matches(_ other: Self) -> Bool {
    if case .text(let a, let url, _) = payload,
      case .text(let b, let otherURL, _) = other.payload
    {
      return Self.sameUTF8(a, b)
        && (url == nil && otherURL == nil || Self.sameUTF8(url ?? a, otherURL ?? b))
    }
    return byteCount == other.byteCount && payload == other.payload
  }

  // Resolve IDs from the current history snapshot without silently dropping
  // expired items or changing the user's selection order.
  static func ordered(_ ids: [UUID], in items: [Self]) -> [Self]? {
    guard let first = ids.first else { return nil }
    if ids.count == 1 {
      return items.first { $0.id == first }.map { [$0] }
    }
    let indices = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) })
    var selection: [Self] = []
    selection.reserveCapacity(ids.count)
    for id in ids {
      guard let index = indices[id] else { return nil }
      selection.append(items[index])
    }
    return selection
  }
}

// Decode one preview at a time on a background executor, sharing no full-size
// image cache between the strip and the on-demand preview window.
actor ClipImages {
  static let shared = ClipImages()
  private static let extensions: Set<String> = [
    "png", "apng", "jpg", "jpeg", "jpe", "heic", "heif", "webp", "tif", "tiff", "gif",
    "bmp", "avif", "jp2", "jxl", "dng", "ico",
  ]

  // Bind both enlarged previews and post-cleanup rebuilds to the decoded
  // file, not just its name. This marker stays in memory, outside ClipRecord.
  final class FileSource: Sendable {
    let url: URL
    private let device: dev_t
    let inode: ino_t
    let changed: timespec
    private let size: off_t
    private let created, modified: timespec

    init(_ url: URL, _ info: stat) {
      self.url = url
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      created = info.st_birthtimespec
      changed = info.st_ctimespec
      modified = info.st_mtimespec
    }

    fileprivate func sameNode(_ info: stat) -> Bool {
      device == info.st_dev && inode == info.st_ino
        && created.tv_sec == info.st_birthtimespec.tv_sec && created.tv_nsec == info.st_birthtimespec.tv_nsec
    }

    // Only an already observed, incomplete file can grow after the copy.
    fileprivate func grew(_ info: stat) -> Bool { sameNode(info) && size < info.st_size }

    func matches(_ info: stat) -> Bool {
      sameNode(info) && size == info.st_size
        && changed.tv_sec == info.st_ctimespec.tv_sec && changed.tv_nsec == info.st_ctimespec.tv_nsec
        && modified.tv_sec == info.st_mtimespec.tv_sec && modified.tv_nsec == info.st_mtimespec.tv_nsec
    }
  }

  struct Preview {
    let image: CGImage
    let dimensions: String
    let format: String
    let isFullSize: Bool
    var file: FileSource?
    var wasMissing = false
  }

  nonisolated static func candidate(_ url: URL) -> Bool {
    url.isFileURL && !url.hasDirectoryPath
      && ["", "localhost"].contains(url.host?.lowercased() ?? "")
      && extensions.contains(url.pathExtension.lowercased())
  }

  private struct Candidate {
    let url: URL
    let incomplete: FileSource?
    var creation: PendingCreation?
  }

  // Finder may advertise a path before it exists. Only allow a newly born
  // file after we actually observed ENOENT in the unchanged original parent.
  // Moving an older file or replacing the directory cannot satisfy this.
  private struct PendingCreation {
    let parent: FileSource
    let observed: UInt64

    init?(_ path: String, since date: Date) {
      let directory = (path as NSString).deletingLastPathComponent
      var folder = stat(), check = stat()
      guard fstatat(AT_FDCWD, directory, &folder, AT_SYMLINK_NOFOLLOW_ANY) == 0,
        folder.st_mode & S_IFMT == S_IFDIR, folder.st_flags & UInt32(SF_DATALESS) == 0,
        ClipImages.unchangedSinceCopy(directory, file: folder, date: date) else { return nil }
      observed = clock_gettime_nsec_np(CLOCK_REALTIME)
      guard fstatat(AT_FDCWD, path, &check, AT_SYMLINK_NOFOLLOW_ANY) != 0, errno == ENOENT else { return nil }
      parent = FileSource(URL(filePath: directory, directoryHint: .isDirectory), folder)
    }

    func permits(_ file: stat) -> Bool {
      let born = file.st_birthtimespec
      let seconds = Int(observed / 1_000_000_000)
      let nanos = Int(observed % 1_000_000_000)
      var folder = stat()
      return (born.tv_sec > seconds || (born.tv_sec == seconds && born.tv_nsec >= nanos))
        && fstatat(AT_FDCWD, parent.url.path, &folder, AT_SYMLINK_NOFOLLOW_ANY) == 0
        && parent.sameNode(folder)
    }
  }

  // ImageIO can return a complete status and a thumbnail for just the
  // first half of a PNG or JPEG. Check only for a missing terminator. A
  // backwards search also accepts trailing data and multi-image files.
  private static let pngEnd = Data([0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82])
  private static let jpegEnd = Data([0xff, 0xd9])
  private static func missingEnd(_ bytes: Data) -> Bool {
    if bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) {
      return bytes.range(of: pngEnd, options: .backwards) == nil
    }
    return bytes.starts(with: [0xff, 0xd8, 0xff]) && bytes.range(of: jpegEnd, options: .backwards) == nil
  }

  func load(_ payload: ClipPayload, maxPixel: Int, original: FileSource? = nil,
            copiedAt: Date? = nil, freshCopy: Bool = false) async -> Preview? {
    guard !Task.isCancelled else { return nil }
    switch payload {
    case .image(let bytes, _):
      return autoreleasepool { render(bytes, maxPixel: maxPixel) }
    case .files(let files):
      // Even a new copy can be queued behind another decode. Check the
      // copy time before trusting any candidate, including the first one.
      // Rebuilds only use the bound file or the first unbound candidate.
      let fresh = freshCopy && original == nil && copiedAt != nil
      let sources = original.map { [$0.url] } ?? files
      var candidates: [Candidate] = sources.lazy.filter(Self.candidate).prefix(fresh ? 16 : 1)
        .map { Candidate(url: $0, incomplete: nil) }
      // An advertised file URL may precede a writable file's first complete bytes.
      // Sleep outside the file scope so other cards can decode in the meantime.
      for delay in [0, 80, 180, 360, 700] {
        guard !candidates.isEmpty, !Task.isCancelled else { return nil }
        if delay > 0 {
          do { try await Task.sleep(for: .milliseconds(delay)) } catch { return nil }
        }
        guard let excluded = Self.remoteMounts() else { continue }
        var waiting: [Candidate] = []
        for candidate in candidates {
          guard !Task.isCancelled else { return nil }
          // Drain temporary file buffers and ImageIO objects before the next
          // candidate, including when a large selection has invalid images.
          let preview: Preview? = autoreleasepool {
            switch Self.localData(candidate, excluding: excluded, original: original, copiedAt: copiedAt) {
            case .skip: break
            case .waiting: waiting.append(candidate)
            case .missing(let observed):
              waiting.append(Candidate(url: candidate.url, incomplete: nil, creation: observed))
            case .bytes(let data, let file):
              let incomplete = data.isEmpty || (fresh && Self.missingEnd(data))
              if !incomplete, var result = render(data, maxPixel: maxPixel) {
                result.file = file
                result.wasMissing = candidate.creation != nil
                return result
              }
              if fresh && !Task.isCancelled && (incomplete || data.count < 512
                || CGImageSourceCreateWithData(data as CFData, nil)
                  .map({ CGImageSourceGetStatus($0) == .statusIncomplete }) == true)
              {
                waiting.append(Candidate(url: candidate.url, incomplete: file, creation: candidate.creation))
              }
            }
            return nil
          }
          if let preview { return preview }
        }
        // Only a fresh Finder copy needs to wait for the writer to finish.
        guard fresh else { return nil }
        candidates = waiting
      }
      return nil
    case .text: return nil
    }
  }

  private func render(_ bytes: Data, maxPixel: Int) -> Preview? {
    let metadata = [kCGImageSourceShouldCache: false] as CFDictionary
    guard !Task.isCancelled, let source = CGImageSourceCreateWithData(bytes as CFData, metadata),
      let type = CGImageSourceGetType(source) as String?, let uti = UTType(type),
      uti.conforms(to: .image), let ext = uti.preferredFilenameExtension,
      Self.extensions.contains(ext.lowercased()),
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, metadata) as? [CFString: Any],
      let w = props[kCGImagePropertyPixelWidth] as? Int,
      let h = props[kCGImagePropertyPixelHeight] as? Int,
      w > 0, h > 0, w <= 100_000_000 / h, !Task.isCancelled
    else { return nil }
    // Explicit long-image preview only; retain the small thumbnail and
    // ordinary preview limits. Stay within the long-capture pixel ceiling.
    let rotated = (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
    let tall = rotated ? Double(w) >= Double(h) * 2.5 : Double(h) >= Double(w) * 2.5
    let limit = maxPixel > 1_600 && (!tall || w > 50_000_000 / h) ? 1_600 : maxPixel
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: limit,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      !Task.isCancelled
    else { return nil }
    return Preview(
      image: image, dimensions: rotated ? "\(h) × \(w)" : "\(w) × \(h)",
      format: ext == "jpg" ? "JPEG" : ext.uppercased(),
      isFullSize: image.width == (rotated ? h : w) && image.height == (rotated ? w : h))
  }

  // Consult the cached mount table before doing any I/O on a copied path.
  private static func remoteMounts() -> [String]? {
    var mounts: UnsafeMutablePointer<statfs>?
    let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
    guard count > 0, let mounts else { return nil }
    defer { free(mounts) }
    return UnsafeBufferPointer(start: mounts, count: Int(count)).compactMap { volume in
      guard volume.f_flags & UInt32(MNT_LOCAL | MNT_AUTOMOUNTED) != UInt32(MNT_LOCAL)
      else { return nil }
      return withUnsafeBytes(of: volume.f_mntonname) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self).lowercased() + "/"
      }
    }
  }

  private enum FileRead {
    case bytes(Data, FileSource)
    case missing(PendingCreation)
    case waiting, skip
    static func failure(_ code: Int32) -> Self {
      switch code {
      case ENOENT, EINTR, EBUSY, EAGAIN, EACCES, EPERM, ESTALE: return .waiting
      default: return .skip
      }
    }
  }

  private static func withLocalPath<T>(_ url: URL, excluding mounts: [String],
                                       _ action: (String) -> T?) -> T? {
    guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? "") else { return nil }
    var path = url.path
    if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { path = "/private" + path }
    guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("//"),
      !path.contains("/../"), !path.contains("/./"),
      !mounts.contains(where: path.lowercased().hasPrefix)
    else { return nil }
    // Keep the no-download policy thread-local and synchronous. No suspension
    // may occur until the previous value has been restored.
    let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
    let old = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
    guard old >= 0,
      setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
    else { return nil }
    defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, old) }
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    return action(path)
  }

  // Before a first decode, there is no inode to match. Moving an existing
  // directory over a copied path leaves the image's timestamps untouched.
  // The moved directory and its parent both change, even after a subsequent
  // sibling write makes the directory's ctime and mtime equal again.
  private static func unchangedSinceCopy(_ path: String, file: stat, date: Date) -> Bool {
    let deadline = date.timeIntervalSince1970
    func newer(_ time: timespec) -> Bool {
      Double(time.tv_sec) + Double(time.tv_nsec) / 1e9 > deadline
    }
    guard !newer(file.st_ctimespec) else { return false }
    var directory = (path as NSString).deletingLastPathComponent
    var changedChild = false
    while !directory.isEmpty {
      var info = stat()
      guard !Task.isCancelled, fstatat(AT_FDCWD, directory, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
        info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
      let changed = newer(info.st_ctimespec)
      if changed && changedChild { return false }
      if directory == "/" { return true }
      changedChild = changed
      directory = (directory as NSString).deletingLastPathComponent
    }
    return false
  }

  // Share one cached mount list per batch, not one per image. Keep the
  // scope and the no-download policy active until the caller finishes opening
  // and checking the file, including previously bound thumbnails.
  struct LocalBatch {
    private let excluded = ClipImages.remoteMounts()

    func localFile<T>(_ url: URL, _ read: (String, stat) -> T?) -> T? {
      guard !Task.isCancelled, let excluded else { return nil }
      return ClipImages.withLocalPath(url, excluding: excluded) { path -> T? in
        var file = stat()
        guard fstatat(AT_FDCWD, path, &file, AT_SYMLINK_NOFOLLOW_ANY) == 0,
          file.st_mode & S_IFMT == S_IFREG, file.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        return read(path, file)
      } ?? nil
    }

    func check<T>(_ url: URL, since date: Date, matching original: FileSource?,
                  _ read: (String, FileSource) -> T?) -> T? {
      localFile(url) { path, file in
        if let original {
          guard original.url == url, original.matches(file) else { return nil }
          return read(path, original)
        }
        guard ClipImages.unchangedSinceCopy(path, file: file, date: date) else { return nil }
        return read(path, FileSource(url, file))
      }
    }
  }

  private static func localData(_ candidate: Candidate, excluding mounts: [String], original: FileSource?,
                                copiedAt: Date?) -> FileRead {
    withLocalPath(candidate.url, excluding: mounts) { path in
      readFile(candidate, path: path, original: original, copiedAt: copiedAt)
    } ?? .skip
  }

  private static func readFile(_ candidate: Candidate, path: String, original: FileSource?, copiedAt: Date?) -> FileRead {
    var metadata = stat()
    guard fstatat(AT_FDCWD, path, &metadata, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
      let code = errno
      if code == ENOENT, original == nil, candidate.incomplete == nil, candidate.creation == nil,
        let copiedAt, let observed = PendingCreation(path, since: copiedAt) { return .missing(observed) }
      return .failure(code)
    }
    guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_flags & UInt32(SF_DATALESS) == 0,
      metadata.st_size <= 64 * 1_048_576, !Task.isCancelled
    else { return .skip }
    if let creation = candidate.creation, !creation.permits(metadata) { return .skip }
    if let original {
      guard original.matches(metadata) else { return .skip }
    } else if let incomplete = candidate.incomplete {
      if incomplete.matches(metadata) { return .waiting }
      guard incomplete.grew(metadata) else { return .skip }
    } else if candidate.creation == nil, let copiedAt, !unchangedSinceCopy(path, file: metadata, date: copiedAt) {
      return .skip
    }
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return .failure(errno) }
    defer { close(fd) }
    var volume = statfs()
    var opened = stat()
    guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
      fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
      opened.st_flags & UInt32(SF_DATALESS) == 0, !Task.isCancelled
    else { return .skip }
    let source = original ?? FileSource(candidate.url, metadata)
    guard source.matches(opened) else { return .waiting }
    guard opened.st_size > 0 else { return .bytes(Data(), source) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard let bytes = try? file.read(upToCount: Int(opened.st_size)),
      bytes.count == opened.st_size, fstat(fd, &opened) == 0, source.matches(opened),
      fstatat(AT_FDCWD, path, &metadata, AT_SYMLINK_NOFOLLOW_ANY) == 0, source.matches(metadata)
    else { return .waiting }
    return .bytes(bytes, source)
  }
}

// Cards own their icons. Sharing weakly lets the last card (including undo)
// release its pixels without a separate invalidation path.
@MainActor
final class ClipSourceIcons {
  private let icons = NSMapTable<NSString, NSImage>.strongToWeakObjects()

  func restoredIcon(for id: String) -> NSImage? {
    // Only look up an application by bundle ID. Never use saved text as a path.
    guard !id.isEmpty, id.utf8.count < 256, !id.contains("/"), !id.contains("\0") else { return nil }
    return icon(for: id) {
      guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
        url.isFileURL else { return nil }
      return NSWorkspace.shared.icon(forFile: url.path)
    }
  }

  func icon(for bundleID: String?, load: () -> NSImage?) -> NSImage? {
    let key = bundleID.flatMap { $0.isEmpty ? nil : $0 as NSString }
    if let key, let cached = icons.object(forKey: key) { return cached }
    // Retain only a 64-point, 2x bitmap, independent of the application and its full icon.
    var frame = CGRect(x: 0, y: 0, width: 96, height: 96)
    guard let icon = load()?.cgImage(forProposedRect: &frame, context: nil, hints: nil),
      let context = CGContext(
        data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(icon, in: CGRect(x: 0, y: 0, width: 128, height: 128))
    guard let bitmap = context.makeImage() else { return nil }
    let image = NSImage(cgImage: bitmap, size: NSSize(width: 64, height: 64))
    if let key { icons.setObject(image, forKey: key) }
    return image
  }
}

@MainActor
final class ClipHistory: ObservableObject {
  @Published private(set) var items: [ClipItem] = []
  var capacity = 50 {
    didSet {
      let excess = items.count - capacity
      if excess > 0 { remove(Set(items.reversed().filter { !$0.pinned }.prefix(excess).map(\.id))) }
    }
  }
  func reorderPinned(_ source: UUID, before target: UUID) -> Bool {
    guard source != target, let from = items.firstIndex(where: { $0.id == source && $0.pinned }),
      let to = items.firstIndex(where: { $0.id == target && $0.pinned }) else { return false }
    var next = items
    let moved = next.remove(at: from)
    next.insert(moved, at: to)
    let ranks = next.prefix(while: \.pinned).map(\.recency).sorted(by: >)
    for i in ranks.indices { next[i].recency = ranks[i] }
    items = next
    return true
  }
  let board: NSPasteboard
  private var generation: Int
  // Only a receipt for an already accepted copy, never a second payload.
  private var observed: (revision: UUID, count: Int, types: [NSPasteboard.PasteboardType])?
  private var recency: UInt64 = 0
  private var pendingRead: Task<Void, Never>?
  private var pendingScreening: Task<Void, Never>?
  // A lazy provider can re-enter ignoreCurrent() without changing ownership,
  // including on the first synchronous read before a task handle exists.
  private var readRevision: UInt64 = 0
  var isScreening: Bool { pendingScreening != nil }
  @Published private(set) var pendingChange: Int?
  private var followOpeningCopy = false
  private let sharedBoard: Bool
  nonisolated private static let propagationMilliseconds = 16
  private var previews: [UUID: Task<Void, Never>] = [:]
  private let sourceIcons = ClipSourceIcons()
  private var deferRestoredPreviews = false
  private static let mib = 1_048_576
  static let byteLimit = 96 * mib
  nonisolated private static let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")

  // A named board may also be shared with another process. The system
  // clipboard always has external writers, irrespective of the caller.
  init(board: NSPasteboard = .general, shared: Bool = false) {
    self.board = board
    sharedBoard = shared || board.name == .general
    generation = board.changeCount
  }

  var excludedApps: Set<String> = [] {
    didSet { ignoreCurrent() }
  }

  // The cleanup timer may not have fired since the Mac woke up. Pausing
  // collection must not extend the lifetime of previous copies.
  func prepareForDisplay(recording: Bool, lifetime: Int, now: Date = Date()) {
    expire(after: lifetime, now: now)
    guard recording else { ignoreCurrent(); return }
    poll()
    followOpeningCopy = pendingChange != nil
  }

  func expire(after seconds: Int, now: Date = Date(), unpinning id: UUID? = nil) {
    guard seconds > 0 else { return }
    expire(before: now.addingTimeInterval(-Double(seconds)), unpinning: id)
  }

  func expire(before cutoff: Date, unpinning id: UUID? = nil) {
    let expired = items.filter { (!$0.pinned || $0.id == id) && $0.date <= cutoff }
    remove(Set(expired.map(\.id)))
  }

  private func excluded(_ identifier: String) -> Bool {
    Self.isSensitive(identifier) || excludedApps.contains(identifier.lowercased())
  }

  func ignoreCurrent() { begin(board.changeCount) }

  func cancelPendingRead() {
    cancelReaders()
    if pendingChange != nil { pendingChange = nil }
  }

  private func cancelReaders() {
    readRevision &+= 1
    followOpeningCopy = false
    pendingRead?.cancel()
    pendingRead = nil
    pendingScreening?.cancel()
    pendingScreening = nil
  }

  private func stillReading(_ revision: UInt64) -> Bool {
    revision == readRevision && !Task.isCancelled
  }

  private func begin(_ current: Int, collecting: Bool = false) {
    observed = nil
    cancelReaders()
    generation = current
    // Replacing an unfinished transaction must not signal that the
    // opening selection is ready between the two pasteboard owners.
    if sharedBoard { pendingChange = collecting ? current : nil }
  }

  private func finishReading() {
    guard pendingChange != nil, pendingRead == nil, pendingScreening == nil else { return }
    if board.changeCount == generation {
      pendingChange = nil
    } else if followOpeningCopy {
      // Allow one immediate catch-up for an opening strip. Under continuous
      // writes, keep the default selection suspended until the normal timer
      // observes the next owner instead of starting a 16 ms polling loop.
      poll()
    }
  }

  func poll() {
    let current = board.changeCount
    guard generation != current else { return }
    begin(current, collecting: true)
    let frontmost = board.name == .general ? NSWorkspace.shared.frontmostApplication : nil
    if sharedBoard {
      // The owner may still be adding the source or a concealed type without
      // incrementing changeCount. Do not read or publish a provisional value.
      let permitted = canRead(current, source: frontmost)
      guard generation == current, pendingChange == current else { return }
      // If a new owner arrived during the check, let the delayed reader
      // notice it. Only a refusal for this same owner settles the strip.
      if !permitted && board.changeCount == current { pendingChange = nil; return }
    } else if capture(current, source: frontmost) { return }
    // clearContents can advance changeCount before writeObjects supplies data.
    // Retry only that transaction. A new copy, pause, clear or write cancels it.
    var delays = [60, 140, 300, 550]
    if sharedBoard { delays.insert(Self.propagationMilliseconds, at: 0) }
    pendingRead = Task { [weak self] in
      defer {
        if !Task.isCancelled {
          self?.pendingRead = nil
          self?.finishReading()
        }
      }
      for (index, delay) in delays.enumerated() {
        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
        guard let self, !Task.isCancelled, self.generation == current,
          self.board.changeCount == current
        else { return }
        if self.capture(current, source: frontmost, lastAttempt: index == delays.count - 1) {
          break
        }
      }
    }
  }

  private func canRead(_ current: Int, source: NSRunningApplication?) -> Bool {
    guard generation == current, board.changeCount == current else { return false }
    if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { return false }
    if let app = source?.bundleIdentifier, excluded(app) { return false }
    if board.name == .general, let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
      excluded(app) { return false }
    return true
  }

  private func allowed(_ entries: [NSPasteboardItem]) -> Bool {
    guard entries.count <= 1_024 else { return false }
    let revision = readRevision
    // Finder commonly repeats the same types on every file. Reuse only the
    // type-name check within this pass. Source values can differ per item.
    var previous = [NSPasteboard.PasteboardType]()
    for entry in entries {
      let types = entry.types
      if types != previous {
        guard !types.contains(where: { Self.isSensitive($0.rawValue) }) else { return false }
        previous = types
      }
      if types.contains(Self.sourceType) {
        guard entry.string(forType: Self.sourceType).map(Self.isSensitive) != true,
          stillReading(revision) else { return false }
      }
    }
    guard !excludedApps.isEmpty else { return true }
    let types = board.types ?? []
    return !entries.contains {
      Self.sourceIdentifier(for: $0, boardTypes: types).map(excluded) == true || !stillReading(revision)
    }
  }

  /// False means the producer has not finished writing the current transaction.
  private func capture(
    _ current: Int, source frontmost: NSRunningApplication?,
    lastAttempt: Bool = false
  ) -> Bool {
    let revision = readRevision
    guard !Task.isCancelled, canRead(current, source: frontmost) else { return true }
    let entries = board.pasteboardItems
    guard stillReading(revision) else { return true }
    guard let entries, let first = entries.first else { return false }
    guard allowed(entries), stillReading(revision) else { return true }
    let originalTypes = first.types
    var waiting = originalTypes.isEmpty
    let snapshot = read(entries, waiting: &waiting, lastAttempt: lastAttempt)
    // A cancelled fetch must neither queue another attempt for an empty
    // representation nor start a fresh, uncancelled screening task.
    guard stillReading(revision) else { return true }
    guard let snapshot else { return !waiting }
    switch snapshot {
    case .item(let item, let url):
      record(item, types: originalTypes, count: entries.count, url: url, change: current, source: frontmost)
    case .text(let copy) where copy.bytes > 128 * 1024:
      // Never send pasteboard objects or providers to a worker. A retry can
      // also enter this path, so keep its cancellation handle independent.
      guard generation == current, board.changeCount == current else { return true }
      pendingScreening = Task { [weak self] in
        defer {
          if !Task.isCancelled {
            self?.pendingScreening = nil
            self?.finishReading()
          }
        }
        var candidate = copy
        // setString/setData may change the bytes without advancing changeCount.
        // Require a second matching snapshot, including every rich representation.
        // Bound retries when a provider keeps changing its data.
        for _ in 0..<3 {
          let prepared = await candidate.screenInBackground()
          guard !Task.isCancelled, let latest = self?.liveText(current, source: frontmost) else { return }
          guard await candidate.sameBytes(as: latest) else {
            candidate = latest
            continue
          }
          guard !Task.isCancelled, let prepared, let self else { return }
          self.record(latest.item(prepared), types: latest.types, change: current, source: frontmost)
          return
        }
      }
    case .text(let copy):
      if let prepared = copy.screen() {
        record(copy.item(prepared), types: originalTypes, count: entries.count, change: current, source: frontmost)
      }
    }
    return true
  }

  private func liveText(_ current: Int, source: NSRunningApplication?) -> TextCopy? {
    guard canRead(current, source: source), let live = board.pasteboardItems,
      allowed(live), !Task.isCancelled else { return nil }
    var waiting = false
    guard case .text(let copy) = read(live, waiting: &waiting, lastAttempt: true), !Task.isCancelled,
      !copy.types.contains(.URL) || copy.url != nil,
      !copy.types.contains(.html) || copy.formats[NSPasteboard.PasteboardType.html.rawValue] != nil,
      !copy.types.contains(.rtf) || copy.formats[NSPasteboard.PasteboardType.rtf.rawValue] != nil
    else { return nil }
    return copy
  }

  private func record(
    _ item: ClipItem, types: [NSPasteboard.PasteboardType], count: Int? = nil, url: String? = nil,
    change current: Int, source frontmost: NSRunningApplication?
  ) {
    let revision = readRevision
    guard !Task.isCancelled, canRead(current, source: frontmost),
      let live = board.pasteboardItems, let first = live.first,
      count == nil || live.count == count, first.types == types, allowed(live), stillReading(revision)
    else { return }
    var next = item
    if board.name == .general {
      let sourceTypes = next.kind == .files ? board.types ?? [] : []
      let identifier = Self.sourceIdentifier(for: first, boardTypes: sourceTypes)
      guard stillReading(revision) else { return }
      attachSource(identifier, fallback: frontmost, to: &next)
    }
    // Lazy providers can add an exclusion or change a generic URL to a
    // file URL while serving pixels, without changing ownership or types.
    if let url {
      guard let currentURL = first.string(forType: .URL),
        ClipItem.sameUTF8(currentURL, url) else { return }
    } else if case .files(let urls) = item.payload {
      // The original native URLs have already been screened. Require the
      // same bytes in the same order without parsing every address again.
      guard matchesRecordedFiles(urls, revision: revision) else { return }
    }
    guard board.changeCount == current, generation == current else { return }
    var updated = items
    var keepPendingImage = false
    if let index = updated.firstIndex(where: { $0.matches(next) }) {
      let old = updated.remove(at: index)
      next.id = old.id
      next.pinned = old.pinned
      if case .image = next.payload {
        // Raw image bytes match exactly. File URLs can change on disk, so
        // those must always be decoded afresh on another copy.
        keepPendingImage = old.isPreviewPending && previews[old.id] != nil
        next.thumbnail = old.thumbnail
        next.thumbnailIsFullSize = old.thumbnailIsFullSize
        next.isImagePreview = old.isImagePreview
      }
    }
    switch next.payload {
    case .image: next.isPreviewPending = !next.canPreview
    case .files(let urls): next.isPreviewPending = urls.contains(where: ClipImages.candidate)
    case .text: break
    }
    recency += 1
    next.recency = recency
    updated.insert(next, at: next.pinned ? 0 : updated.prefix(while: \.pinned).count)
    var bytes = updated.reduce(0) { $0 + $1.byteCount }
    while updated.count > capacity || bytes > Self.byteLimit {
      guard let index = updated.lastIndex(where: { !$0.pinned }),
        updated[index].id != next.id
      else { return }
      bytes -= updated.remove(at: index).byteCount
    }
    guard stillReading(revision), generation == current, board.changeCount == current else { return }
    if !previews.isEmpty {
      let retained = Set(updated.map(\.id))
      for id in Array(previews.keys) where !retained.contains(id) {
        previews.removeValue(forKey: id)?.cancel()
      }
    }
    observed = (next.searchRevision, live.count, types)
    items = updated
    if keepPendingImage { return }
    previews.removeValue(forKey: next.id)?.cancel()
    if next.isPreviewPending { loadThumbnail(next, freshCopy: true) }
  }

  func remove(_ id: UUID) { remove([id]) }

  private func forgetEvictedCopy(in next: [ClipItem]) {
    if let revision = observed?.revision, !next.contains(where: { $0.searchRevision == revision }) {
      observed = nil
    }
  }

  var willRemove: ((ClipItem) -> Void)?
  var willClear: (() -> Void)?
  func remove(_ ids: Set<UUID>) {
    guard !ids.isEmpty else { return }
    for id in ids { previews.removeValue(forKey: id)?.cancel() }
    items.removeAll { item in
      guard ids.contains(item.id) else { return false }
      if item.searchRevision == observed?.revision { observed = nil }
      willRemove?(item)
      return true
    }
  }

  // Retain only ordering and version information while a pre-merge undo is
  // still possible. A re-copy changes the revision even if the ID is reused.
  struct BackupBoundary {
    let offset: UInt64
    let olderCopies: Set<UUID>

    init(_ saved: [ClipItem]) {
      offset = saved.map(\.recency).max() ?? 0
      olderCopies = Set(saved.lazy.filter { !$0.pinned }.map(\.searchRevision))
    }
  }

  // Never evict a newer copy or extend the original privacy deadline for undo.
  func restore(_ cards: [(Int, ClipItem)], lifetime: Int, inheritedPins: Set<UUID> = [],
               backup: BackupBoundary? = nil) -> Set<UUID> {
    let cutoff = lifetime > 0 ? Date().addingTimeInterval(-Double(lifetime)) : Date.distantPast
    var updated = items
    var bytes = items.reduce(0) { $0 + $1.byteCount }
    var restored = Set<UUID>()
    for (index, var item) in cards {
      guard item.pinned || item.date > cutoff,
        !updated.contains(where: { $0.id == item.id || $0.matches(item) }) else { continue }
      // Match restoreBackup's live-first ordering. A delayed undo can only
      // displace older, unchanged non-pins that filled its place at startup.
      if let backup { item.recency += backup.offset }
      if updated.count >= capacity || bytes + item.byteCount > Self.byteLimit {
        guard let backup else { continue }
        var candidates = [Int]()
        var remaining = bytes
        for i in updated.indices.reversed() {
          if updated.count - candidates.count < capacity && remaining + item.byteCount <= Self.byteLimit { break }
          guard !updated[i].pinned, updated[i].recency <= backup.offset,
                backup.olderCopies.contains(updated[i].searchRevision) else { continue }
          candidates.append(i)
          remaining -= updated[i].byteCount
        }
        // No partial eviction if the item still does not fit.
        guard updated.count - candidates.count < capacity,
              remaining + item.byteCount <= Self.byteLimit else { continue }
        for i in candidates { previews.removeValue(forKey: updated.remove(at: i).id)?.cancel() }
        bytes = remaining
      }
      // Only inherit a saved pin after checking the live copy's own deadline.
      if inheritedPins.contains(item.id) { item.pinned = true }
      let position = item.pinned ? min(index, updated.prefix(while: \.pinned).count)
        : updated.firstIndex { !$0.pinned && $0.recency < item.recency } ?? updated.count
      updated.insert(item, at: position)
      bytes += item.byteCount
      restored.insert(item.id)
    }
    if !restored.isEmpty {
      forgetEvictedCopy(in: updated)
      items = updated
      for item in updated where restored.contains(item.id) && item.isPreviewPending {
        loadThumbnail(item)
      }
    }
    return restored
  }

  func clear() {
    willClear?()
    ignoreCurrent()
    previews.values.forEach { $0.cancel() }
    previews.removeAll()
    items.removeAll()
  }

  func togglePin(_ id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    var updated = items
    var entry = updated.remove(at: index)
    entry.pinned.toggle()
    if entry.pinned {
      updated.insert(entry, at: 0)
    } else {
      let insertion = updated.firstIndex { !$0.pinned && $0.recency < entry.recency }
      updated.insert(entry, at: insertion ?? updated.endIndex)
    }
    items = updated
  }

  private func matchesRecordedFiles(_ urls: [URL], revision: UInt64) -> Bool {
    // AppKit resolves the whole batch in one call. Recheck cancellation as
    // soon as it returns, before comparing the files or requesting more data.
    guard stillReading(revision), let live = board.readObjects(forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]) as? [URL], stillReading(revision),
      live.count == urls.count else { return false }
    return zip(live, urls).allSatisfy { ClipItem.sameUTF8($0.absoluteString, $1.absoluteString) }
  }

  // An owner can update a representation in place. The pasteboard server can
  // still return the old bytes just after the owner's setter has returned.
  // Allow a short, cancellable propagation window before the final checks.
  // This is not an atomic compare-and-swap. Never hold pasteboard data here.
  struct PendingWrite: Sendable, Equatable {
    let changeCount: Int
    fileprivate let revision: UUID?
    // Screen sleep can interrupt an action before its file checks finish
    // without changing either the pasteboard owner or the stored card.
    fileprivate let readRevision: UInt64
    fileprivate let receiving: Bool
    var isObserved: Bool { revision != nil }

    func waitForPropagation() async throws {
      if isObserved { try await Task.sleep(for: .milliseconds(ClipHistory.propagationMilliseconds)) }
    }
  }

  func pendingWrite() -> PendingWrite {
    let current = board.changeCount
    let revision = current == generation ? observed?.revision : nil
    return PendingWrite(changeCount: current, revision: revision, readRevision: readRevision,
                        receiving: pendingChange != nil)
  }

  // Compare only representations already recorded at the start of the action.
  // Losing that receipt (pause, exclusion, expiry) must abort an in-flight
  // action, without probing a paused, excluded or otherwise unknown board.
  func canReplaceObservedCopy(_ pending: PendingWrite) -> Bool {
    // An in-progress read has no receipt yet. Don't treat it as an unknown
    // board that the user explicitly chose to supersede.
    guard !Task.isCancelled, !pending.receiving, pending == pendingWrite() else { return false }
    guard pending.isObserved else { return true }
    let expected = pending.changeCount
    guard let receipt = observed,
      let copy = items.first(where: { $0.searchRevision == receipt.revision }) else { return false }
    let revision = readRevision
    func active() -> Bool {
      stillReading(revision) && observed?.revision == receipt.revision
    }
    func authorizedItems() -> [NSPasteboardItem]? {
      // Even fetching the source marker can invoke a lazy provider.
      guard active(), canRead(expected, source: nil), let entries = board.pasteboardItems,
        active(), allowed(entries), active(), board.changeCount == expected else { return nil }
      return entries
    }
    guard let live = authorizedItems() else { return false }
    guard live.count == receipt.count, let first = live.first, first.types == receipt.types else {
      if observed?.revision == receipt.revision { observed = nil }
      return false
    }
    let matches: Bool
    switch copy.payload {
    case .text(let text, let link, let formats):
      // Use the same decoding as poll (including a possible UTF-8 BOM),
      // then compare the bytes without Unicode normalization.
      func same(_ value: String?, _ expected: String) -> Bool {
        guard let value, value.utf16.count == expected.utf16.count else { return false }
        return ClipItem.sameUTF8(value, expected)
      }
      let current = link == nil ? nil : first.string(forType: .URL)
      guard active() else { return false }
      let value = receipt.types.contains(.string) ? first.string(forType: .string) : current
      guard active() else { return false }
      matches = same(value, text) && (link.map { same(current, $0) } ?? true)
        && formats.allSatisfy { active() && first.data(forType: .init($0.key)) == $0.value }
    case .image(let data, let type):
      let current = first.data(forType: .init(type))
      matches = active() && current == data
    case .files(let urls):
      if receipt.types.contains(.fileURL) {
        matches = matchesRecordedFiles(urls, revision: revision)
      } else {
        let current = first.string(forType: .URL)
        matches = active() && current.flatMap(PasteboardFiles.localURL) == urls.first
      }
    }
    // A second, explicit action can supersede a changed copy. Do not adopt
    // the replacement as a new history entry or undo an in-flight pause.
    guard let final = authorizedItems() else { return false }
    let unchanged = matches && final.count == receipt.count && final.first?.types == receipt.types
    if !unchanged { observed = nil }
    return unchanged
  }

  @discardableResult
  func write(_ item: ClipItem, plain: Bool = false) -> Bool {
    write([item], plain: plain)
  }

  @discardableResult
  func write(_ items: [ClipItem], plain: Bool = false) -> Bool {
    write(items, plain: plain, pending: nil) == .copied
  }

  enum WriteResult { case copied, changed, failed }

  func write(_ items: [ClipItem], plain: Bool = false, pending: PendingWrite?) -> WriteResult {
    let current = pending?.changeCount ?? board.changeCount
    guard let objects = Self.objects(for: items, plain: plain) else { return .failed }
    // Do not publish UI changes or build large batches between the final
    // comparison and clearContents. Either can let a newer copy arrive.
    if let pending, !canReplaceObservedCopy(pending) { return .changed }
    guard board.changeCount == current else { return .changed }
    board.clearContents()
    defer { ignoreCurrent() }
    guard board.writeObjects(objects) else { return .failed }
    promote(items)
    return .copied
  }

  private func promote(_ selection: [ClipItem]) {
    // Resolve current cards so a delayed action cannot restore deleted data or stale thumbnails.
    var updated = items
    let indices = Dictionary(uniqueKeysWithValues: updated.indices.map { (updated[$0].id, $0) })
    for item in selection.reversed() {
      guard let index = indices[item.id] else { continue }
      recency += 1
      updated[index].recency = recency
    }
    updated.sort {
      if $0.pinned != $1.pinned { return $0.pinned }
      return $0.recency > $1.recency
    }
    items = updated
  }

  @discardableResult
  func stage(_ item: ClipItem, on privateBoard: NSPasteboard) -> Bool {
    guard privateBoard.name != .general, let objects = Self.objects(for: [item], plain: false)
    else { return false }
    privateBoard.clearContents()
    defer { if privateBoard === board { ignoreCurrent() } }
    return privateBoard.writeObjects(objects)
  }

  // Validate the entire selection before replacing any pasteboard contents.
  private static func objects(for items: [ClipItem], plain: Bool) -> [NSPasteboardWriting]? {
    guard let first = items.first, ClipItem.canMerge(items) else { return nil }
    switch first.payload {
    case .files(let urls):
      if items.count == 1 { return urls as [NSURL] }
      var seen: Set<URL> = []
      var merged: [NSURL] = []
      for item in items {
        guard case .files(let group) = item.payload else { return nil }
        for url in group where seen.insert(url.standardizedFileURL).inserted {
          merged.append(url as NSURL)
        }
      }
      return merged
    case .image:
      var images: [NSPasteboardItem] = []
      images.reserveCapacity(items.count)
      for item in items {
        let copy = NSPasteboardItem()
        guard case .image(let data, let type) = item.payload, copy.setData(data, forType: .init(type))
        else { return nil }
        images.append(copy)
      }
      return images
    case .text(let value, let url, let formats):
      if items.count > 1 {
        var lines = [String]()
        for item in items {
          guard case .text(let text, let address, _) = item.payload else { return nil }
          lines.append(address ?? text)
        }
        return [lines.joined(separator: "\n") as NSString]
      }
      let copy = NSPasteboardItem()
      guard copy.setString(value, forType: .string) else { return nil }
      if !plain {
        if let url { copy.setString(url, forType: .URL) }
        for (type, data) in formats { copy.setData(data, forType: .init(type)) }
      }
      return [copy]
    }
  }

  private static func isSensitive(_ identifier: String) -> Bool {
    let lower = identifier.lowercased()
    return [
      "concealed", "transient", "autogenerated", "auto-generated", "password", "agilebits",
      "bitwarden", "dashlane", "keepass", "strongbox", "lastpass", "protonpass", "proton.pass",
      "nordpass", "enpass", "keychainaccess",
      // Replaying just the image would drop its CaptureRedactions metadata.
      "local.kyle.dropisland.ocrexclusions.v1",
    ].contains(where: lower.contains)
  }

  static func sourceIdentifier(
    for entry: NSPasteboardItem, boardTypes: [NSPasteboard.PasteboardType]
  ) -> String? {
    if entry.types.contains(sourceType), let identifier = entry.string(forType: sourceType),
      !identifier.isEmpty, identifier.utf8.count < 256
    {
      return identifier
    }
    // Finder advertises this on the whole pasteboard, not on the individual
    // file items. The frontmost app may already have changed by the next poll.
    if entry.types.contains(.fileURL), boardTypes.contains(.init("com.apple.finder.noderef")) {
      return "com.apple.finder"
    }
    return nil
  }

  private func attachSource(
    _ identifier: String?, fallback: NSRunningApplication?,
    to item: inout ClipItem
  ) {
    var app = fallback
    if let identifier, identifier != fallback?.bundleIdentifier {
      app =
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first ?? fallback
    }
    item.sourceName = app?.localizedName
    item.sourceBundleID = app?.bundleIdentifier
    item.sourceIcon = sourceIcons.icon(for: item.sourceBundleID) { app?.icon }
  }

  private enum Snapshot {
    case item(ClipItem, url: String?)
    case text(TextCopy)
  }

  private struct TextCopy: Sendable {
    let value: String
    let url: String?
    let formats: [String: Data]
    let bytes: Int
    let types: [NSPasteboard.PasteboardType]
    let date = Date()

    struct Details: Sendable {
      let kind: ClipKind
      let title, detail, searchable: String
      let suggestion: ClipSuggestion?
      let formats: [String: Data]
    }

    // Nonisolated async runs on the generic executor and inherits cancellation.
    nonisolated func screenInBackground() async -> Details? {
      guard !Task.isCancelled else { return nil }
      return screen()
    }

    // String equality accepts canonical equivalents, but the bytes actually
    // screened are the only ones eligible for publication and backup.
    nonisolated func sameBytes(as other: Self) async -> Bool {
      !Task.isCancelled && bytes == other.bytes && types == other.types
        && ClipItem.sameUTF8(value, other.value)
        && (url == nil) == (other.url == nil)
        && ClipItem.sameUTF8(url ?? "", other.url ?? "")
        && formats == other.formats
    }

    func screen() -> Details? {
      let independent = formats.count == 1 && types.contains(.string) && types.allSatisfy {
        $0 == .string || $0 == .html || $0 == ClipHistory.sourceType
      }
      guard let safe = ClipPayload.screenedFormats(
        value, url: url, formats: formats, allowPlainCopy: independent
      ) else { return nil }
      let info = ClipSuggestion.details(value, url: url)
      return Details(kind: info.kind, title: info.title, detail: info.detail,
        searchable: info.searchable, suggestion: info.suggestion, formats: safe)
    }

    @MainActor func item(_ info: Details) -> ClipItem {
      ClipItem(kind: info.kind, title: info.title, detail: info.detail,
        searchable: info.searchable, date: date,
        payload: .text(value, url: url, formats: info.formats),
        byteCount: info.formats.count == formats.count ? bytes :
          value.utf8.count + (url?.utf8.count ?? 0) + info.formats.values.reduce(0) { $0 + $1.count },
        suggestion: info.suggestion)
    }
  }

  private func read(
    _ entries: [NSPasteboardItem], waiting: inout Bool, lastAttempt: Bool
  ) -> Snapshot? {
    guard let entry = entries.first else { return nil }
    // Loading one representation can synchronously cancel the collection.
    // Stop before requesting any other type or file from its provider.
    let revision = readRevision
    let count = entries.count
    let images = [
      (NSPasteboard.PasteboardType.png, "PNG"), (.init("public.jpeg"), "JPEG"),
      (.init("public.heic"), "HEIC"), (.init("public.heif"), "HEIF"),
      (.init("org.webmproject.webp"), "WebP"), (.init("com.compuserve.gif"), "GIF"),
      (.init("public.avif"), "AVIF"), (.init("com.microsoft.bmp"), "BMP"),
      (.tiff, "TIFF"),
    ]
    let hasFile = entry.types.contains(.fileURL)
    let hasURL = !hasFile && entry.types.contains(.URL)
    let url = hasURL ? entry.string(forType: .URL) : nil
    guard stillReading(revision) else { return nil }
    let mixed = hasURL && images.contains { entry.types.contains($0.0) }
    if mixed && url?.isEmpty != false {
      waiting = true
      return nil
    }
    // A generic public.url may carry a local file alongside its raster.
    // Replaying just those pixels would lose the file's OCR exclusions.
    if hasFile || (mixed && url.map({ ClipPayload.schemePrefix($0).hasPrefix("file:") }) == true) {
      let urls: [URL]
      if hasFile {
        // AppKit may return a non-file URL even with urlReadingFileURLsOnly.
        // Check every declared value before retaining the native URL objects.
        var expected = [URL]()
        var size = 0
        for item in entries {
          guard item.types.contains(.fileURL), let raw = item.string(forType: .fileURL),
            !raw.isEmpty else {
            waiting = true
            return nil
          }
          guard stillReading(revision) else { return nil }
          size += raw.utf8.count
          guard size <= Self.mib, let file = ClipPayload.screenedFile(raw) else { return nil }
          expected.append(file)
        }
        guard let files = PasteboardFiles.read(board, matching: expected) else { return nil }
        urls = files
      } else {
        guard count == 1, let url, url.utf8.count < 8192,
          let file = ClipPayload.screenedFile(url) else { return nil }
        urls = [file]
      }
      guard let first = urls.first else { return nil }
      let bytes = urls.reduce(0) { $0 + $1.absoluteString.utf8.count }
      guard bytes <= Self.mib else { return nil }
      // Display a type icon while local image previews are being decoded.
      let type = UTType(filenameExtension: first.pathExtension) ?? .item
      let icon = NSWorkspace.shared.icon(for: first.hasDirectoryPath ? .folder : type)
      let detail = count > 1 ? "\(count) 个项目" : first.deletingLastPathComponent().lastPathComponent
      return .item(ClipItem(
        kind: .files, title: first.lastPathComponent, detail: detail,
        searchable: urls.map(\.lastPathComponent).joined(separator: "\n"), thumbnail: icon,
        payload: .files(urls), byteCount: bytes), url: url)
    }
    for (type, name) in images where entry.types.contains(type) {
      let data = entry.data(forType: type)
      guard stillReading(revision) else { return nil }
      guard let data, !data.isEmpty else {
        waiting = true
        continue
      }
      let metadata = [kCGImageSourceShouldCache: false] as CFDictionary
      guard data.count <= 64 * Self.mib,
        let source = CGImageSourceCreateWithData(data as CFData, metadata),
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, metadata) as? [CFString: Any],
        let w = props[kCGImagePropertyPixelWidth] as? Int,
        let h = props[kCGImagePropertyPixelHeight] as? Int,
        w > 0, h > 0, w <= 100_000_000 / h
      else { continue }
      let rotated = (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
      let detail = rotated ? "\(h) × \(w) · \(name)" : "\(w) × \(h) · \(name)"
      return .item(ClipItem(
        kind: .image, title: "图片", detail: detail, searchable: "图片 截图 \(detail)",
        payload: .image(data, type: type.rawValue), byteCount: data.count), url: url)
    }
    // If both image and text are advertised, a title arriving first should not
    // permanently turn a picture into a text card.
    if waiting && !lastAttempt { return nil }
    guard let value = entry.string(forType: .string) ?? url, stillReading(revision), !value.isEmpty,
      value.utf8.count <= 2 * Self.mib, (url?.utf8.count ?? 0) <= Self.mib
    else { return nil }
    var bytes = value.utf8.count + (url?.utf8.count ?? 0)
    var formats: [String: Data] = [:]
    for type in [NSPasteboard.PasteboardType.rtf, .html] where entry.types.contains(type) {
      let data = entry.data(forType: type)
      guard stillReading(revision) else { return nil }
      if let data, data.count <= 4 * Self.mib {
        formats[type.rawValue] = data
        bytes += data.count
      }
    }
    return .text(TextCopy(value: value, url: url, formats: formats, bytes: bytes, types: entry.types))
  }

  // Copies made during authentication keep their live IDs, content and ordering.
  // Remap older group references to those IDs without reviving a deleted copy.
  func restoreBackup(_ saved: [ClipItem], removed: [ClipItem], lifetime: Int)
    -> (active: [UUID: UUID], deleted: [UUID: UUID]) {
    guard !saved.isEmpty else { return ([:], [:]) }
    let cutoff = lifetime > 0 ? Date().addingTimeInterval(-Double(lifetime)) : .distantPast
    let offset = saved.map(\.recency).max() ?? 0
    recency += offset
    var live = items
    for i in live.indices { live[i].recency += offset }
    let liveIDs = Set(live.map(\.id))
    var merged = [ClipItem]()
    var old = [ClipItem]()
    var ids = [UUID: UUID]()
    // Undo restores the same ID. A new copy after deletion has a fresh ID
    // and must not recover the deleted record's group or pin.
    let missing = removed.filter { !liveIDs.contains($0.id) }
    var deleted = [UUID: UUID]()
    let available = saved.filter { item in
      guard item.pinned || item.date > cutoff else { return false }
      guard let match = missing.first(where: { $0.matches(item) }) else { return true }
      deleted[item.id] = match.id
      return false
    }
    var room = Self.byteLimit - available.filter(\.pinned).reduce(0) { $0 + $1.byteCount }
    for item in available {
      if let i = live.firstIndex(where: { $0.matches(item) }) {
        ids[item.id] = live[i].id
        if item.pinned {
          var fresh = live.remove(at: i)
          fresh.pinned = true
          // A re-copy may have larger rich-text attachments.
          if fresh.byteCount <= room + item.byteCount {
            room += item.byteCount - fresh.byteCount
            merged.append(fresh)
          } else {
            merged.append(item)
          }
        }
      } else if item.pinned {
        merged.append(item)
      } else {
        old.append(item)
      }
    }

    // The user can lower capacity or copy more items while loading. Reserve
    // existing favorites first, then keep live copies ahead of old non-pins.
    // As with capacity.didSet, a smaller preference never removes favorites.
    var bytes = merged.reduce(0) { $0 + $1.byteCount }
    for item in live + old {
      guard merged.count < 500, item.pinned || merged.count < capacity,
            bytes + item.byteCount <= Self.byteLimit else { continue }
      merged.append(item)
      bytes += item.byteCount
    }
    let retained = Set(merged.map(\.id))
    for id in Array(previews.keys) where !retained.contains(id) {
      previews.removeValue(forKey: id)?.cancel()
    }
    ids = ids.filter { retained.contains($0.value) }
    for i in merged.indices where !liveIDs.contains(merged[i].id) {
      var item = merged[i]
      ids[item.id] = item.id
      if let id = item.sourceBundleID { item.sourceIcon = sourceIcons.restoredIcon(for: id) }
      switch item.payload {
      case .image: item.isPreviewPending = true
      case .files(let urls):
        item.isPreviewPending = urls.contains(where: ClipImages.candidate)
        if let first = urls.first {
          item.thumbnail = NSWorkspace.shared.icon(for: first.hasDirectoryPath ? .folder :
            UTType(filenameExtension: first.pathExtension) ?? .item)
        }
      case .text: break
      }
      merged[i] = item
    }
    // Pin order is explicit and can differ from copy recency. Preserve the
    // live ordering first, then the saved index order within each section.
    let livePins = Dictionary(uniqueKeysWithValues: merged.lazy
      .filter { $0.pinned && liveIDs.contains($0.id) }.map { ($0.id, $0) })
    let freshPins = items.compactMap { livePins[$0.id] }
    let savedPins = merged.filter { $0.pinned && !liveIDs.contains($0.id) }
    forgetEvictedCopy(in: merged)
    items = freshPins + savedPins + merged.filter { !$0.pinned }
    // Authentication may finish after a cleanup. Do not eagerly refill the
    // entire hidden history in that case. Cards request their own pixels.
    if !deferRestoredPreviews {
      for item in merged where item.isPreviewPending && !liveIDs.contains(item.id) {
        loadThumbnail(item)
      }
    }
    return (ids, deleted)
  }

  @discardableResult
  func releaseThumbnails() -> Int {
    deferRestoredPreviews = true
    // Deferred initial decodes retain isPreviewPending, including file cards
    // that still show a generic icon. Do not allow a late result to refill us.
    for task in previews.values { task.cancel() }
    previews.removeAll()
    var count = 0
    var next = items
    for i in next.indices where next[i].isImagePreview && next[i].thumbnail != nil {
      count += 1
      next[i] = next[i].undoSnapshot
    }
    if count > 0 { items = next }
    return count
  }

  func rebuildThumbnail(_ id: UUID) {
    guard previews[id] == nil, let item = items.first(where: { $0.id == id }),
      item.needsThumbnail else { return }
    loadThumbnail(item)
  }

  private func loadThumbnail(_ card: ClipItem, freshCopy: Bool = false) {
    let id = card.id, payload = card.payload, original = card.previewFile
    let copiedAt = original == nil ? card.date : nil
    let change = generation
    previews[id] = Task(priority: .utility) { [weak self] in
      let result = await ClipImages.shared.load(payload, maxPixel: 512, original: original,
                                                copiedAt: copiedAt, freshCopy: freshCopy)
      guard !Task.isCancelled, let self else { return }
      self.previews[id] = nil
      guard let index = self.items.firstIndex(where: { $0.id == id }) else { return }
      var item = self.items[index]
      item.isPreviewPending = false
      guard let result, !result.wasMissing || (self.generation == change && self.board.changeCount == change) else {
        if !freshCopy, case .files(let urls) = payload, let first = urls.first {
          // Do not leave a failed rebuild in the image filter indefinitely,
          // or route a queued Space press to the command panel.
          item.isImagePreview = false
          item.filePreviewUnavailable = true
          item.previewFile = nil
          item.title = first.lastPathComponent
          item.detail = "预览不可用，请重新复制"
        }
        self.items[index] = item
        return
      }
      item.thumbnail = NSImage(cgImage: result.image, size: .zero)
      item.thumbnailIsFullSize = result.isFullSize
      item.isImagePreview = true
      if case .files(let urls) = payload {
        item.previewFile = result.file
        item.title = result.file?.url.lastPathComponent ?? item.title
        item.detail =
          urls.count > 1
          ? "\(urls.count) 个项目 · \(result.dimensions)"
          : "\(result.dimensions) · \(result.format)"
      }
      self.items[index] = item
    }
  }
}

// Separate ordering and expiry from immutable payloads. Thumbnail updates never
// require rewriting a full image or a large rich-text representation.
struct ClipPosition: Codable, Equatable {
  let id: UUID
  let revision: UUID
  let date: Date
  let recency: UInt64
  let pinned: Bool

  init(_ item: ClipItem) {
    id = item.id
    revision = item.searchRevision
    date = item.date
    recency = item.recency
    pinned = item.pinned
  }
}

struct ClipRecord: Codable {
  let kind: ClipKind
  let title: String
  let detail: String
  let source: String?
  let bundleID: String?
  let payload: ClipPayload
  let byteCount: Int

  init(_ item: ClipItem) {
    kind = item.kind
    title = item.title
    detail = item.detail
    source = item.sourceName
    bundleID = item.sourceBundleID
    payload = item.payload
    byteCount = item.byteCount
  }

  // Backups use the same screening as live copies. A changed payload needs
  // a fresh revision so the next save replaces the old encrypted record.
  func screened(at position: ClipPosition) -> (ClipPosition, ClipRecord)? {
    if case .files(let urls) = payload {
      guard !urls.isEmpty, urls.count <= 1_024,
        urls.allSatisfy({ ClipPayload.screenedFile($0.absoluteString) != nil }) else { return nil }
      return (position, self)
    }
    guard case .text(let value, let url, let formats) = payload else { return (position, self) }
    guard let safe = ClipPayload.screenedFormats(
      value, url: url, formats: formats, allowPlainCopy: kind == .text
    ) else { return nil }
    guard safe.count != formats.count else { return (position, self) }
    let item = ClipItem(id: position.id, kind: kind, title: title, detail: detail, searchable: value,
      date: position.date, recency: position.recency, pinned: position.pinned,
      sourceName: source, sourceBundleID: bundleID, payload: .text(value, url: url, formats: safe),
      byteCount: value.utf8.count + (url?.utf8.count ?? 0) + safe.values.reduce(0) { $0 + $1.count })
    return (ClipPosition(item), ClipRecord(item))
  }

  func item(at position: ClipPosition? = nil) -> ClipItem {
    let searchable: String
    var kind = self.kind, detail = self.detail, title = self.title
    var suggestion: ClipSuggestion?
    switch payload {
    case .text(let value, let url, _):
      let info = ClipSuggestion.details(value, url: url)
      kind = info.kind
      title = info.title
      detail = info.detail
      searchable = info.searchable
      suggestion = info.suggestion
    case .files(let urls): searchable = urls.map(\.lastPathComponent).joined(separator: "\n")
    case .image: searchable = "图片 截图 \(detail)"
    }
    var item = ClipItem(kind: kind, title: title, detail: detail, searchable: searchable,
                        payload: payload, byteCount: byteCount, suggestion: suggestion)
    if let position {
      item.id = position.id
      item.searchRevision = position.revision
      item.recency = position.recency
      item.pinned = position.pinned
      item.date = position.date
      item.sourceName = source
      item.sourceBundleID = bundleID
    }
    return item
  }
}
