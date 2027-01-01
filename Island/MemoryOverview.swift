import SwiftUI

struct MemoryOverview: View {
  @ObservedObject var model: Model
  @State private var snapshot: MemorySnapshot?

  @FocusState private var searching: Bool
  @State private var revision = 0
  @State private var confirmation: MemoryAppControl.Target?
  @State private var activeRequest: MemoryAppControl.Target?
  @State private var pendingTask: Task<Void, Never>?
  private var browser: MemoryBrowser { model.memoryBrowser }

  private var sampling: Bool { model.showingMemory && model.canCleanMemory }

  var body: some View {
    detail
      .memoryWindowTask(enabled: sampling, revision: revision, priority: .utility, changed: { visible in
        if !visible {
          snapshot = nil
          confirmation = nil
          pendingTask?.cancel()
          pendingTask = nil
          activeRequest = nil
          browser.reset()
          model.memoryExits.conceal()
        }
      }) {
        let sampler = MemorySampler()
        while !Task.isCancelled && sampling {
          let all = browser.requiresAll || browser.holdingOrder || !browser.selected.isEmpty
          guard let next = await sampler.sample(all: all), !Task.isCancelled, sampling else { return }
          // The user may have selected a row while a top-ten read was in flight.
          if next.hasMore && !all && (browser.requiresAll || browser.holdingOrder || !browser.selected.isEmpty) {
            continue
          }
          browser.reconcile(next.applications)
          snapshot = next
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
      }
      .onChange(of: browser.requiresAll) { revision += 1 }
      .alert("强制退出「\(confirmation?.name ?? "")」？", isPresented: Binding(
        get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
      ), presenting: confirmation) { target in
        Button("取消", role: .cancel) {}.keyboardShortcut(.defaultAction)
        Button("强制退出", role: .destructive) { quit(target, mode: .forceConfirmed) }
      } message: { _ in
        Text("未保存的更改可能丢失。如果应用仍有响应，建议先正常退出。")
      }
  }

  private func quit(_ target: MemoryAppControl.Target, mode: MemoryAppControl.Mode) {
    guard activeRequest == nil, browser.selected.isEmpty, sampling, model.canOpenMemoryOverview,
      MemorySessionMonitor.shared.active, let snapshot else { return }
    guard snapshot.applications.contains(where: { $0.quitTarget == target }) else {
      browser.message = "应用列表已变化，请重新选择。"
      return
    }
    pendingTask?.cancel()
    model.memoryExits.dismissResult()
    activeRequest = target
    browser.message = "正在等待「\(target.name)」退出…"
    pendingTask = Task { @MainActor in
      guard !Task.isCancelled, sampling, model.canOpenMemoryOverview, MemorySessionMonitor.shared.active,
        activeRequest == target else {
        if !Task.isCancelled { activeRequest = nil; browser.message = "" }
        return
      }
      let result = await MemoryAppControl.request(target, mode: mode)
      guard !Task.isCancelled, activeRequest == target else { return }
      activeRequest = nil
      browser.message = result.text(name: target.name, mode: mode)
      revision += 1
      do { try await Task.sleep(for: .seconds(6)) } catch { return }
      browser.message = ""
    }
  }

  private var detail: some View {
    let cleanup = model.memoryCleanup
    return VStack(spacing: 8) {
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
        Button(cleanup.running ? "正在清理…" : "清理轻屿缓存") {
          browser.message = ""
          model.runStatusAction(.cleanMemory)
        }
          .buttonStyle(.bordered).disabled(!model.canCleanMemory || activeRequest != nil || !browser.selected.isEmpty)
          .accessibilityLabel(cleanup.running ? "正在清理轻屿缓存" : "清理轻屿缓存")
          .help("释放轻屿的空闲内存与可重建缓存，保留历史、草稿和文件。")
      }.frame(height: 24).lineLimit(1).minimumScaleFactor(0.85)
      if let snapshot {
        if let system = snapshot.system { breakdown(system) }
        else { Text("暂时无法读取全机内存").foregroundStyle(.secondary).frame(height: 44) }
        let rows = browser.rows(in: snapshot.applications)
        let loading = browser.requiresAll && snapshot.hasMore
        controls(snapshot, count: rows.count, loading: loading)
        if loading {
          ProgressView("正在读取全部应用…").controlSize(.small).frame(maxHeight: .infinity)
        } else if rows.isEmpty {
          VStack(spacing: 6) {
            Text(browser.filtering ? "没有匹配的应用" : "暂时没有可显示的应用").foregroundStyle(.secondary)
            if browser.filtering {
              Button("清除筛选") { browser.clearFilters() }.isletLink()
            }
          }.frame(maxHeight: .infinity)
        } else {
          let largest = rows.map(\.app.bytes).max() ?? 1
          ScrollView {
            LazyVStack(spacing: 0) {
              ForEach(rows) { row in application(row.app, stale: row.stale, largest: largest) }
            }
          }.scrollHint().scrollBounceBehavior(.basedOnSize)
            .onHover { inside in
              if inside { browser.hold(rows) } else { browser.release() }
            }
            .id(BrowseMode(term: browser.query, onlyQuittable: browser.onlyQuittable, all: browser.showAll))
        }
      } else {
        ProgressView("正在读取内存…").controlSize(.small).frame(maxHeight: .infinity)
      }
    }.font(.system(size: 12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }

  private struct BrowseMode: Hashable {
    let term: String
    let onlyQuittable: Bool
    let all: Bool
  }

  private func controls(_ snapshot: MemorySnapshot, count: Int, loading: Bool) -> some View {
    @Bindable var browser = browser
    return HStack(spacing: 9) {
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索应用或 PID", text: $browser.query)
          .textFieldStyle(.plain).focused($searching)
          .onChange(of: browser.focusRequest) { searching = true }
        if !browser.query.isEmpty {
          Button {
            browser.query = ""
            searching = true
          } label: {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
          }.buttonStyle(.plain).accessibilityLabel("清除应用搜索")
        } else if !searching {
          Text("⌘F").foregroundStyle(.secondary).font(.caption)
        }
      }.padding(.horizontal, 8).frame(height: 26).shelfSurface(focused: searching)
        .help("搜索全部应用，输入名称或完整进程号。更改搜索词会取消勾选。")
      Toggle("仅可退出", isOn: $browser.onlyQuittable)
        .toggleStyle(.checkbox).controlSize(.small).fixedSize()
        .help("只显示可正常退出的应用。切换筛选会取消勾选。")
      Text(loading ? "…" : "\(count) 项").foregroundStyle(.secondary).monospacedDigit()
        .help(snapshot.skipped > 0 ? "无法读取 \(snapshot.skipped) 个应用，已跳过" : "当前显示的应用数量")
      if !browser.filtering && (browser.showAll || snapshot.hasMore || snapshot.applications.count > 10) {
        Button(browser.showAll ? "只看前 10" : "查看全部") { browser.showAll.toggle() }.isletLink()
      }
    }.lineLimit(1)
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

  private func application(_ row: MemorySnapshot.Application, stale: Bool, largest: UInt64) -> some View {
    let value = row.bytes >= 1_073_741_824
      ? SystemMemory.gigabytes(row.bytes) : MemoryCleanup.size(row.bytes)
    let main = "PID \(row.id) · 主进程 " + MemoryCleanup.size(row.mainBytes)
    let details = row.childCount > 0
      ? main + "\n\(row.childCount) 个辅助进程 " + MemoryCleanup.size(row.bytes - row.mainBytes)
      : main
    let selected = row.quitTarget.map(browser.isSelected) == true && !stale
    return HStack(spacing: 6) {
      if let target = row.quitTarget, !stale {
        Toggle(isOn: Binding(
          get: { browser.isSelected(target) },
          set: { value in
            guard sampling, activeRequest == nil, model.canOpenMemoryOverview,
              value != browser.isSelected(target) else { return }
            browser.message = ""
            browser.toggle(target)
          }
        )) { Text("选择 " + row.name) }
          .labelsHidden().toggleStyle(.checkbox).controlSize(.small)
          .frame(width: 18, height: 24).contentShape(Rectangle())
          .accessibilityLabel("选择 " + row.name)
          .help("勾选后可一起正常退出多个应用")
          .disabled(activeRequest != nil || !sampling || !model.canOpenMemoryOverview)
      } else {
        Color.clear.frame(width: 18, height: 24).accessibilityHidden(true)
      }
      Group {
        if let icon = row.icon { Image(nsImage: icon).resizable() }
        else { Image(systemName: "app").foregroundStyle(.secondary) }
      }.frame(width: 20, height: 20).accessibilityHidden(true)
      Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading).help(row.name + "\n" + details)
      if row.childCount > 0 {
        Text("+\(row.childCount)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          .padding(.horizontal, 5).padding(.vertical, 2).background(.primary.opacity(0.07), in: Capsule())
          .help(details).accessibilityLabel(details)
      }
      ProgressView(value: Double(row.bytes), total: Double(largest))
        .progressViewStyle(.linear).controlSize(.small).tint(ButtonTheme.current.color)
        .frame(width: model.profile.size == .compact ? 42 : 70)
        .accessibilityHidden(true).help("相对于列表中占用最高的应用")
      Text(value).monospacedDigit().frame(width: 74, alignment: .trailing)
        .help(details).accessibilityHint(details)
      if stale {
        Text("已变化").font(.caption).frame(width: 57, alignment: .trailing)
          .help("应用已退出或状态已变化，移开指针后更新列表")
      } else if let target = row.quitTarget {
        Menu {
          Button("正常退出") { quit(target, mode: .normal) }
          Divider()
          Button("强制退出…", role: .destructive) { confirmation = target }
        } label: {
          Text(activeRequest == target ? "退出中" : "退出")
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible)
        .fixedSize().frame(width: 57, alignment: .trailing)
        .disabled(activeRequest != nil || !sampling || !model.canOpenMemoryOverview || !browser.selected.isEmpty)
        .accessibilityLabel("退出应用 " + row.name)
        .help("正常退出「\(row.name)」，或确认后强制退出")
      } else {
        Text(row.id == getpid() ? "轻屿自身" : "只读").font(.caption).foregroundStyle(.secondary)
          .frame(width: 57, alignment: .trailing)
          .help("仅可退出当前用户在应用程序目录运行的普通应用。轻屿、系统关键应用和后台服务保留运行。")
      }
    }
    .frame(height: 30).padding(.horizontal, 3)
    .background(ButtonTheme.current.color.opacity(selected ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 7))
    .opacity(stale ? 0.55 : 1)
    .accessibilityElement(children: .contain)
  }
}

struct MemoryFooter: View {
  let model: Model
  @State private var showingDetails = false

  var body: some View {
    let cleanup = model.memoryCleanup
    let browser = model.memoryBrowser
    let exits = model.memoryExits
    HStack(spacing: 7) {
      if exits.running {
        ProgressView().controlSize(.mini)
        Text("正在退出 \(exits.count) 个应用并测量可用内存…")
        Spacer()
      } else if !browser.selected.isEmpty {
        MemorySelectionBar(model: model)
      } else if cleanup.running {
        ProgressView().controlSize(.mini)
        Text("正在清理轻屿缓存…")
        Spacer()
      } else if !browser.message.isEmpty {
        Text(browser.message).lineLimit(1).truncationMode(.middle)
          .help(browser.message).accessibilityLabel(browser.message)
        Spacer(minLength: 0)
        Button { browser.message = "" } label: { Image(systemName: "xmark") }
          .buttonStyle(.plain).accessibilityLabel("关闭提示")
      } else if exits.showingResult, let result = exits.last {
        Text(result.status + " · " + result.change).monospacedDigit()
          .foregroundStyle(.primary).help("全机可用内存也会受其他应用活动影响")
        Spacer(minLength: 0)
        MemoryExitDetails(result: result, title: "退出详情")
        Button { exits.dismissResult() } label: {
          Image(systemName: "xmark").frame(width: 18, height: 18)
        }.buttonStyle(.plain).help("关闭退出结果").accessibilityLabel("关闭退出结果")
      } else {
        if cleanup.showingResult, let report = cleanup.last {
          Image(systemName: "checkmark.circle").foregroundStyle(ButtonTheme.current.color)
          Text(report.notice).monospacedDigit().help(report.cacheSummary)
          Spacer(minLength: 0)
        } else {
          Text(browser.holdingOrder ? "移开鼠标重新排序" : "勾选应用可批量退出")
            .help("每 2 秒更新一次，含能确认归属的辅助进程。只对勾选的应用请求正常退出。")
          Spacer(minLength: 0)
          if let result = exits.last {
            MemoryExitDetails(result: result, title: "上次退出")
          } else {
            Text("每 2 秒更新")
          }
        }
        if let report = cleanup.last {
          Button(cleanup.showingResult ? "查看详情" : "上次清理") { showingDetails.toggle() }
            .isletLink()
            .popover(isPresented: $showingDetails, arrowEdge: .top) {
              VStack(alignment: .leading, spacing: 8) {
                Text("轻屿缓存清理").font(.headline)
                Text(report.comparison).font(.system(size: 16, weight: .medium)).monospacedDigit()
                Text(report.summary).fontWeight(.medium)
                Divider()
                Text(report.cacheSummary)
                Text("占用会随应用活动波动，分配器回收量与净变化不能相加。")
                  .foregroundStyle(.secondary)
              }.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .frame(width: 260, alignment: .leading).padding(16)
            }
          if cleanup.showingResult {
            Button { cleanup.dismissResult() } label: {
              Image(systemName: "xmark").frame(width: 18, height: 18)
            }.buttonStyle(.plain).help("关闭清理结果").accessibilityLabel("关闭清理结果")
          }
        }
      }
    }.lineLimit(1).minimumScaleFactor(0.85)
  }
}
