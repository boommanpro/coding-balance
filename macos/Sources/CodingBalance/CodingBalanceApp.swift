import AppKit
import SwiftUI

@main
struct CodingBalanceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        // 菜单栏状态项由 AppState 用 AppKit NSStatusItem 创建（最稳定）；
        // 日常打开的「管理」窗口也由 AppState.openManagement 用 AppKit 窗口承载。
        // 这里保留一个同内容的场景来承载应用生命周期，并设置不在启动时自动弹出。
        Window("Coding Balance", id: "management") {
            ManagementView()
                .environmentObject(appState)
                .environmentObject(appState.gateway)
        }
        .handlesExternalEvents(matching: [])
    }
}

/// 菜单栏应用：不显示 Dock 图标
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    /// 菜单栏常驻应用：关闭「管理」窗口后不退出
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
