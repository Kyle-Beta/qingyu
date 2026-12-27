#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/DropIsland-modules"
compile=(swiftc -swift-version 5 -target "$(uname -m)-apple-macos15")
bash Tests/NotarizationTests.sh
"${compile[@]}" Island/ButtonTheme.swift Island/IslandGlass.swift Island/CapturePrivacy.swift Island/CaptureOCR.swift Island/CaptureEditor.swift Island/CaptureExtras.swift Island/PinnedPictures.swift Tests/CaptureEditorTests.swift -o "$work/capture-editor"
"$work/capture-editor"
"${compile[@]}" Island/ReleaseUpdates.swift Tests/ReleaseUpdateTests.swift -o "$work/release-update"
"$work/release-update"
"${compile[@]}" Island/ArchiveTool.swift Island/ReleaseUpdates.swift Island/InstalledUpdate.swift Tests/InstalledUpdateTests.swift -o "$work/install-update"
"$work/install-update"
"${compile[@]}" Island/Shake.swift Tests/ShakeTests.swift -o "$work/shake"
"$work/shake"
"${compile[@]}" Island/WebAlerts.swift Tests/WebAlertTests.swift -o "$work/web-alerts"
"$work/web-alerts"
"${compile[@]}" Island/FolderRules.swift Tests/FolderRulesTests.swift -o "$work/folder-rules"
"$work/folder-rules"
"${compile[@]}" Island/FolderRules.swift Island/Organizer.swift Tests/OrganizerTests.swift -o "$work/organizer"
"$work/organizer"
"${compile[@]}" Island/ClipHistory.swift Tests/ClipTests.swift -o "$work/clips"
"$work/clips"
"${compile[@]}" Island/CapturePrivacy.swift Island/ScreenshotMarkup.swift Tests/ScreenshotMarkupTests.swift -o "$work/markup"
"$work/markup"
"${compile[@]}" Island/ButtonTheme.swift Island/IslandGlass.swift Island/ScreenshotMarkup.swift Island/CapturePrivacy.swift Island/CaptureOCR.swift Island/SnipCapture.swift Tests/SnipCaptureTests.swift -o "$work/snip"
"$work/snip"
for module in File Media Video Archive; do
    source="$module"
    if [ "$module" = File ]; then source=FileTools; fi
    if [ "$module" = Archive ]; then source=ArchiveTool; fi
    "${compile[@]}" "Island/$source.swift" "Tests/${module}Tests.swift" -o "$work/$module"
    "$work/$module"
done
"${compile[@]}" -D PACK_INTEGRATION Island/ArchiveTool.swift Island/PackTool.swift Tests/PackTests.swift -o "$work/pack"
"$work/pack"
"${compile[@]}" -D INTEGRATION Island/*.swift Tests/IslandTests.swift Tests/AcceptTests.swift \
    Tests/*RegressionTests.swift -o "$work/integration"
"$work/integration" "$@" | tee "$work/integration.log"
grep -Fxq "PASS · all integration tests completed" "$work/integration.log"
