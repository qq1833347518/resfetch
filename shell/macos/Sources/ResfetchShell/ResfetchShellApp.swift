import AppKit
import SwiftUI

/// 菜单栏壳的入口。整个壳只有三件事：
/// 1. 找一个没被占用的端口，把 `resfetch serve` 拉起来；
/// 2. 等它真的能连上，再把 WKWebView 指过去；
/// 3. 退出时把子进程带走，不留后台孤儿。
///
/// 后端在 `applicationDidFinishLaunching` 就起，而不是等面板第一次被点开——
/// 否则用户点开菜单栏之前，任务队列根本没在跑，"启动慢半拍"的锅会算在壳头上。
/// 分享面板接收链接、下载完成通知是下一步，不在这版里假装做完。
@main
struct ResfetchShellApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("resfetch", systemImage: "arrow.down.circle") {
            WebPanel(server: delegate.server)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let server = ServerSupervisor()
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        server.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        server.stop()
    }

    /// 实测过一件事：直接 `kill <壳>` 走不到 `applicationWillTerminate`，
    /// 后端会变成占着 8787 的孤儿，下次启动白等一次端口占用。
    /// 所以把 TERM/INT 也接住，先收子进程再退。
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.server.stop()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }
}
