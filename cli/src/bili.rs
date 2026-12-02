//! B 站流地址的“主地址失败就换备用”逻辑。
//!
//! 两个入口（CLI 的 `bili` 子命令、`serve` 的 Web UI）以前各写了一份同语义的循环，
//! 现在统一收在这里。循环本身与"怎么真的去下载"解耦：`fetch` 是一个可注入的回调，
//! 生产环境传 `http::download`，测试里传一个打本地 HTTP 服务的闭包，
//! 这样「主地址 403 → 切备用」这条分支可以被真实 HTTP 响应打到，而不是只停留在代码里。
use std::path::Path;

/// 逐条尝试 `urls`，第 0 条是主地址，其余是备用镜像。
///
/// `fetch(i, url)` 负责真正取数据并返回字节数。人类可读的说明分两个回调：
/// `on_switch` 报"已切到备用地址 #N"（这是结果，CLI 走 stdout），
/// `on_retry` 报"地址 #N 失败：…，换备用地址"（这是过程噪音，走 stderr）。
/// 拆开是为了两个入口沿用原来的输出通道，合并循环不改变任何可见输出。
///
/// 成功即返回字节数；全部失败返回最后一条错误，格式仍是 `地址 #N 失败：…`。
pub fn run<F, S, R>(urls: &[String], mut fetch: F, mut on_switch: S, mut on_retry: R) -> Result<u64, String>
where
    F: FnMut(usize, &str) -> Result<u64, String>,
    S: FnMut(&str),
    R: FnMut(&str),
{
    let mut last = String::from("没有可用地址");
    for (i, u) in urls.iter().enumerate() {
        match fetch(i, u) {
            Ok(bytes) => {
                if i > 0 {
                    on_switch(&format!("已切到备用地址 #{}", i));
                }
                return Ok(bytes);
            }
            Err(e) => {
                last = format!("地址 #{} 失败：{}", i, e);
                if i + 1 < urls.len() {
                    on_retry(&format!("{}，换备用地址", last));
                }
            }
        }
    }
    Err(last)
}

