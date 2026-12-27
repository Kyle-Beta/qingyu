import Foundation

@main
enum FolderRulesTests {
  static func main() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("Sort-\(UUID())", isDirectory: true)
    let parent = root.appendingPathComponent("父目录", isDirectory: true)
    let inbox = parent.appendingPathComponent("待整理", isDirectory: true)
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    func file(_ name: String) -> URL { inbox.appendingPathComponent(name) }
    func exists(_ name: String) -> Bool { fm.fileExists(atPath: file(name).path) }
    func write(_ name: String, _ value: String = "原件") throws {
      try Data(value.utf8).write(to: file(name))
    }
    func verify(_ name: String, _ value: String = "原件") throws {
      let data = try Data(contentsOf: file(name))
      precondition(data == Data(value.utf8), "内容不符 · \(name)")
    }

    let folder = try SortFolder(inbox)
    let invoices = FolderRule(extensions: ".PDF， Docx, xLSX", keyword: "发票", destination: "报销")
    let docs = FolderRule(extensions: "pdf docx", destination: "文档")
    let keyword = FolderRule(keyword: "Draft", destination: "草稿")
    precondition(invoices.valid && invoices.matches("发票.Pdf") && invoices.matches("发票.docx"))
    precondition(!invoices.matches("普通.pdf") && !invoices.matches("发票.jpg"))
    precondition(keyword.valid && keyword.matches("my draft"))
    precondition(!FolderRule(destination: "全部").valid)
    for unsafe in ["", ".", "..", "../外部", "目录/下一级", ".隐藏", "a:b", "a\nb"] {
      precondition(!FolderRule(extensions: "pdf", destination: unsafe).valid)
    }
    let rules = [invoices, docs, keyword]
    for name in [
      "发票.PDF", "普通.docx", "draft", "发票.jpg", ".隐藏.pdf", "~锁定.pdf",
      "draft.crdownload", "draft.part", "draft.DOWNLOAD", "draft.tmp",
    ] {
      try write(name)
    }
    try fm.createDirectory(at: file("目录.pdf"), withIntermediateDirectories: false)
    try write("目录.pdf/内部.pdf")
    try fm.createSymbolicLink(at: file("链接.pdf"), withDestinationURL: file("发票.PDF"))
    try write("硬链接.pdf")
    try fm.linkItem(at: file("硬链接.pdf"), to: file("副本.pdf"))
    let before = try folder.names()
    let plan = folder.plan(before.union(["目录.pdf/内部.pdf"]), rules: rules)
    precondition(Set(plan.map(\.target)) == ["报销/发票.PDF", "文档/普通.docx", "草稿/draft"])
    let after = try folder.names()
    precondition(before == after, "预览更改了文件夹")

    // Protection applies to both the original and the moved path when undoing.
    let alias = root.appendingPathComponent("别名", isDirectory: true)
    try fm.createSymbolicLink(at: alias, withDestinationURL: inbox)
    let held = Set(plan.map { alias.appendingPathComponent($0.name).path })
    precondition(folder.apply(plan, undo: false, protected: held).isEmpty)
    precondition(exists("发票.PDF") && !exists("报销"))
    let protected = Set(["普通.docx", "draft"].map { file($0).standardizedFileURL.path })
    let moved = folder.apply(plan, undo: false, protected: protected)
    precondition(moved.count == 1 && moved[0].name == "发票.PDF")
    precondition(!exists("发票.PDF") && !exists("文档") && !exists("草稿"))
    try verify("报销/发票.PDF")
    let target = file("报销/发票.PDF").standardizedFileURL.path
    let aliasTarget = alias.appendingPathComponent("报销/发票.PDF").path
    precondition(folder.apply(moved, undo: true, protected: [aliasTarget]).isEmpty)
    precondition(folder.apply(moved, undo: true, protected: [target]).isEmpty)
    try write("发票.PDF", "另一个同名文件")
    precondition(folder.apply(moved, undo: true, protected: []).isEmpty)
    try verify("发票.PDF", "另一个同名文件")
    try verify("报销/发票.PDF")
    try fm.removeItem(at: file("发票.PDF"))
    precondition(folder.apply(moved, undo: true, protected: []) == moved)
    precondition(!exists("报销/发票.PDF"))
    try verify("发票.PDF")

