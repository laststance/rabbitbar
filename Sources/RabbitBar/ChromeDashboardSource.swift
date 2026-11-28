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
    private let browserIsRunning: (String) -> Bool
    private let browserInstance: (String) -> String?
    private let runScript: ([String]) async throws -> Data
    private let openURL: (URL, URL?) async throws -> Void
    var selectionDefaults: UserDefaults?
    private struct Selection: Codable {
        let instance: String
        let tabID: Int
        let account: String
    }
    private enum Target { case tab(Int?, owner: String?), choose }
    private static let selectionKey = "confirmed-chrome-personal-tab-v1"
    private static let chooseMessage = "Open or select Personal Usage in your intended Chrome profile, then choose Use Current Chrome Tab."
    private static let unidentifiedMessage = "Quit and reopen Google Chrome, then choose Use Current Chrome Tab. You can also choose … → Read Usage From → App Window."
    private static let openFailure = "Couldn’t open Personal Usage. Check your browser and try again."
    private var requiresFreshPick = false

    init(locateBrowser: @escaping (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
         browserIsRunning: @escaping (String) -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty },
         browserInstance: @escaping (String) -> String? = { identifier in
             let applications = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
             guard applications.count == 1, let app = applications.first, let launch = app.launchDate else { return nil }
             return "\(app.processIdentifier):\(launch.timeIntervalSinceReferenceDate.bitPattern)"
         }, runScript: @escaping ([String]) async throws -> Data = { arguments in
             try await BrowserScriptProcess.run(executable: URL(fileURLWithPath: "/usr/bin/osascript"), arguments: arguments)
         }, openURL: @escaping (URL, URL?) async throws -> Void = { url, browser in
             if let browser {
                 _ = try await NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: .init())
             } else if !NSWorkspace.shared.open(url) {
                 throw DashboardError.unavailable("macOS could not open the URL.")
             }
         }) {
        self.locateBrowser = locateBrowser
        self.browserIsRunning = browserIsRunning
        self.browserInstance = browserInstance
        self.runScript = runScript
        self.openURL = openURL
        scripts = Bundle.main.url(forResource: "RabbitBar_RabbitBar", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? Bundle.module
    }

    func read(_ intent: DashboardRead, tabID: Int?) async throws -> PageResult {
        guard locateBrowser(Self.browserID) != nil else {
            throw DashboardError.unavailable("Google Chrome isn’t installed. Choose … → Read Usage From → App Window in RabbitBar, or install Google Chrome.")
        }
        guard let instance = browserInstance(Self.browserID) else {
            // A stopped browser has no document. A running browser with no unique launch cannot establish a tab binding.
            guard browserIsRunning(Self.browserID) else {
                throw DashboardError.unavailable("Open Personal Usage in your signed-in Chrome profile, leave its tab open, then reopen the rabbit.")
            }
            requiresFreshPick = true
            return chooseTab(message: Self.unidentifiedMessage)
        }
        // An explicit selection can replace a closed tab or a binding from an earlier Chrome launch.
        let candidate = intent == .pick ? Target.tab(nil, owner: nil) : target(for: tabID, instance: instance)
        guard case .tab(let pin, let owner) = candidate else { return chooseTab() }
        let data = try await invoke(intent.rawValue, tabID: pin, owner: owner)
        guard var sample = try? JSONDecoder().decode(PageResult.self, from: data) else {
            Self.logger.notice("The Chrome helper returned an unreadable result.")
            throw DashboardError.unavailable("Couldn’t read Personal Usage in Chrome. Open the dashboard and refresh.")
        }
        if sample.state == "unavailable" || sample.state == "loading" {
            throw DashboardError.unavailable(sample.message ?? "Personal Usage is unavailable in Chrome.")
        }
        if sample.state == "ready", (sample.tabID ?? 0) <= 0 {
            throw DashboardError.unavailable("Couldn’t verify the source tab. Open Personal Usage and refresh.")
        }
        guard instance == browserInstance(Self.browserID) else {
            requiresFreshPick = true
            return chooseTab()
        }
        if sample.state == "ready" {
            guard pin == nil || pin == sample.tabID, owner == nil || owner == sample.account else { return chooseTab() }
            // Carry the launch with this exact read, even if an older request completes out of order.
            sample.chromeInstance = instance
        }
        return sample
    }

    /// The coordinator may present a sample only if its Chrome process still owns the selected tab.
    func confirmSelection(_ sample: PageResult, account: String) -> Bool {
        guard let instance = sample.chromeInstance, instance == browserInstance(Self.browserID),
              let id = sample.tabID, id > 0 else {
            requiresFreshPick = true
            return false
        }
        let selection = Selection(instance: instance, tabID: id, account: account)
        guard let bytes = try? JSONEncoder().encode(selection) else { return false }
        selectionDefaults?.set(bytes, forKey: Self.selectionKey)
        requiresFreshPick = false
        return true
    }

    /// A persisted tab ID belongs only to its original Chrome process. Legacy accounts require a fresh choice.
    private func target(for tabID: Int?, instance: String?) -> Target {
        guard !requiresFreshPick else { return .choose }
        guard let defaults = selectionDefaults else { return tabID == nil ? .tab(nil, owner: nil) : .choose }
        let owner = defaults.string(forKey: UsageModel.chromeOwnerKey)
        if defaults.object(forKey: Self.selectionKey) != nil {
            guard let bytes = defaults.data(forKey: Self.selectionKey),
                  let selected = try? JSONDecoder().decode(Selection.self, from: bytes),
                  selected.tabID > 0, !selected.account.isEmpty, selected.instance == instance,
                  owner == nil || owner == selected.account,
                  tabID == nil || tabID == selected.tabID else { return .choose }
            return .tab(selected.tabID, owner: selected.account)
        }
        // A tab number without its original Chrome launch cannot be carried into another process.
        guard tabID == nil, owner == nil, defaults.data(forKey: UsageBrowser.chrome.cacheKey) == nil else { return .choose }
        return .tab(nil, owner: nil)
    }

    private func chooseTab(message: String? = nil) -> PageResult {
        PageResult(state: "chooseTab", account: nil, organization: nil, rate: nil, activity: nil,
                   message: message ?? Self.chooseMessage)
    }

    /// Open the source in the same profile. The normal URL handler also works before Automation is granted.
    func openDashboard(tabID: Int?) async -> DashboardOpen {
        let browser = locateBrowser(Self.browserID)
        // Explicit Open starts the installed browser or hands the official URL to the default browser when absent.
        guard browser != nil, browserIsRunning(Self.browserID) else {
            return await openOfficialURL(in: browser)
        }
        guard let instance = browserInstance(Self.browserID) else {
            requiresFreshPick = true
            return .chooseTab(Self.unidentifiedMessage)
        }
        guard case .tab(let pin, let owner) = target(for: tabID, instance: instance) else {
            return .chooseTab(Self.chooseMessage)
        }
        do {
            let data = try await invoke("open", tabID: pin, owner: owner)
            if String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "opened" {
                return .opened
            }
            // An explicit choice belongs in RabbitBar. A generic URL launch could select another Chrome profile.
            if let result = try? JSONDecoder().decode(PageResult.self, from: data) {
                if result.state == "chooseTab" { return .chooseTab(result.message ?? Self.chooseMessage) }
                if result.state == "unavailable", pin != nil { return .failed(result.message ?? Self.openFailure) }
            }
        } catch {
            if pin != nil { return .failed(error.localizedDescription) }
        }
        // A generic URL may foreground an unrelated profile when the confirmed tab cannot be verified.
        if pin != nil { return .failed(Self.openFailure) }
        return await openOfficialURL(in: browser)
    }

    /// Report whether macOS accepted the explicit URL handoff, including a stopped browser's first launch.
    private func openOfficialURL(in browser: URL?) async -> DashboardOpen {
        do {
            try await openURL(Self.dashboard, browser)
            return .opened
        } catch { return .failed(Self.openFailure) }
    }

    private func invoke(_ action: String, tabID: Int?, owner: String? = nil) async throws -> Data {
        guard let script = scripts.url(forResource: "chromeUsage", withExtension: "js"),
              let reader = scripts.url(forResource: "readUsage", withExtension: "js") else {
            throw DashboardError.unavailable("The Chrome reader is missing. Reinstall RabbitBar.")
        }
        // Waiting for Chrome or macOS consent must never stall the popover's main thread.
        do {
            let arguments = ["-l", "JavaScript", script.path, action, reader.path, String(tabID ?? 0)]
            return try await runScript(arguments + (owner.map { [$0] } ?? []))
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