/// 生产用法：把循环接到真实的 HTTP 下载上（支持断点续传，`.part` 里已下的部分继续追加）。
pub fn fetch_stream<S, R>(
    urls: &[String],
    dest: &Path,
    cookie: Option<&Path>,
    referer: &str,
    on_switch: S,
    on_retry: R,
) -> Result<u64, String>
where
    S: FnMut(&str),
    R: FnMut(&str),
{
    run(
        urls,
        |_i, u| crate::http::download(u, dest, 0, cookie, Some(referer)).map(|r| r.bytes),
        on_switch,
        on_retry,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::thread;

    /// 极简 HTTP 服务：`/primary` 回主地址状态码，其余路径回备用状态码 + 正文。
    /// 用真实 socket 而不是 mock，是为了让测试里出现的是货真价实的 403 响应。
    /// 收满 `expect` 个请求或超时即自行退出，避免某条用例少发一个请求就把 join 卡死。
    fn spawn_stub(
        primary_status: u16,
        backup_status: u16,
        body: &'static [u8],
        expect: usize,
    ) -> (u16, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).expect("nonblocking");
        let h = thread::spawn(move || {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
            let mut served = 0;
            let mut last_active = std::time::Instant::now();
            loop {
                if served >= expect || std::time::Instant::now() > deadline {
                    break;
                }
                // 已经伺候过请求、之后一直没人来，就认定这轮请求结束，免得把 join 拖到超时。
                // 窗口给到 3s：生产代码在 403 之间会 sleep 2s 再重试，窗口太短会把备用那一下挡在门外。
                if served > 0 && last_active.elapsed() > std::time::Duration::from_secs(3) {
                    break;
                }
                match listener.accept() {
                    Ok((sock, _)) => {
                        served += 1;
                        last_active = std::time::Instant::now();
                        let _ = handle(sock, primary_status, backup_status, body);
                    }
                    Err(_) => thread::sleep(std::time::Duration::from_millis(2)),
                }
            }
        });
        (port, h)
    }

    /// 单个请求的应答：读掉请求行与头，按路径给状态码和正文。
    fn handle(mut sock: TcpStream, primary_status: u16, backup_status: u16, body: &'static [u8]) -> std::io::Result<()> {
        let mut rd = BufReader::new(sock.try_clone()?);
        let mut line = String::new();
        rd.read_line(&mut line)?;
        let path = line.split_whitespace().nth(1).unwrap_or("/").to_string();
        loop {
            let mut h = String::new();
            if rd.read_line(&mut h)? == 0 || h.trim().is_empty() {
                break;
            }
        }
        let (status, payload): (u16, &[u8]) = if path.contains("primary") {
            (primary_status, if primary_status == 200 { body } else { b"" })
        } else {
            (backup_status, if backup_status == 200 { body } else { b"" })
        };
        let head = format!(
            "HTTP/1.1 {} {}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            status,
            if status == 200 { "OK" } else { "Forbidden" },
            payload.len()
        );
        sock.write_all(head.as_bytes())?;
        sock.write_all(payload)?;
        sock.flush()
    }

    /// 真去打一次 GET，成功返回正文字节数；非 200 一律当作失败（403 会带进错误串里）。
    fn get(url: &str) -> Result<u64, String> {
        let addr = url.trim_start_matches("http://");
        let (host, path) = addr.split_once('/').unwrap_or((addr, ""));
        let mut s = TcpStream::connect(host).map_err(|e| e.to_string())?;
        write!(s, "GET /{} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n", path, host)
            .map_err(|e| e.to_string())?;
        let mut buf = Vec::new();
        s.read_to_end(&mut buf).map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&buf);
        let status = text.lines().next().unwrap_or("").to_string();
        if !status.contains(" 200 ") {
            return Err(format!("HTTP {}", status));
        }
        let body = text.split("\r\n\r\n").nth(1).unwrap_or("").to_string();
        Ok(body.len() as u64)
    }

    #[test]
    fn falls_back_to_backup_on_403() {
        let (port, h) = spawn_stub(403, 200, b"0123456789", 2);
        let urls = vec![
            format!("http://127.0.0.1:{}/primary", port),
            format!("http://127.0.0.1:{}/backup", port),
        ];
        let mut logs: Vec<String> = Vec::new();
        let mut retries: Vec<String> = Vec::new();
        let got = run(&urls, |_i, u| get(u), |m| logs.push(m.to_string()), |m| retries.push(m.to_string())).expect("应当切到备用并成功");
        assert_eq!(got, 10, "备用地址拿到的字节数应当是 10");
        assert!(
            retries.iter().any(|l| l.contains("地址 #0 失败") && l.contains("403")),
            "失败那一条要写明 403：{retries:?}"
        );
        assert!(
            logs.iter().any(|l| l == "已切到备用地址 #1"),
            "切换成功要有明确日志：{logs:?}"
        );
        h.join().unwrap();
    }

    #[test]
    fn all_addresses_failing_reports_last_error() {
        let (port, h) = spawn_stub(403, 403, b"", 2);
        let urls = vec![
            format!("http://127.0.0.1:{}/primary", port),
            format!("http://127.0.0.1:{}/backup", port),
        ];
        let mut logs: Vec<String> = Vec::new();
        let mut retries: Vec<String> = Vec::new();
        let err = run(&urls, |_i, u| get(u), |m| logs.push(m.to_string()), |m| retries.push(m.to_string())).unwrap_err();
        assert!(err.starts_with("地址 #1 失败"), "全部失败时报最后一条：{err}");
        assert!(err.contains("403"), "错误里要保留真实状态码：{err}");
        h.join().unwrap();
    }

    #[test]
    fn primary_success_does_not_mention_fallback() {
        let (port, h) = spawn_stub(200, 200, b"abc", 1);
        let urls = vec![
            format!("http://127.0.0.1:{}/primary", port),
            format!("http://127.0.0.1:{}/backup", port),
        ];
        let mut logs: Vec<String> = Vec::new();
        let mut retries: Vec<String> = Vec::new();
        let got = run(&urls, |_i, u| get(u), |m| logs.push(m.to_string()), |m| retries.push(m.to_string())).unwrap();
        assert_eq!(got, 3);
        assert!(logs.is_empty() && retries.is_empty(), "主地址一次成功时不该有切换/重试日志：{logs:?} {retries:?}");
        h.join().unwrap();
    }

    #[test]
    fn empty_url_list_reports_no_address() {
        let err = run::<_, _, _>(&[], |_i, _u| Ok(0), |_m| {}, |_m| {}).unwrap_err();
        assert_eq!(err, "没有可用地址");
    }

    /// 真走生产传输层（`http::download` → curl）的用例：主地址 403、备用 200，
    /// 验证的是"curl 真的看见 403 之后，`fetch_stream` 会把活交接给备用地址"，
    /// 而不只是我注入的假 fetch 里这段逻辑成立。
    #[test]
    fn real_transport_falls_back_on_403() {
        let body: &'static [u8] = b"0123456789abcdef";
        let (port, h) = spawn_stub(403, 200, body, 8);
        let dir = std::env::temp_dir().join(format!("resfetch-bili-{}-real", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let dest = dir.join("video.m4s");
        let _ = std::fs::remove_file(&dest);
        let _ = std::fs::remove_file(dest.with_extension("m4s.part"));

        let urls = vec![
            format!("http://127.0.0.1:{}/primary", port),
            format!("http://127.0.0.1:{}/backup", port),
        ];
        let mut logs: Vec<String> = Vec::new();
        let mut retries: Vec<String> = Vec::new();
        let started = std::time::Instant::now();
        let got = fetch_stream(
            &urls,
            &dest,
            None,
            "https://www.bilibili.com/",
            |m| logs.push(m.to_string()),
            |m| retries.push(m.to_string()),
        )
        .expect("主地址 403 后应当从备用地址拿到数据");
        let elapsed = started.elapsed();

        assert_eq!(got, body.len() as u64, "拿到的字节数应当等于备用正文长度");
        eprintln!("403 → 备用耗时 {:?}", elapsed);
        // 403 是确定性拒绝：不该再走“退避三轮各歇 2 秒”，否则这里会稳定要 4 秒以上。
        assert!(
            elapsed < std::time::Duration::from_secs(3),
            "403 后切备用应当立刻发生，实测 {:?}——退避没被跳过",
            elapsed
        );
        let on_disk = std::fs::metadata(&dest).map(|m| m.len()).unwrap_or(0);
        assert_eq!(on_disk, body.len() as u64, "落盘文件应当完整");
        assert!(
            retries.iter().any(|l| l.contains("地址 #0 失败") && l.contains("403")),
            "重试日志里要留下真实的 403：{retries:?}"
        );
        assert!(
            logs.iter().any(|l| l == "已切到备用地址 #1"),
            "切换要有明确记录：{logs:?}"
        );
        let _ = std::fs::remove_file(&dest);
        h.join().unwrap();
    }
}

