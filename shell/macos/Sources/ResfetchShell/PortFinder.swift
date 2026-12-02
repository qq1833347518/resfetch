import Foundation

/// 只管端口，不碰进程。
/// 判断"能不能用"的方式是真的去 bind 一次——比 try 一个 HTTP 请求更早、更准，
/// 也不会因为系统代理把 127.0.0.1 的探测搞出假失败。
enum PortFinder {
    /// 从 `startingAt` 往上找第一个 bind 成功的端口，最多试 `span` 个。
    static func freePort(startingAt base: Int, span: Int = 30) -> Int {
        for p in base..<(base + span) where canBind(port: p) {
            return p
        }
        return base
    }

    static func canBind(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        // 端口刚退出的进程可能还在 TIME_WAIT，清掉这个标志能让重启不至于白等
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).littleEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let ok = withUnsafePointer(to: &addr) { p -> Bool in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        return ok
    }

    /// 真的连一下：服务端监听起来了才返回 true。
    static func canConnect(port: Int, timeoutSeconds: TimeInterval = 0.25) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeoutSeconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).littleEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let ok = withUnsafePointer(to: &addr) { p -> Bool in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        return ok
    }
}
