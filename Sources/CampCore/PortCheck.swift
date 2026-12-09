import Darwin
import Foundation

/// A TCP port a Camp service listens on, with the address it binds and the
/// name of the field in Settings that controls it.
package struct PortBinding: Equatable {
    package let port: Int
    package let address: String
    package let settingName: String
}

/// The process found listening on a port, as reported by lsof.
package struct PortHolder: Equatable {
    package let pid: Int32
    package let command: String?

    package var description: String {
        if let command, !command.isEmpty {
            return "\(command) (PID \(pid))"
        }
        return "PID \(pid)"
    }
}

package struct PortConflict: Equatable {
    package let service: CampService
    package let binding: PortBinding
    package let holder: PortHolder?

    package var message: String {
        let who = holder.map { "by \($0.description)" } ?? "by another app"
        var lines = [
            "\(service.title) can't start because port \(binding.port) is already in use \(who).",
        ]
        if let hint = PortConflict.hint(for: holder?.command) {
            lines.append(hint)
        }
        lines.append(
            "Stop the other app, or change the \(binding.settingName) port in Camp's Settings, then start \(service.title) again."
        )
        return lines.joined(separator: "\n")
    }

    /// Extra advice for well-known servers that commonly collide with Camp.
    package static func hint(for command: String?) -> String? {
        guard let name = command?.lowercased(), !name.isEmpty else { return nil }
        if name.hasPrefix("mysqld") || name.hasPrefix("mariadbd") || name == "mysqld_safe" {
            return "This looks like a MySQL or MariaDB server installed outside Camp, for example with Homebrew. "
                + "If so, `brew services list` shows it and `brew services stop mysql` (or `mariadb`) stops it."
        }
        if name == "httpd" || name.hasPrefix("apache") {
            return "This looks like another Apache, for example Homebrew's httpd (`brew services stop httpd`) or the one built into macOS."
        }
        if name == "nginx" {
            return "This looks like nginx, for example from Homebrew (`brew services stop nginx`)."
        }
        if name == "proftpd" || name == "vsftpd" || name == "pure-ftpd" {
            return "This looks like another FTP server installed outside Camp."
        }
        return nil
    }
}

package enum PortCheck {
    /// The ports a service will bind, matching what ConfigWriter renders into
    /// httpd.conf, my.cnf and proftpd.conf.
    package static func bindings(for service: CampService, settings: CampSettings) -> [PortBinding] {
        switch service {
        case .apache:
            return [
                PortBinding(port: settings.apachePort, address: settings.bindAddress, settingName: "Apache"),
                PortBinding(port: settings.apacheSSLPort, address: settings.bindAddress, settingName: "HTTPS"),
            ]
        case .mariadb:
            return [PortBinding(port: settings.mariadbPort, address: settings.bindAddress, settingName: "MariaDB")]
        case .proftpd:
            return [PortBinding(port: settings.ftpPort, address: "127.0.0.1", settingName: "FTP")]
        }
    }

    /// Returns the first port the service needs that something else already
    /// holds. A port that is busy is re-checked for up to `grace` seconds, so a
    /// Camp process that is still shutting down after a restart is not reported.
    package static func firstConflict(
        for service: CampService,
        settings: CampSettings,
        grace: TimeInterval = 2
    ) -> PortConflict? {
        for binding in bindings(for: service, settings: settings) {
            guard isInUse(binding) else { continue }
            let deadline = Date().addingTimeInterval(grace)
            var busy = true
            while busy && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.25)
                busy = isInUse(binding)
            }
            if busy {
                return PortConflict(service: service, binding: binding, holder: holder(of: binding.port))
            }
        }
        return nil
    }

    /// A port counts as in use when Camp could not listen on it at the
    /// service's address, or when something already answers on loopback.
    /// The second check catches a server on a different address (for example
    /// a dual-stack IPv6 listener) that would still steal local connections.
    package static func isInUse(_ binding: PortBinding) -> Bool {
        if !canListen(port: binding.port, address: binding.address) {
            return true
        }
        return acceptsConnections(port: binding.port, host: "127.0.0.1")
    }

    /// Tries to bind and listen the way the servers do (with SO_REUSEADDR, so
    /// sockets left in TIME_WAIT by a previous run do not count). Only
    /// EADDRINUSE counts as busy; other errors are left for the service itself
    /// to report.
    package static func canListen(port: Int, address: String) -> Bool {
        guard var addr = ipv4Address(port: port, host: address) else { return true }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bound != 0 {
            return errno != EADDRINUSE
        }
        if Darwin.listen(fd, 1) != 0 {
            return errno != EADDRINUSE
        }
        return true
    }

    /// Non-blocking TCP connect with a short timeout.
    package static func acceptsConnections(port: Int, host: String, timeoutMs: Int32 = 300) -> Bool {
        guard var addr = ipv4Address(port: port, host: host) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMs) == 1 else { return false }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else { return false }
        return soError == 0
    }

    package static func ipv4Address(port: Int, host: String) -> sockaddr_in? {
        guard (0...65535).contains(port) else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }
        return addr
    }

    /// Looks up the process listening on a TCP port. lsof only sees other
    /// users' processes when run as root, so this can return nil for a server
    /// started by another account (for example a system LaunchDaemon).
    package static func holder(of port: Int) -> PortHolder? {
        let lsof = "/usr/sbin/lsof"
        guard FileManager.default.isExecutableFile(atPath: lsof) else { return nil }
        let result = Shell.run(executable: lsof, arguments: ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"])
        return parseLsof(result.stdout)
    }

    /// Parses `lsof -F pc` output: one `p<pid>` line per process followed by
    /// its `c<command>` line (and possibly `f<fd>` lines). Returns the first
    /// process.
    package static func parseLsof(_ output: String) -> PortHolder? {
        var pid: Int32?
        var command: String?
        scan: for raw in output.split(whereSeparator: \.isNewline) {
            guard let tag = raw.first else { continue }
            let value = String(raw.dropFirst())
            switch tag {
            case "p":
                // A second `p` line starts the next process; keep the first.
                if pid != nil { break scan }
                pid = Int32(value)
            case "c":
                if pid != nil {
                    command = value
                    break scan
                }
            default:
                continue
            }
        }
        return pid.map { PortHolder(pid: $0, command: command) }
    }
}
