/* Standalone microbenchmark: swiftc -O -swift-version 5 -target arm64-apple-macos15 Island/PasteboardFiles.swift Island/ClipHistory.swift Tests/ClipCompareBench.swift -o /tmp/clip-compare-bench && /tmp/clip-compare-bench */

import Foundation
import Darwin
@main enum ClipCompareBench {
  static func main() {
    let prefix = String(repeating: "abcdef0123456789", count: 8192)
    func item(_ value: String, url: String? = nil, formats: [String:Data] = [:]) -> ClipItem {
      ClipItem(kind: url == nil ? .text : .link, title: "fixture", detail: "", searchable: value,
               payload: .text(value, url: url, formats: formats),
               byteCount: value.utf8.count + (url?.utf8.count ?? 0) + formats.values.reduce(0){$0+$1.count})
    }
    let history = (0..<300).map { item(prefix + String(format:"%04d", $0)) }
    let next = item(prefix + "9999")
    precondition(!history.contains { $0.matches(next) })
    var times: [Double] = []
    for _ in 0..<9 {
      let clock = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
      precondition(!history.contains { $0.matches(next) })
      times.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - clock) / 1e6)
    }
    let short = item("café")
    precondition(short.matches(item("café", formats:["public.rtf": Data([3])])))
    precondition(!short.matches(item("cafe\u{301}")))
    precondition(!item("same", url:"https://a.example").matches(item("same", url:"https://b.example")))
    precondition(item("https://a.example").matches(item("https://a.example",url:"https://a.example")))
    precondition(item("").matches(item("")))
    print("PASS · 300 same-prefix 128 KiB records, median comparison \(times.sorted()[4]) ms, exact UTF8 + rich-text behavior")
  }
}
