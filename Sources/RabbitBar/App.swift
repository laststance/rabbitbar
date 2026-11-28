import AppKit
import SwiftUI

/// Owns the rabbit status item and the real popover lifecycle used to measure a visit.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private lazy var model = UsageModel(source: DashboardSession(), chromeSource: ChromeDashboardSource())

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }
        let rabbit = NSImage(systemSymbolName: "hare.fill", accessibilityDescription: nil)
        rabbit?.isTemplate = true
        button.image = rabbit
        if rabbit == nil { button.title = "🐇" }
        button.toolTip = "CodeRabbit usage"
        button.setAccessibilityLabel("CodeRabbit usage")
        button.action = #selector(togglePopover)
        button.target = self
        let content = NSHostingController(rootView: PopoverView(model: model))
        content.sizingOptions = [.preferredContentSize]
        popover.contentViewController = content
        popover.behavior = .transient
        popover.delegate = self

        // Only explicit interactive launches bring a window forward. Login launches remain quiet.
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--sign-in") { model.openDashboard() }
        else if args.contains("--show") { showPopover() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showPopover() }
        return true
    }

    @objc private func togglePopover() {
        if popover.isShown { popover.performClose(nil) }
        else { showPopover() }
    }

    private func showPopover() {
        guard let button = item?.button, !popover.isShown else { return }
        model.willOpen()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// AppKit can terminate from Quit or logout before closing the transient popover.
    func applicationWillTerminate(_ notification: Notification) {
        model.willClose()
        model.didClose()
    }

    func popoverDidShow(_ notification: Notification) { model.didShow() }
    func popoverWillClose(_ notification: Notification) { model.willClose() }
    func popoverDidClose(_ notification: Notification) { model.didClose() }
}

@main enum RabbitBarApp {
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
