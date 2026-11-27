import AppKit
import OSLog

/// Reads a fresh Personal Usage page inside the user's existing Chrome profile.
/// Browser extensions, including the passkey provider, stay in charge of sign-in.
@MainActor final class ChromeDashboardSource: UsageSource {
    var onDashboardReady: (() -> Void)?
    var onIdentityInvalidated: (() -> Void)?

    private static let browserID = "com.google.Chrome"
    private static let dashboard = URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!
    private static let logger = Logger(subsystem: "io.laststance.RabbitBar", category: "Chrome")
    private let scripts: Bundle
    private let locateBrowser: (String) -> URL?

    init(locateBrowser: @escaping (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) {
        self.locateBrowser = locateBrowser
        scripts = Bundle.main.url(forResource: "RabbitBar_RabbitBar", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? Bundle.module
    }

    func read(_ intent: DashboardRead, tabID: Int?) async throws -> PageResult {
        guard locateBrowser(Self.browserID) != nil else {
            throw DashboardError.unavailable("Google Chrome isn’t installed. Choose … → Read Usage From → App Window in RabbitBar, or install Google Chrome.")
        }
        let data = try await invoke(intent.rawValue, tabID: tabID)
        guard let sample = try? JSONDecoder().decode(PageResult.self, from: data) else {
            Self.logger.notice("The Chrome helper returned an unreadable result.")
            throw DashboardError.unavailable("Couldn’t read Personal Usage in Chrome. Open the dashboard and refresh.")
        }
        if sample.state == "unavailable" || sample.state == "loading" {
            // Only locally defined recovery instructions are logged. Account and usage fields stay private.
            Self.logger.notice("Chrome reading unavailable: \(sample.message ?? "loading", privacy: .private)")
            throw DashboardError.unavailable(sample.message ?? "Personal Usage is unavailable in Chrome.")
        }
        if sample.state == "ready", (sample.tabID ?? 0) <= 0 {
            throw DashboardError.unavailable("Couldn’t verify the source tab. Open Personal Usage and refresh.")
        }
        return sample
    }

    /// Open the source in the same profile. The normal URL handler also works before Automation is granted.
    func openDashboard(tabID: Int?) {
        Task {
            guard let browser = locateBrowser(Self.browserID) else {
                // An explicit request to visit the official page still works in the default browser.
                NSWorkspace.shared.open(Self.dashboard)
                return
            }
            if !NSRunningApplication.runningApplications(withBundleIdentifier: Self.browserID).isEmpty,
               let data = try? await invoke("open", tabID: tabID),
               String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "opened" {
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            _ = try? await NSWorkspace.shared.open([Self.dashboard], withApplicationAt: browser, configuration: configuration)
        }
    }

    private func invoke(_ action: String, tabID: Int?) async throws -> Data {
        guard let script = scripts.url(forResource: "chromeUsage", withExtension: "js"),
              let reader = scripts.url(forResource: "readUsage", withExtension: "js") else {
            throw DashboardError.unavailable("The Chrome reader is missing. Reinstall RabbitBar.")
        }
        // Waiting for Chrome or macOS consent must never stall the popover's main thread.
        do {
            return try await BrowserScriptProcess.run(executable: URL(fileURLWithPath: "/usr/bin/osascript"),
                arguments: ["-l", "JavaScript", script.path, action, reader.path, String(tabID ?? 0)])
        } catch is CancellationError { throw CancellationError() }
        catch BrowserScriptProcess.Failure.timedOut {
            Self.logger.notice("The Chrome helper exceeded its deadline.")
            throw DashboardError.unavailable("Google Chrome took too long to respond. Open Personal Usage and refresh.")
        } catch {
            Self.logger.notice("The Chrome helper exited without a reading.")
            throw DashboardError.unavailable("Check Google Chrome access in System Settings → Privacy & Security → Automation.")
        }
    }
}
