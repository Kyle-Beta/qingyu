import Foundation
import Darwin

@main enum ArchiveTests {
    private static let fm = FileManager.default
    private static func command(_ tool: String, _ args: [String], _ cwd: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/" + tool)
        process.arguments = args
        process.currentDirectoryURL = cwd
        process.environment = ["COPYFILE_DISABLE": "1", "LANG": "en_US.UTF-8"]
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0)
    }

    private static func check(_ ok: @autoclosure () throws -> Bool, _ msg: String) throws {
        if try !ok() { fatalError(msg) }
    }
    private static func blocked(_ name: String, _ body: () async throws -> Void) async {
        do { try await body(); fatalError("意外允许 " + name) }
        catch { print("已拦截", name, error.localizedDescription) }
    }

    // Minimal RAR 4 "store" stream. No RAR encoder or downloaded sample is required.
    private static func rarFixture() -> Data {
        func little<T: FixedWidthInteger>(_ n: T) -> [UInt8] {
            withUnsafeBytes(of: n.littleEndian) { Array($0) }
        }
        func crc(_ bytes: [UInt8]) -> UInt32 {
            var n = UInt32.max
            for byte in bytes {
                n ^= UInt32(byte)
                for _ in 0..<8 { n = (n >> 1) ^ (n & 1 == 1 ? 0xedb88320 : 0) }
            }
            return ~n
        }
        func header(_ kind: UInt8, _ flags: UInt16, _ data: [UInt8]) -> [UInt8] {
            let body = [kind] + little(flags) + little(UInt16(7 + data.count)) + data
            return Array(little(crc(body)).prefix(2)) + body
        }
        let content: [UInt8] = [12, 34, 56]
        let name = Array("sample".utf8)
        let n = little(UInt32(content.count))
        var meta = n + n + [3] + little(crc(content))
        meta += [0, 0, 0x21, 0x56, 20, 0x30]
        meta += little(UInt16(name.count)) + little(UInt32(0o100644)) + name
        var result = Data([0x52, 0x61, 0x72, 0x21, 0x1a, 7, 0])
        result += header(0x73, 0, Array(repeating: 0, count: 6))
        result += header(0x74, 0x8000, meta) + content
        result += header(0x7b, 0, [])
        return result
    }

    static func main() async throws {
        let scope = fm.temporaryDirectory.appendingPathComponent("IslandArchive-\(UUID().uuidString)")
        let folder = scope.appendingPathComponent("备份")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scope) }
        let text = "中文内容 🍃"
        try Data(text.utf8).write(to: folder.appendingPathComponent("中文 🐳.txt"))
        try Data([0, 1, 2]).write(to: folder.appendingPathComponent("hello.txt"))
        try Data([55]).write(to: scope.appendingPathComponent("outside"))
        func fresh() throws -> URL {
            let url = scope.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        for (name, flags) in [("data.zip", ["--format", "zip"]), ("data.7z", ["--format", "7zip"]),
                              ("data.tar.gz", ["-z"]), ("data.tar.bz2", ["-j"]), ("data.tar.xz", ["-J"])] {
            try command("tar", ["-c"] + flags + ["-f", name, "备份", "outside"], scope)
            let archive = scope.appendingPathComponent(name)
            let entries = try await ArchiveTool.list(archive, password: nil)
            print(name, entries.map(\.path))
            guard let root = entries.first(where: { $0.path == "备份" }),
                  let only = entries.first(where: { $0.path == "备份/中文 🐳.txt" }) else { fatalError("目录名错误") }
            for (selected, n) in [(nil as Set<Int>?, 3), ([only.id], 1), ([root.id], 2)] {
                let dst = try fresh()
                let count = try await ArchiveTool.extract(archive, into: dst, selected: selected, password: nil) { _ in }
                try check(count == n, "提取数量错误")
                try check(try Data(contentsOf: dst.appendingPathComponent(only.path)) == Data(text.utf8), "内容错误")
                try check(fm.fileExists(atPath: dst.appendingPathComponent("outside").path) == (n == 3), "选择失效")
                try check(fm.fileExists(atPath: dst.appendingPathComponent("备份/hello.txt").path) == (n > 1), "目录未解压")
            }
        }

        let rar = scope.appendingPathComponent("sample.rar")
        try rarFixture().write(to: rar)
        let rarOut = try fresh()
        _ = try await ArchiveTool.extract(rar, into: rarOut, selected: nil, password: nil) { _ in }
        try check(try Data(contentsOf: rarOut.appendingPathComponent("sample")) == Data([12, 34, 56]), "RAR 解压失败")
        print("RAR 4 stored file passed")

        // Password is synthetic test data. Production code passes secrets in memory only.
        try command("zip", ["-q", "-P", "synthetic", "locked.zip", "outside"], scope)
        let locked = scope.appendingPathComponent("locked.zip")
        let encrypted = try await ArchiveTool.list(locked, password: nil)
        print("加密 ZIP 列表", encrypted.map(\.path))
        let output = try fresh()
        for password in [nil, "incorrect"] {
            await blocked("密码缺失或错误") {
                _ = try await ArchiveTool.extract(locked, into: output, selected: nil, password: password) { _ in }
            }
            try check(try fm.contentsOfDirectory(atPath: output.path).isEmpty, "失败时遗留文件")
        }
        _ = try await ArchiveTool.extract(locked, into: output, selected: nil, password: "synthetic") { _ in }
        try check(try Data(contentsOf: output.appendingPathComponent("outside")) == Data([55]), "解密失败")
        await blocked("非空目录") {
            _ = try await ArchiveTool.extract(locked, into: output, selected: nil, password: "synthetic") { _ in }
        }

        try fm.createSymbolicLink(atPath: scope.appendingPathComponent("unsafe").path, withDestinationPath: "..")
        try fm.linkItem(at: scope.appendingPathComponent("outside"), to: scope.appendingPathComponent("hard"))
        try command("tar", ["-cf", "sym.tar", "unsafe"], scope)
        try command("tar", ["-cf", "hard.tar", "outside", "hard"], scope)
        try command("tar", ["-cf", "bad.tar", "-s", "#outside#../other#", "outside"], scope)
        try command("tar", ["-cf", "repeat.tar", "outside", "outside"], scope)
        try command("tar", ["-cf", "synthetic.tar", "--format", "ustar", "outside"], scope)
        for name in ["limit.tar", "combining.tar"] {
            var tar = try Data(contentsOf: scope.appendingPathComponent("synthetic.tar"))
            if name == "limit.tar" {
                // Just a header claiming a large file. No large payload is allocated.
                tar[124..<136] = Data("04000000001\0".utf8)
            } else {
                let unsafe = Data("../\u{0301}file\0".utf8)
                tar[0..<unsafe.count] = unsafe
            }
            tar[148..<156] = Data(repeating: 32, count: 8)
            let checksum = tar.prefix(512).reduce(0) { $0 + Int($1) }
            tar[148..<156] = Data((String(format: "%06o", checksum) + "\0 ").utf8)
            try tar.write(to: scope.appendingPathComponent(name))
        }
        for name in ["sym.tar", "hard.tar", "bad.tar", "repeat.tar", "limit.tar", "combining.tar"] {
            await blocked(name) { _ = try await ArchiveTool.list(scope.appendingPathComponent(name), password: nil) }
        }
        let task = Task { try await ArchiveTool.list(locked, password: nil) }
        task.cancel()
        do { _ = try await task.value; fatalError("取消失效") }
        catch is CancellationError {}
        print("ArchiveTool tests passed")
    }
}
