import SwiftUI

struct LiveBadge: View {
  @ObservedObject var live: IslandLive
  var body: some View {
    if !live.failures.isEmpty {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
    } else if live.webFlash != nil {
      Image(systemName: "bell.fill").foregroundStyle(ButtonTheme.current.color)
    } else if live.jobs.isEmpty {
      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    } else {
      Image(systemName: "terminal").foregroundStyle(ButtonTheme.current.color)
    }
    Text(live.badge).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
    Spacer(minLength: 0)
  }
}

struct LiveBoard: View {
  @ObservedObject var model: Model
  @ObservedObject var live: IslandLive
  @State private var metrics = VitalDisplay()
  private func stat(_ title: String, _ value: String, _ icon: String, action: String? = nil) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 4) {
        Image(systemName: icon)
        Text(title)
        if let action {
          Text(action).foregroundStyle(ButtonTheme.current.color)
        }
      }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
      Text(value).font(.system(size: 15, weight: .semibold)).monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.67)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, action == nil ? 12 : 9)
    .accessibilityElement(children: .combine)
  }

  var body: some View {
    VStack(spacing: 12) {
      if model.profile.metrics {
        HStack(spacing: 0) {
          stat("CPU", metrics.cpu, "cpu")
          Divider().frame(height: 30)
          Button {
            model.showingMemory = true
          } label: {
            stat("内存", metrics.memory, "memorychip", action: "详情")
              .frame(height: 54).contentShape(Rectangle())
          }
          .buttonStyle(.plain).disabled(!model.canOpenMemoryOverview)
          .help("查看全机内存、高占用应用和清理轻屿内存")
          .accessibilityLabel("查看内存概览")
          .accessibilityValue("全机内存估算 " + metrics.memory)
          Divider().frame(height: 30)
          stat("网速", metrics.network, "arrow.up.arrow.down")
            .frame(width: model.profile.size == .compact ? 131 : 146)
            .help("以太网和 Wi-Fi 每秒收发量，K 为 KB，M 为 MB")
          Divider().frame(height: 30)
          Button { model.openDiskCleanup() } label: {
            stat("磁盘", metrics.disk?.label ?? "—", "internaldrive", action: "清理")
              .frame(height: 54).contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help((metrics.disk?.detail ?? "暂时无法读取磁盘容量") + "。点击打开磁盘清理。")
          .accessibilityLabel("磁盘清理")
          .accessibilityValue(metrics.disk?.detail ?? "磁盘容量暂不可用")
        }
        .frame(height: 66)
        .shelfSurface()
      }
      if model.profile.timer {
        PomodoroBar(clock: model.pomodoro, pageDuration: model.profile.pageDuration)
      }
      IslandJobsView(model: model, live: live)
    }
    .memoryWindowTask(enabled: model.profile.metrics) {
      guard model.profile.metrics else { return }
      // A hidden interval must not be included in current CPU/network rates.
      let sampler = VitalSampler()
      metrics = VitalDisplay()
      if let first = await sampler.sample(), !Task.isCancelled, model.profile.metrics {
        if metrics != first { metrics = first }
      }
      try? await Task.sleep(for: .milliseconds(350))
      while !Task.isCancelled && model.profile.metrics {
        guard let next = await sampler.sample(), !Task.isCancelled, model.profile.metrics else { return }
        if metrics != next { metrics = next }
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }
}
