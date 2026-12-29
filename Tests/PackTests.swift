import Foundation
import Darwin

@main struct PackTests {
    static let fm = FileManager.default

    static func unpack(_ url: URL, _ target: URL) throws {
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
        process.arguments = ["-xf", url.path, "-C", target.path]
        process.environment = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0)
    }

    // Decode a generated single-entry encrypted ZIP with the system reader. No subprocess sees its password.
    static func decrypt(_ file: URL, password: String) -> Data? {
        typealias H = OpaquePointer
        let lib = dlopen("/usr/lib/libarchive.2.dylib", RTLD_NOW | RTLD_LOCAL)!
        defer { dlclose(lib) }
        func load<T>(_ name: String) -> T { unsafeBitCast(dlsym(lib, "archive_read_" + name)!, to: T.self) }
        let create: @convention(c) () -> H = load("new")
        let free: @convention(c) (H) -> Int32 = load("free")
        let support: @convention(c) (H) -> Int32 = load("support_format_zip")
        let add: @convention(c) (H, UnsafePointer<CChar>) -> Int32 = load("add_passphrase")
        let open: @convention(c) (H, UnsafePointer<CChar>, Int) -> Int32 = load("open_filename")
        let header: @convention(c) (H, UnsafeMutablePointer<H?>) -> Int32 = load("next_header")
        let read: @convention(c) (H, UnsafeMutableRawPointer, Int) -> Int = load("data")
        let archive = create()
        defer { _ = free(archive) }
        var entry: H?
        guard support(archive) == 0, add(archive, password) == 0, open(archive, file.path, 10240) == 0,
              header(archive, &entry) == 0 else { return nil }
        var result = Data()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 65536, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            let size = read(archive, buffer, 65536)
            if size < 0 { return nil }
            if size == 0 { return result }
            result.append(buffer.assumingMemoryBound(to: UInt8.self), count: size)
        }
    }

    static func main() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("PackTest-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let first = root.appendingPathComponent("甲/工作")
        let second = root.appendingPathComponent("乙/工作")
        let content = Data(String(repeating: "测试 ABCD 1234!\n", count: 33000).utf8)
        let primary = first.appendingPathComponent("示例😀.txt")
        let empty = second.appendingPathComponent("无内容")
        let files = [primary, empty, first.appendingPathComponent(".DS_Store"),
                     first.appendingPathComponent("._demo"), first.appendingPathComponent(".hidden")]
        for directory in [first, second, first.appendingPathComponent("空目录")] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for file in files { try (file == empty ? Data() : content).write(to: file) }

        @discardableResult func pack(_ inputs: [URL], _ file: URL, _ format: String = "zip", _ level: Int = 5,
                                    password: String? = nil, junk: Bool = true) async throws -> Int {
            var value = 0.0
            let packed = try await PackTool.pack(inputs, output: file, format: format, level: level, password: password, excludeJunk: junk) { progress in
                precondition(progress >= value && progress <= 1)
                value = progress
            }
            precondition(value == 1 && !packed.exceedsPreviewLimit && packed.size > 0)
            return packed.count
        }
        for format in ["zip", "7z", "tar.gz"] {
            for level in [1, 5, 9] {
                let output = first.appendingPathComponent("sample." + format)
                let count = try await pack([first, second, primary, first], output, format, level)
                precondition(count == 3)
                let target = root.appendingPathComponent("unpacked-\(format)-\(level)")
                try unpack(output, target)
                let restored = try Data(contentsOf: target.appendingPathComponent("工作/示例😀.txt"))
                precondition(restored == content)
                let names = try fm.contentsOfDirectory(atPath: target.appendingPathComponent("工作").path)
                precondition(Set(names) == ["空目录", ".hidden", "示例😀.txt"])
                precondition(fm.fileExists(atPath: target.appendingPathComponent("工作 (2)/无内容").path))
                #if PACK_INTEGRATION
                let ownTarget = root.appendingPathComponent("app-\(format)-\(level)")
                try fm.createDirectory(at: ownTarget, withIntermediateDirectories: false)
                let decoded = try await ArchiveTool.extract(output, into: ownTarget, selected: nil, password: nil) { _ in }
                let roundtrip = try Data(contentsOf: ownTarget.appendingPathComponent("工作/示例😀.txt"))
                precondition(decoded == count && roundtrip == content)
                #endif
                try fm.removeItem(at: output)
            }
            print(format + " levels 1/5/9 OK")
        }

        // Names are disambiguated before the extension, even for literal glob characters.
        let original = first.appendingPathComponent("示例 [ ]?.txt")
        let duplicate = second.appendingPathComponent(original.lastPathComponent)
        try Data([1]).write(to: original)
        try Data([2]).write(to: duplicate)
        let pair = root.appendingPathComponent("pair.zip")
        try await pack([original, duplicate], pair)
        let restored = root.appendingPathComponent("pair")
        try unpack(pair, restored)
        let a = try Data(contentsOf: restored.appendingPathComponent(original.lastPathComponent))
        let b = try Data(contentsOf: restored.appendingPathComponent("示例 [ ]? (2).txt"))
        precondition(a == Data([1]) && b == Data([2]))
        try fm.removeItem(at: original)
        try fm.removeItem(at: duplicate)

        let archive = root.appendingPathComponent("secure.zip")
        let password = "演示-" + UUID().uuidString
        try await pack([primary], archive, password: password)
        let data = try Data(contentsOf: archive)
        precondition(data[6] & 1 == 1 && data[8] == 99)
        precondition(data.range(of: Data([0x01,0x99,0x07,0x00,0x01,0x00,0x41,0x45,0x03])) != nil)
        precondition(decrypt(archive, password: password) == content)
        precondition(decrypt(archive, password: "other") == nil)
        #if PACK_INTEGRATION
        let secureTarget = root.appendingPathComponent("decrypted")
        try fm.createDirectory(at: secureTarget, withIntermediateDirectories: false)
        let extracted = try await ArchiveTool.extract(archive, into: secureTarget, selected: nil, password: password) { _ in }
        let decrypted = try Data(contentsOf: secureTarget.appendingPathComponent(primary.lastPathComponent))
        precondition(extracted == 1 && decrypted == content)
        #endif
        do { try await pack([empty], archive); fatalError("overwrite") } catch {}
        let stillValid = try Data(contentsOf: archive)
        precondition(stillValid == data)
        print("AES-256 ZIP, password handling and overwrite protection OK")
        let target = root.appendingPathComponent("test.zip")
        for (file, format, pass) in [(primary, "7z", password), (empty, "zip", password),
                                     (primary, "zip", ""), (primary, "tar.gz", password)] {
            do { try await pack([file], target, format, password: pass); fatalError("invalid encryption") } catch {}
            precondition(!fm.fileExists(atPath: target.path))
        }
        let count = try await pack([first], target, junk: false)
        precondition(count == 4)
        try fm.removeItem(at: target)
        let task = Task {
            try await PackTool.pack([first], output: target, format: "zip", level: 5, password: nil, excludeJunk: true) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await task.value; fatalError("cancel ignored") } catch is CancellationError {}
        precondition(!fm.fileExists(atPath: target.path))
        let pending = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".part") }
        precondition(pending.isEmpty)
        do {
            _ = try await PackTool.pack([first], output: target, format: "zip", level: 5, password: nil, excludeJunk: true) { _ in
                try? content.write(to: target, options: .withoutOverwriting)
            }
            fatalError("concurrent overwrite")
        } catch {}
        let other = try Data(contentsOf: target)
        precondition(other == content)
        try fm.removeItem(at: target)
        let invalid = first.appendingPathComponent("换\n行.txt")
        try content.write(to: invalid)
        for batch in [[invalid], [first]] {
            do { try await pack(batch, target); fatalError("unreadable path accepted") }
            catch { precondition(error.localizedDescription.contains("重命名")) }
            precondition(!fm.fileExists(atPath: target.path))
        }
        try fm.removeItem(at: invalid)
        try fm.createSymbolicLink(at: first.appendingPathComponent("link"), withDestinationURL: second)
        do { try await pack([first], target); fatalError("symlink accepted") } catch {}
        precondition(!fm.fileExists(atPath: target.path))
        print("Junk toggle, abort, cleanup and symlink rejection OK")
        let sparse = root.appendingPathComponent("sparse")
        try Data().write(to: sparse)
        let writer = try FileHandle(forWritingTo: sparse)
        try writer.truncate(atOffset: 257 << 20)
        try writer.close()
        let packed = try await PackTool.pack([sparse], output: target, format: "zip", level: 5,
                                             password: nil, excludeJunk: false) { _ in }
        precondition(packed.count == 1 && packed.exceedsPreviewLimit)
        do {
            _ = try await ArchiveTool.list(target, password: nil)
            fatalError("expansion protection bypassed")
        } catch { precondition(error.localizedDescription.contains("超出限制")) }
        print("PASS · high-ratio ZIP carries preview warning without weakening extraction limits")
    }
}
