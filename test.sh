#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/DropIsland-modules"
compile=(swiftc -swift-version 5 -target "$(uname -m)-apple-macos15")
# Some systems emit this exact notice once per existing file read from a
# private pasteboard. Keep a sample and the count without obscuring failures.
# Only stderr passes through awk. pipefail propagates the test's exit status.
run_board_test() {
    if [[ "${ISLET_RAW_TEST_LOG:-0}" == 1 ]]; then
        "$@"
        return
    fi
    { "$@" 2>&1 1>&3 | /usr/bin/awk '
        function flush() {
            if (n > 1) print "[AppKit] 上述系统提示共 " n " 次"
            n = 0
            fflush()
        }
        $0 == "sandbox_extension_consume failed: 1 (Operation not permitted)" {
            if (++n == 1) { print; fflush() }
            next
        }
        { flush(); print; fflush() }
        END { flush() }
    ' >&2; } 3>&1
}

# Region isolation diagnostics run after type checking. Generate SIL for
# the real app entry points, including diagnostics with no source location.
"${compile[@]}" -whole-module-optimization -Onone -emit-sil -o /dev/null \
    -warn-concurrency -strict-concurrency=complete -warnings-as-errors Island/*.swift
echo "PASS · app compiles to SIL with complete concurrency checking and no warnings"
"${compile[@]}" Island/LargeFileCleanup.swift Tests/LargeFileCleanupTests.swift -o "$work/large-file-cleanup"
"$work/large-file-cleanup"
bash Tests/NotarizationTests.sh
bash Tests/InstallIdleTests.sh
bash Tests/InstallLatestLocaleTests.sh
"${compile[@]}" Island/PasteboardFiles.swift Island/ButtonTheme.swift Island/IslandGlass.swift Island/CapturePrivacy.swift Island/CaptureOCR.swift Island/CaptureDisplayRouter.swift Island/CaptureEditor.swift Island/CaptureExtras.swift Island/PinnedPictures.swift Tests/CaptureEditorTests.swift -o "$work/capture-editor"
run_board_test "$work/capture-editor"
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
"${compile[@]}" Island/PasteboardFiles.swift Island/ClipHistory.swift Tests/ClipTests.swift -o "$work/clips"
run_board_test "$work/clips"
"${compile[@]}" Island/PasteboardFiles.swift Island/ClipHistory.swift Tests/BoardPropagationTests.swift -o "$work/board-propagation"
run_board_test "$work/board-propagation"
"${compile[@]}" Island/PasteboardFiles.swift Island/CapturePrivacy.swift Island/ScreenshotMarkup.swift Tests/ScreenshotMarkupTests.swift -o "$work/markup"
"$work/markup"
"${compile[@]}" Island/PasteboardFiles.swift Island/ButtonTheme.swift Island/IslandGlass.swift Island/ScreenshotMarkup.swift Island/CapturePrivacy.swift Island/CaptureOCR.swift Island/CaptureDisplayRouter.swift Island/SnipCapture.swift Tests/SnipCaptureTests.swift -o "$work/snip"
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
run_board_test "$work/integration" "$@" | tee "$work/integration.log"
grep -Fxq "PASS · all integration tests completed" "$work/integration.log"
