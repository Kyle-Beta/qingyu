import AppKit

enum PasteboardFiles {
  // A public.file-url declaration and AppKit's file-only option are hints.
  // Validate the actual representation before using it as a local path.
  static func localURL(_ raw: String) -> URL? {
    var input = raw
    guard raw.prefix(5).lowercased() == "file:",
      !input.withUTF8({ bytes in bytes.contains { $0 < 0x20 || $0 == 0x7f } }),
      let url = URL(string: raw), url.isFileURL, url.query == nil, url.fragment == nil
    else { return nil }
    let rest = raw.dropFirst(5)
    if rest.hasPrefix("//") {
      let authority = rest.dropFirst(2).prefix { $0 != "/" }
      guard authority.isEmpty || authority.lowercased() == "localhost" else { return nil }
    }
    // Foundation and POSIX paths disagree about encoded separators and NUL.
    // An actual filename containing the characters "%00" is sent as "%2500".
    var path = url.path(percentEncoded: true)
    guard path.hasPrefix("/"), !path.hasPrefix("//"),
      !path.withUTF8(hasEncodedSeparatorOrNUL), !url.path.isEmpty else { return nil }
    return url
  }

  // Match %00, %2F and %2f literally. Unicode substring searches over
  // every escaped path are costly for large Finder selections.
  private static func hasEncodedSeparatorOrNUL(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
    guard bytes.count >= 3 else { return false }
    for i in 0..<(bytes.count - 2) where bytes[i] == UInt8(ascii: "%") {
      let a = bytes[i + 1], b = bytes[i + 2]
      if a == UInt8(ascii: "0") && b == UInt8(ascii: "0") { return true }
      if a == UInt8(ascii: "2") && (b == UInt8(ascii: "F") || b == UInt8(ascii: "f")) { return true }
    }
    return false
  }

  // Keep AppKit's objects, including any access granted by Finder. Reject a
  // partial, reordered or different read even if the board owner did not change.
  @MainActor static func read(_ board: NSPasteboard, matching files: [URL]) -> [URL]? {
    guard !files.isEmpty, let objects = board.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
      objects.count == files.count else { return nil }
    for (object, expected) in zip(objects, files) {
      guard let checked = localURL(object.absoluteString),
        checked.path(percentEncoded: false).utf8.elementsEqual(expected.path(percentEncoded: false).utf8)
      else { return nil }
    }
    return objects
  }
}
