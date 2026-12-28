#!/bin/bash
# Opt-in actual LaunchServices test. Uses a disposable local fixture with a
# different bundle identifier, no Islet data, and a bounded lifetime.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
compile=(swiftc -swift-version 5 -target "$(uname -m)-apple-macos15")
app="$work/UpdateFixture.app"
mkdir -p "$app/Contents/MacOS" "$work/Stage"
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.kyle.IsletUpdateSmokeFixture</string>
<key>CFBundleName</key><string>UpdateFixture</string>
<key>CFBundleExecutable</key><string>UpdateFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>3.0.7</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
cat >"$work/Fixture.swift" <<'SWIFT'
import AppKit
import Foundation
@main
@MainActor
final class Fixture: NSObject, NSApplicationDelegate {
  static func main() {
    let args = CommandLine.arguments
    if args.count == 4, args[1] == "--fixture-helper" {
      Task {
        let target = URL(fileURLWithPath: args[2])
        let stage = URL(fileURLWithPath: args[3])
        let missing = InstalledUpdate.Prepared(target: target.appendingPathExtension("missing"),
          stage: stage, version: "3.0.7")
        guard await InstalledUpdate.testLaunch(missing) == .stopped else {
          print("FAIL · missing application should stop")
          exit(1)
        }
        let update = InstalledUpdate.Prepared(target: target, stage: stage, version: "3.0.7")
        // The helper is running the old bundle's executable. This exercises
        // the same actual bundle swap followed by LaunchServices restart.
        guard InstalledUpdate.swap(update.target, update.candidate) else {
          print("FAIL · could not swap isolated fixture bundles")
          exit(1)
        }
        guard await InstalledUpdate.testLaunch(update) == .ready else {
          print("FAIL · LaunchServices did not deliver a matching live PID/version acknowledgement")
          exit(1)
        }
        print("PASS · headless old-bundle helper swapped an isolated app and verified the new live PID/version")
        try? await Task.sleep(for: .seconds(5))
        exit(0)
      }
      RunLoop.main.run()
      fatalError("Headless helper run loop exited prematurely")
    }
    let app = NSApplication.shared
    let fixture = Fixture()
    app.delegate = fixture
    app.setActivationPolicy(.accessory)
    app.run()
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    let args = CommandLine.arguments
    if args.count == 3, args[1] == "--qingyu-update-ready" {
      let ready = URL(fileURLWithPath: args[2]).appendingPathComponent("ready")
      if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
        try? InstalledUpdate.launchAcknowledgement(pid: getpid(), version: version)
          .write(to: ready, options: .withoutOverwriting)
      }
    }
    // Never keep the fixture around after the smoke test.
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
      NSApp.terminate(nil)
    }
  }
}
SWIFT
"${compile[@]}" -D UPDATE_QA Island/ArchiveTool.swift Island/ReleaseUpdates.swift Island/InstalledUpdate.swift "$work/Fixture.swift" -o "$app/Contents/MacOS/UpdateFixture"
# The test bundle is created locally and signed only for this disposable QA.
codesign --force --sign - "$app"
ditto "$app" "$work/Stage/轻屿.app"
plutil -replace CFBundleShortVersionString -string 3.0.6 "$app/Contents/Info.plist"
codesign --force --sign - "$app"
"$app/Contents/MacOS/UpdateFixture" --fixture-helper "$app" "$work/Stage"
