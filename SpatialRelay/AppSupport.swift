import AppKit
import SwiftUI

enum AppPreferences {
    static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    /// 单元测试使用独立的偏好域，避免改动正在使用的设置。
    static let store: UserDefaults = isTesting
        ? UserDefaults(suiteName: "local.universal.SpatialRelay.tests")!
        : .standard
}

/// 菜单里打开的独立窗口。关闭后立即释放，平时不占资源。
@MainActor
final class AuxiliaryWindows: NSObject, NSWindowDelegate {
    static let shared = AuxiliaryWindows()
    private var windows: [String: NSWindow] = [:]

    func show<Content: View>(_ title: String, @ViewBuilder content: () -> Content) {
        if windows[title] == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: content()))
            window.title = title
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.delegate = self
            window.center()
            windows[title] = window
        }
        NSApp.activate(ignoringOtherApps: true)
        windows[title]?.makeKeyAndOrderFront(nil)
    }

    func showAbout() {
        let credits = NSAttributedString(
            string: "基于 spatial-relay（MIT 许可）\nhttps://github.com/shevlfs/spatial-relay",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
        )
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits, .applicationName: "Huan"])
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== closing }
    }
}
