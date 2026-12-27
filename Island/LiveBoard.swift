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
  @State private var metrics = VitalSigns()
  private func stat(_ title: String, _ value: String, _ icon: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 4) {
        Image(systemName: icon)
        Text(title)
      }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
      Text(value).font(.system(size: 15, weight: .semibold)).monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.67)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 12)
    .accessibilityElement(children: .combine)
  }

  var body: some View {
    VStack(spacing: 12) {
      if model.profile.metrics {
        HStack(spacing: 0) {
          stat("CPU", metrics.cpu, "cpu")
          Divider().frame(height: 30)
          stat("内存", metrics.memory, "memorychip").help("活跃、有线和压缩内存合计估算")
          Divider().frame(height: 30)
          stat("网速", metrics.network, "arrow.up.arrow.down")
            .frame(width: model.profile.size == .compact ? 131 : 146)
            .help("以太网和 Wi-Fi 每秒收发量，K 为 KB，M 为 MB")
          Divider().frame(height: 30)
          if metrics.battery == "—" {
            stat("可用", metrics.space, "internaldrive")
          } else {
            stat("电量", metrics.battery, "bolt.fill")
          }
        }
        .frame(height: 66)
        .shelfSurface()
      }
      if model.profile.timer || model.pomodoro.active {
        PomodoroBar(clock: model.pomodoro, pageDuration: model.profile.pageDuration)
      }
      IslandJobsView(model: model, live: live)
    }.task(id: model.profile.metrics) {
      guard model.profile.metrics else { return }
      metrics.sample()
      try? await Task.sleep(for: .milliseconds(350))
      while !Task.isCancelled {
        metrics.sample()
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }
}
