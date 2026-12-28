import SwiftUI

struct MemoryOverview: View {
  @ObservedObject var model: Model
  @State private var snapshot: MemorySnapshot?

  private var sampling: Bool { model.showingMemory && !model.memoryCleanup.running }

  var body: some View {
    MemoryDetail(model: model, snapshot: snapshot)
      .memoryWindowTask(enabled: sampling, priority: .utility, changed: { visible in
        if !visible { snapshot = nil }
      }) {
        let sampler = MemorySampler()
        while !Task.isCancelled && sampling {
          guard let next = await sampler.sample(), !Task.isCancelled, sampling else { return }
          snapshot = next
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
      }
  }
}

struct MemoryDetail: View {
  @ObservedObject var model: Model
  let snapshot: MemorySnapshot?
  @State private var activeRequest: MemoryAppControl.Target?
  @State private var feedback = ""

  var body: some View {
    let cleanup = model.memoryCleanup
    VStack(spacing: 10) {
      HStack(spacing: 8) {
        Button { model.showingMemory = false } label: {
          Label("实时", systemImage: "chevron.left")
        }.isletLink().help("返回实时面板  Esc")
        Divider().frame(height: 13)
        Text("内存概览").font(.system(size: 14, weight: .semibold))
        Spacer(minLength: 0)
        if let own = snapshot?.own {
          Text("轻屿 " + MemoryCleanup.size(own)).monospacedDigit().foregroundStyle(.secondary)
            .help("轻屿当前占用").accessibilityLabel("轻屿占用 " + MemoryCleanup.size(own))
        }
        Button(cleanup.running ? "正在清理…" : "清理轻屿内存") { model.runStatusAction(.cleanMemory) }
          .buttonStyle(.borderedProminent).disabled(cleanup.running)
          .accessibilityLabel(cleanup.running ? "正在清理轻屿内存" : "清理轻屿内存")
          .help("释放轻屿的空闲内存与可重建缓存，保留历史、草稿和文件。")
      }.frame(height: 24).lineLimit(1).minimumScaleFactor(0.85)
      if let snapshot {
        if let system = snapshot.system { breakdown(system) }
        else { Text("暂时无法读取全机内存").foregroundStyle(.secondary).frame(height: 44) }
        HStack {
          Text("高占用应用").fontWeight(.semibold)
          if !snapshot.applications.isEmpty {
            Text("前 \(snapshot.applications.count) 项").font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          if snapshot.skipped > 0 {
            Text("已跳过 \(snapshot.skipped) 个不可读取的应用").font(.caption).foregroundStyle(.secondary)
          }
        }
        if let largest = snapshot.applications.first {
          ScrollView {
            VStack(spacing: 0) {
              ForEach(snapshot.applications) { row in application(row, largest: largest.bytes) }
            }
          }.scrollHint().scrollBounceBehavior(.basedOnSize)
        } else {
          Text("暂时没有可显示的应用").foregroundStyle(.secondary).frame(maxHeight: .infinity)
        }
      } else {
        ProgressView("正在读取内存…").controlSize(.small).frame(maxHeight: .infinity)
      }
      if !feedback.isEmpty {
        Text(feedback).font(.caption).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading).lineLimit(2)
      }
    }.font(.system(size: 12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  private func confirmForce(_ target: MemoryAppControl.Target) {
    guard model.showingMemory, activeRequest == nil else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "强制退出「\(target.name)」？"
    alert.informativeText = "强制退出可能丢失未保存的数据。建议优先正常退出。"
    alert.addButton(withTitle: "取消").keyEquivalent = "\r"
    let action = alert.addButton(withTitle: "强制退出")
    action.hasDestructiveAction = true
    action.keyEquivalent = ""
    alert.window.level = .popUpMenu
    NSApp.activate(ignoringOtherApps: true)
    if alert.runModal() == .alertSecondButtonReturn {
      quit(target, mode: .forceConfirmed)
    }
  }

  private func quit(_ target: MemoryAppControl.Target, mode: MemoryAppControl.Mode) {
    guard model.showingMemory, activeRequest == nil else { return }
    activeRequest = target
    feedback = "正在请求退出「\(target.name)」…"
    Task { @MainActor in
      let result = await MemoryAppControl.request(target, mode: mode)
      activeRequest = nil
      feedback = result.text(name: target.name, mode: mode)
    }
  }

  private func breakdown(_ system: SystemMemory) -> some View {
    let gb = SystemMemory.gigabytes
    let parts: [(String, UInt64, Color)] = [
      ("应用", system.applications, ButtonTheme.current.color),
      ("固定", system.wired, .teal), ("压缩", system.compressed, .orange),
    ]
    return VStack(spacing: 7) {
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Text("已用约")
        Text(gb(system.used)).font(.system(size: 16, weight: .semibold))
        Text("/ " + gb(system.total)).foregroundStyle(.secondary)
        Text("· \(system.percent)%").fontWeight(.semibold)
        Spacer(minLength: 4)
        Text("可用约 " + gb(system.available)).foregroundStyle(.secondary)
      }
      GeometryReader { proxy in
        HStack(spacing: 0) {
          ForEach(parts.indices, id: \.self) { index in
            parts[index].2.frame(width: proxy.size.width * CGFloat(parts[index].1) / CGFloat(system.total))
          }
        }
      }.frame(height: 7).background(.primary.opacity(0.1)).clipShape(Capsule())
        .accessibilityHidden(true)
      HStack(spacing: 6) {
        ForEach(parts.indices, id: \.self) { index in
          if index > 0 { Spacer(minLength: 0) }
          Circle().fill(parts[index].2).frame(width: 7, height: 7)
          Text(parts[index].0 + " " + gb(parts[index].1))
        }
      }.font(.system(size: 11)).foregroundStyle(.secondary)
    }
    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.83)
    .padding(.horizontal, 12).padding(.vertical, 10).shelfSurface()
    .accessibilityElement(children: .combine)
    .help("全机估算。已用包含应用、固定和压缩内存。可用包含可回收的文件缓存。")
  }

  private func application(_ row: MemorySnapshot.Application, largest: UInt64) -> some View {
    let value = row.bytes >= 1_073_741_824
      ? SystemMemory.gigabytes(row.bytes) : MemoryCleanup.size(row.bytes)
    return HStack(spacing: 8) {
      Group {
        if let icon = row.icon { Image(nsImage: icon).resizable() }
        else { Image(systemName: "app").foregroundStyle(.secondary) }
      }.frame(width: 20, height: 20).accessibilityHidden(true)
      Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading).help(row.name)
      ProgressView(value: Double(row.bytes), total: Double(largest))
        .progressViewStyle(.linear).controlSize(.small).tint(ButtonTheme.current.color)
        .frame(width: model.profile.size == .compact ? 52 : 84)
        .accessibilityHidden(true).help("相对于列表中占用最高的应用")
      Text(value).monospacedDigit().frame(width: 74, alignment: .trailing)
      if let target = row.quitTarget {
        Menu {
          Button("正常退出") { quit(target, mode: .normal) }
          Button("强制退出…", role: .destructive) { confirmForce(target) }
        } label: {
          Text(activeRequest?.matches(target) == true ? "退出中" : "退出")
            .font(.system(size: 11, weight: .medium))
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible)
        .fixedSize().disabled(activeRequest != nil || model.memoryCleanup.running)
        .accessibilityLabel("退出应用 " + row.name)
        .help("正常退出或确认后强制退出")
        .frame(width: 56, alignment: .trailing)
      } else {
        Text("受保护").font(.system(size: 10)).foregroundStyle(.secondary)
          .frame(width: 56, alignment: .trailing)
          .help("仅允许关闭应用程序目录中当前用户运行的普通应用。系统关键应用、后台进程及轻屿不可操作。")
      }
    }
    .frame(height: 29).padding(.horizontal, 5)
    .accessibilityElement(children: .contain)
  }
}
