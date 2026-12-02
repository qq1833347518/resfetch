import SwiftUI
import WebKit

/// 菜单栏面板：状态一行 + WebView 一块。
/// 面板本身不做业务，所有按钮最终都是打给 `127.0.0.1:<port>` 的那份 Web UI。
struct WebPanel: View {
    @ObservedObject var server: ServerSupervisor

    var body: some View {
        VStack(spacing: 0) {
            content
            Divider()
            footer
        }
        .frame(width: 960, height: 660)
    }

    @ViewBuilder
    private var content: some View {
        switch server.state {
        case .ready(let url):
            WebView(url: url)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .starting:
            VStack(spacing: 12) {
                ProgressView()
                Text("正在启动后端…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let msg):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                Text(msg)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 560)
                HStack {
                    Button("重试") { server.restart() }
                    Button("退出") { quit() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 8, height: 8)
            Text(server.statusText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("重开后端") { server.restart() }
                .buttonStyle(.link)
                .font(.system(size: 11))
            Button("退出") { quit() }
                .buttonStyle(.link)
                .font(.system(size: 11))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var indicatorColor: Color {
        switch server.state {
        case .ready: return .green
        case .starting: return .orange
        case .failed: return .red
        }
    }

    /// 先收子进程再退 app，否则 SIGTERM 前 app 就没了，子进程会被留在后台。
    private func quit() {
        server.stop()
        NSApplication.shared.terminate(nil)
    }
}

struct WebView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        // 只在端口变化（重开后端）时重载，避免每次刷新面板都把页面打回首页
        if view.url?.absoluteString != url.absoluteString {
            view.load(URLRequest(url: url))
        }
    }
}
