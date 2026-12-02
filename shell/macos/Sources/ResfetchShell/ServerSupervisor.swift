import Foundation

/// 把 `resfetch serve` 当成"壳的私有后端"来管。
///
/// 有意不用 launchd / 常驻服务：壳退出就该一起退出，否则用户下次打开会撞上"端口被占"，
/// 而实际占着端口的正是他自己上一次打开的壳。子进程随 Process 对象生命周期走，
/// 这里额外在 `stop()` 与 deinit 里各收一次，覆盖正常退菜单和异常退出两种情况。
@MainActor
final class ServerSupervisor: ObservableObject {
    enum State {
        case starting
        case ready(URL)
        case failed(String)
    }

    @Published private(set) var state: State = .starting
    @Published private(set) var port: Int = 8787
    @Published private(set) var lastLog: String = ""

    private var process: Process?
    private var pollTask: Task<Void, Never>?
    /// 退出流程里防止 terminationHandler 把状态改回 failed
    private var stopping = false

    var statusText: String {
        switch state {
        case .starting: return "正在启动后端…"
        case .ready(let url): return "后端就绪 \(url.absoluteString)"
        case .failed(let msg): return "启动失败：\(msg)"
        }
    }

    func start() {
        guard process == nil else { return }
        stopping = false
        state = .starting
        lastLog = ""

        guard let bin = Self.locateBinary() else {
            state = .failed("找不到 resfetch 可执行文件（设置 RESFETCH_BIN 或放进 app 的 Resources）")
            return
        }
        guard let ui = Self.locateUIDir() else {
            state = .failed("找不到 ui/ 目录（设置 RESFETCH_UI，或把 ui/ 打进 app 的 Resources）")
            return
        }

        port = PortFinder.freePort(startingAt: 8787)
        let dir = Self.downloadsDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let p = Process()
        p.executableURL = bin
        p.arguments = [
            "serve",
            "--port", String(port),
            "--dir", dir.path,
            "--ui", ui.path,
        ]
        p.currentDirectoryURL = dir
        // 日志走管道：崩了的时候至少能在面板上看到最后几行，而不是只剩一句"启动失败"
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let lines = text.split(separator: "\n").map(String.init)
                if let last = lines.last, !last.isEmpty {
                    self.lastLog = String(last.prefix(300))
                }
            }
        }

        p.terminationHandler = { [weak self] proc in
            Task { @MainActor [weak self] in
                guard let self, !self.stopping else { return }
                self.state = .failed("后端退出了（code \(proc.terminationStatus)）")
            }
        }

        do {
            try p.run()
        } catch {
            state = .failed("拉不起来：\(error.localizedDescription)")
            return
        }
        process = p

        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            // 最多等 8 秒：冷启动 + 恢复任务快照一般 200ms 内就好，
            // 但机器忙或被 Gatekeeper 拦一下时会慢，多给点余量比"点了没反应"强。
            for _ in 0..<40 {
                if Task.isCancelled { return }
                if PortFinder.canConnect(port: self?.port ?? 8787) {
                    self?.state = .ready(URL(string: "http://127.0.0.1:\(self?.port ?? 8787)/")!)
                    return
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            self?.state = .failed("等了 8 秒后端还没监听（\(self?.lastLog ?? "")）")
        }
    }

    func restart() {
        stop()
        start()
    }

    func stop() {
        stopping = true
        pollTask?.cancel()
        pollTask = nil
        if let p = process, p.isRunning {
            p.terminate()
            // terminate 发 SIGTERM；给 2 秒体面退出，再不行才 SIGKILL
            let deadline = Date().addingTimeInterval(2)
            while p.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
            }
        }
        process = nil
    }

    deinit {
        // deinit 不在主线程保证；这里只做最粗暴的清理，避免壳退出后留个孤儿占端口
        if let p = process, p.isRunning {
            p.terminate()
        }
    }

    // MARK: - 路径

    private static func locateBinary() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["RESFETCH_BIN"], !env.isEmpty {
            candidates.append(env)
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("resfetch").path)
        }
        candidates.append("/usr/local/bin/resfetch")
        candidates.append("/opt/homebrew/bin/resfetch")
        candidates.append(NSHomeDirectory() + "/.cargo/bin/resfetch")
        for c in candidates where fm.isExecutableFile(atPath: c) {
            return URL(fileURLWithPath: c)
        }
        return nil
    }

    private static func locateUIDir() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["RESFETCH_UI"], !env.isEmpty {
            candidates.append(env)
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("ui").path)
        }
        // 开发态：从 .build/debug 往上找仓库里的 ui/
        let exeDir = Bundle.main.bundleURL.deletingLastPathComponent()
        candidates.append(exeDir.appendingPathComponent("ui").path)
        // shell/macos/.build/<arch>/debug → 上四级是仓库根
        candidates.append(exeDir.appendingPathComponent("../../../../ui").path)
        candidates.append(NSHomeDirectory() + "/Downloads/resfetch/ui")
        for c in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: c, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: c)
            }
        }
        return nil
    }

    private static func downloadsDir() -> URL {
        let base = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("resfetch")
    }
}
