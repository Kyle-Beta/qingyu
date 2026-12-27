import SwiftUI

@MainActor
final class Pomodoro: ObservableObject {
  enum State { case idle, running, paused, finished }
  @Published private(set) var state: State = .idle
  @Published private(set) var resting = false
  @Published private(set) var seconds = 1500
  @Published private(set) var rounds = 0
  private var focus = 25, rest = 5
  private var deadline: Date?
  private var timer: Timer?
  private var alarm: Task<Void, Never>?
  var playBeep = {}
  var changed = {}
  var minutes: Int { resting ? rest : focus }
  var label: String { resting ? "休息" : "专注" }
  var time: String { String(format: "%02d:%02d", seconds / 60, seconds % 60) }
  var active: Bool { state != .idle }
  func configure(_ value: Int) {
    guard state == .idle, (1...90).contains(value) else { return }
    if resting { rest = value } else { focus = value }
    seconds = value * 60
  }
  func reset(resting: Bool) {
    alarm?.cancel()
    alarm = nil
    timer?.invalidate()
    timer = nil
    deadline = nil
    self.resting = resting
    state = .idle
    seconds = minutes * 60
    changed()
  }
  func toggle(now: Date = Date()) {
    if state == .running {
      tick(now)
      guard state == .running else { return }
      timer?.invalidate()
      timer = nil
      deadline = nil
      state = .paused
    } else {
      if state == .finished { reset(resting: !resting) }
      deadline = now.addingTimeInterval(Double(seconds))
      state = .running
      let clock = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
        MainActor.assumeIsolated {
          guard let self else {
            timer.invalidate()
            return
          }
          self.tick(Date())
        }
      }
      timer = clock
      RunLoop.main.add(clock, forMode: .common)
    }
    changed()
  }
  func tick(_ now: Date) {
    guard let deadline else { return }
    seconds = max(0, Int(ceil(deadline.timeIntervalSince(now))))
    if seconds == 0 {
      timer?.invalidate()
      timer = nil
      self.deadline = nil
      state = .finished
      if !resting { rounds += 1 }
      playBeep()
      alarm = Task { [weak self] in
        for _ in 0..<2 {
          do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
          guard let self, self.state == .finished else { return }
          self.playBeep()
        }
      }
      changed()
    }
  }
}

extension Pomodoro {
  var symbol: String {
    state == .paused ? "pause.fill" : resting ? "cup.and.saucer.fill" : "timer"
  }
  var symbolColor: Color { ButtonTheme.current.color }
}

struct PomodoroBar: View {
  @ObservedObject var clock: Pomodoro
  let pageDuration: TimeInterval
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: clock.symbol).foregroundStyle(clock.symbolColor)
        .frame(width: 18, height: 18)
      if clock.active {
        Text(clock.label + (clock.state == .finished ? "结束" : clock.state == .paused ? "暂停" : "中"))
      } else {
        Text("番茄钟").fontWeight(.semibold)
        SlidingPicker(title: "番茄钟", first: "专注", second: "休息",
                      isSecond: clock.resting, duration: pageDuration) { resting in
          guard !clock.active else { return }
          clock.reset(resting: resting)
        }
        .help("点按或左右拖动，切换专注和休息")
      }
      Text(clock.time).font(.system(size: 16, weight: .semibold, design: .rounded))
        .monospacedDigit().frame(width: 54)
      if !clock.active {
        Stepper(
          "分钟", value: Binding(get: { clock.minutes }, set: { clock.configure($0) }), in: 1...90
        )
        .labelsHidden().help("调整时长，1 到 90 分钟")
      }
      Spacer(minLength: 0)
      Text("已完成 \(clock.rounds) 轮").foregroundStyle(.secondary)
      if clock.active {
        Button("重置") { clock.reset(resting: false) }.isletLink()
      }
      Button(
        clock.state == .finished
          ? (clock.resting ? "开始专注" : "开始休息")
          : clock.state == .running ? "暂停" : clock.state == .paused ? "继续" : "开始"
      ) {
        clock.toggle()
      }.buttonStyle(.borderedProminent)
    }.font(.system(size: 12, weight: .medium)).controlSize(.small)
      .padding(.horizontal, 12).frame(maxWidth: .infinity).frame(height: 42)
      .shelfSurface()
      .help("番茄钟 · 完成轮数按本次启动统计")
  }
}
