import SwiftUI

struct LiveBadge: View {
  @ObservedObject var live: IslandLive
  var body: some View {
    if !live.failures.isEmpty {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    } else if live.webFlash != nil {
      Image(systemName: "bell.fill").foregroundStyle(Color(nsColor: .systemBlue))
    } else if live.jobs.isEmpty {
      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    } else {
      Image(systemName: "terminal").foregroundStyle(Color(nsColor: .systemBlue))
    }
    Text(live.badge).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
    Spacer(minLength: 0)
  }
}

struct LiveBoard: View {
  @ObservedObject var model: Model
  @ObservedObject var live: IslandLive
  @State private var metrics = VitalSigns()
  func stat(_ title: String, _ value: String, _ icon: String, _ color: Color) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(title, systemImage: icon).font(.caption).foregroundStyle(Color(nsColor: .labelColor))
      Text(value).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.65)
    }.padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading).frame(height: 62)
      .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
      .accessibilityElement(children: .combine)
  }
  var body: some View {
    VStack(spacing: 8) {
      if model.profile.metrics {
        HStack(spacing: 6) {
          stat("CPU", metrics.cpu, "cpu", Color(nsColor: .systemBlue))
          stat("内存", metrics.memory, "memorychip", .purple).help("活跃、有线和压缩内存合计估算")
          stat("网速", metrics.network, "network", .teal).frame(width: 145).help(
            "以太网和 Wi-Fi 每秒收发量，K 为 KB，M 为 MB")
          if metrics.battery == "—" {
            stat("可用", metrics.space, "internaldrive", .green)
          } else {
            stat("电量", metrics.battery, "bolt.fill", .green)
          }
        }
      }
      if model.profile.timer || model.pomodoro.active { PomodoroBar(clock: model.pomodoro) }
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