    // A target created after preview, a changed source and a linked child must all be skipped.
    try write("报销/发票.PDF", "已有内容")
    try write("普通.docx", "预览后追加的内容")
    let outside = root.appendingPathComponent("外部", isDirectory: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: file("草稿"), withDestinationURL: outside)
    precondition(folder.apply(plan, undo: false, protected: []).isEmpty)
    try verify("发票.PDF")
    try verify("报销/发票.PDF", "已有内容")
    try verify("普通.docx", "预览后追加的内容")
    try verify("draft")
    let escaped = try fm.contentsOfDirectory(atPath: outside.path)
    precondition(escaped.isEmpty)
    try write("新建.pdf")
    let fresh = folder.plan(["新建.pdf"], rules: rules)
    precondition(fresh.count == 1 && folder.apply(fresh, undo: false, protected: []) == fresh)
    try write("文档/新建.pdf", "整理后编辑")
    precondition(folder.apply(fresh, undo: true, protected: []).isEmpty)
    try verify("文档/新建.pdf", "整理后编辑")

    // A stable shelf path can change file type underneath a batch. Exercise
    // both the short-list and indexed checks, including default APFS casing.
    let reference = root.appendingPathComponent("held")
    func replaceWithLink(_ target: String) throws {
      try fm.removeItem(at: reference)
      try fm.createSymbolicLink(at: reference, withDestinationURL: file(target))
    }
    for n in [0, 80] {
      let name = "保护\(n).pdf"
      try write(name)
      let move = folder.plan([name], rules: rules)[0]
      let paths = Set([reference.path] + (0..<n).map { root.appendingPathComponent("empty-\($0)").path })
      try Data([1]).write(to: reference)
      let forward = SortFolder.Protection(paths)
      try replaceWithLink(name)
      precondition(!folder.apply(move, undo: false, protection: forward))
      precondition(exists(name) && fm.fileExists(atPath: reference.path))
      try fm.removeItem(at: reference)
      let missing = SortFolder.Protection(paths)
      let alternate = root.appendingPathComponent("HELD")
      try fm.createSymbolicLink(at: alternate, withDestinationURL: file(name))
      if fm.fileExists(atPath: reference.path) {
        precondition(!folder.apply(move, undo: false, protection: missing))
      }
      try fm.removeItem(at: alternate)
      precondition(folder.apply([move], undo: false, protected: []) == [move])
      try Data([2]).write(to: reference)
      let back = SortFolder.Protection(paths)
      try replaceWithLink(move.target)
      precondition(!folder.apply(move, undo: true, protection: back))
      precondition(exists(move.target) && fm.fileExists(atPath: reference.path))
      try fm.removeItem(at: reference)
      precondition(folder.apply([move], undo: true, protected: []) == [move])
    }
    print("PASS · ordinary and missing shelf paths becoming links protect both move and undo")

