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
