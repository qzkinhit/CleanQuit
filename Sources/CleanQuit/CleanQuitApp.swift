import CoreGraphics
import Foundation
import SwiftUI

@main
enum CleanQuitEntrypoint {
    static func main() {
        let args = CommandLine.arguments

        // Fast (<10ms) fresh-subprocess probe to read live TCC status without SkyLight in-process cache or popups.
        if args.contains("--probe-screen-access") {
            exit(CGPreflightScreenCaptureAccess() ? 0 : 1)
        }

        // Non-interactive LaunchServices diagnostic check for automated verification.
        if let idx = args.firstIndex(of: "--self-check"), idx + 1 < args.count {
            let outPath = args[idx + 1]
            let screenOK = CGPreflightScreenCaptureAccess()
            let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
            let layer0 = list.filter { ($0[kCGWindowLayer as String] as? Int ?? -1) == 0 }
            let named = layer0.filter { ($0[kCGWindowName as String] as? String)?.isEmpty == false }
            let payload: [String: Any] = [
                "bundlePath": Bundle.main.bundlePath,
                "bundleID": Bundle.main.bundleIdentifier ?? "",
                "screenPermissionGranted": screenOK,
                "visibleLayer0Windows": layer0.count,
                "namedVisibleWindows": named.count
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
                try? data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
            }
            exit(0)
        }

        CleanQuitApp.main()
    }
}

struct CleanQuitApp: App {
    @StateObject private var viewModel = CleanerViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(viewModel: viewModel)
        } label: {
            Image(
                systemName: viewModel.recorder.isRecording
                    ? "record.circle.fill"
                    : (viewModel.memorySnapshot.pressureLevel == .critical
                        ? "exclamationmark.triangle.fill"
                        : "power.circle.fill")
            )
        }
        .menuBarExtraStyle(.window)
    }
}