    // Unrelated writes make this directory hot. Replacing a watched entry,
    // or the destination of a chain, must still invalidate the index.
    let many = (0..<64).map { root.appendingPathComponent("held-\($0)") }
    for url in many { try Data([3]).write(to: url) }
    try write("后续.pdf")
    let candidate = folder.plan(["后续.pdf"], rules: rules)[0]
    for chain in [false, true] {
      if chain {
        try fm.createSymbolicLink(atPath: reference.path, withDestinationPath: many[0].lastPathComponent)
      } else { try Data([0]).write(to: reference) }
      let index = SortFolder.Protection(Set([reference.path] + many.dropFirst().map(\.path)))
      for iteration in 0...3 {
        let file = root.appendingPathComponent("touch-\(chain)-\(iteration)")
        try Data([4]).write(to: file)
        precondition(!index.contains(candidate.stamp, at: "candidate"))
      }
      let changed = chain ? many[0] : reference
      try fm.removeItem(at: changed)
      try fm.createSymbolicLink(at: changed, withDestinationURL: file(candidate.name))
      precondition(!folder.apply(candidate, undo: false, protection: index))
      precondition(exists(candidate.name) && fm.fileExists(atPath: reference.path))
      try fm.removeItem(at: reference)
    }
    print("PASS · hot directory rechecks file replacement and chained symlink targets")

    // A vnode watch alone cannot see an ancestor replaced at the same path.
    for change in ["entry", "parent", "after-unrelated-write"] {
      let shared = root.appendingPathComponent("group-\(change)")
      let scattered = try (0..<40).map { n in
        let dir = shared.appendingPathComponent("dir-\(n)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("missing")
      }
      let index = SortFolder.Protection(Set(scattered.map(\.path)))
      for _ in 0..<2 { precondition(!index.contains(candidate.stamp, at: "candidate")) }
      if change == "after-unrelated-write" {
        try Data([0]).write(to: scattered[1].appendingPathExtension("other"))
        precondition(!index.contains(candidate.stamp, at: "candidate"))
      }
      if change == "parent" {
        try fm.moveItem(at: shared, to: root.appendingPathComponent("old-group"))
        try fm.createDirectory(at: scattered[0].deletingLastPathComponent(), withIntermediateDirectories: true)
      }
      try fm.createSymbolicLink(at: scattered[0], withDestinationURL: file(candidate.name))
      precondition(!folder.apply(candidate, undo: false, protection: index))
      precondition(exists(candidate.name))
    }
    print("PASS · scattered shelf paths detect new links and parent replacement")

    // Each shelf item has a different parent and grandparent. Check several
    // simultaneous writes before replacing an intermediate watched directory.
    let branches = try (0..<40).map { n in
      let dir = root.appendingPathComponent("branch-\(n)/sub")
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      return dir
    }
    let paths = Set(branches.map { $0.appendingPathComponent("reference").path })
    for replaceAncestor in [false, true] {
      let index = SortFolder.Protection(paths)
      precondition(!index.contains(candidate.stamp, at: "candidate"))
      for (n, dir) in branches.enumerated() {
        try Data([1]).write(to: dir.appendingPathComponent("noise-\(replaceAncestor)"))
        if n % 5 == 4 { precondition(!index.contains(candidate.stamp, at: "candidate")) }
      }
      let dir = branches[3]
      if replaceAncestor {
        try fm.moveItem(at: dir.deletingLastPathComponent(), to: root.appendingPathComponent("old-branch"))
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      }
      let link = dir.appendingPathComponent("reference")
      try fm.createSymbolicLink(at: link, withDestinationURL: file(candidate.name))
      precondition(!folder.apply(candidate, undo: false, protection: index))
      try fm.removeItem(at: link)
      precondition(!index.contains(candidate.stamp, at: "candidate"))
    }
    print("PASS · busy nested shelf directories protect late links and ancestor replacements")

    // A stale preview must not modify either the old or the replacement folder.
    try write("原始.pdf")
    let stale = folder.plan(["原始.pdf"], rules: rules)
    precondition(stale.count == 1)
    let old = root.appendingPathComponent("原父目录", isDirectory: true)
    try fm.moveItem(at: parent, to: old)
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    try write("原始.pdf", "替换后")
    precondition((try? folder.names()) == nil)
    precondition(folder.apply(stale, undo: false, protected: []).isEmpty)
    precondition(fm.fileExists(atPath: old.appendingPathComponent("待整理/原始.pdf").path))
    try verify("原始.pdf", "替换后")
    print("FolderRules tests passed")
  }
}
