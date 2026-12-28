#!/bin/bash
# Opt-in real AppKit smoke test. Creates only a disposable local fixture
# with its own identity, and never closes any existing application.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p "$HOME/Applications"
work="$(mktemp -d "$HOME/Applications/.islet-memory-smoke.XXXXXXXX")"
scratch="$(mktemp -d)"
app="$work/MemoryExitFixture.app"
cleanup() {
  # If a failed test leaves the fixture running, do not delete its bundle.
  if ! /bin/ps -U "$(id -u)" -xww -o comm= | grep -Fx "$app/Contents/MacOS/MemoryExitFixture" >/dev/null; then
    rm -rf -- "$work"
  else
    echo "Test fixture remains at $app" >&2
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS"
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.islet.qa.memoryexitfixture</string>
<key>CFBundleExecutable</key><string>MemoryExitFixture</string>
<key>CFBundleName</key><string>MemoryExitFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
cat >"$scratch/Fixture.swift" <<'SWIFT'
import AppKit
@main
@MainActor
final class Fixture: NSObject, NSApplicationDelegate {
  static func main() {
    let app = NSApplication.shared
    let fixture = Fixture()
    app.delegate = fixture
    app.setActivationPolicy(.regular)
    app.run()
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    CommandLine.arguments.contains("--refuse") ? .terminateCancel : .terminateNow
  }
}
SWIFT
cat >"$scratch/Smoke.swift" <<'SWIFT'
import AppKit
@main
@MainActor
struct Smoke {
  static func main() async throws {
    let location = URL(fileURLWithPath: CommandLine.arguments[1])
    func start(_ args: [String]) async throws -> NSRunningApplication {
      let config = NSWorkspace.OpenConfiguration()
      config.createsNewApplicationInstance = true
      config.activates = false
      config.arguments = args
      let app = try await NSWorkspace.shared.openApplication(at: location, configuration: config)
      precondition(app.bundleIdentifier == "local.islet.qa.memoryexitfixture")
      precondition(app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path ==
        location.standardizedFileURL.resolvingSymlinksInPath().path)
      return app
    }
    func identity(_ app: NSRunningApplication) async -> MemoryAppControl.Target {
      for _ in 0..<40 {
        if let target = MemoryAppControl.target(app, name: "MemoryExitFixture") { return target }
        try? await Task.sleep(for: .milliseconds(100))
      }
      fatalError("Could not confirm test fixture identity")
    }
    let graceful = try await start([])
    defer { if !graceful.isTerminated { _ = graceful.forceTerminate() } }
    let normalTarget = await identity(graceful)
    let normal = await MemoryAppControl.request(normalTarget, mode: .normal)
    precondition(normal == .exited && graceful.isTerminated)
    let stubborn = try await start(["--refuse"])
    defer { if !stubborn.isTerminated { _ = stubborn.forceTerminate() } }
    let forceTarget = await identity(stubborn)
    let stale = await MemoryAppControl.request(normalTarget, mode: .forceConfirmed)
    precondition(stale == .unavailable && !stubborn.isTerminated)
    let asked = await MemoryAppControl.request(forceTarget, mode: .normal)
    precondition((asked == .requested || asked == .refused) && !stubborn.isTerminated)
    let forced = await MemoryAppControl.request(forceTarget, mode: .forceConfirmed)
    precondition(forced == .exited && stubborn.isTerminated)
    print("PASS · actual AppKit normal exit, refused quit without auto force, explicit isolated force, stale identity rejected")
  }
}
SWIFT
compile=(swiftc -swift-version 5 -target "$(uname -m)-apple-macos15")
"${compile[@]}" -parse-as-library "$scratch/Fixture.swift" -o "$app/Contents/MacOS/MemoryExitFixture"
codesign --force --sign - "$app"
"${compile[@]}" Island/MemoryUsage.swift Island/MemoryAppControl.swift "$scratch/Smoke.swift" -o "$scratch/smoke"
"$scratch/smoke" "$app"
