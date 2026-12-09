import Darwin
import Testing
@testable import CampCore

@Suite struct PortCheckTests {
    @Test func bindingsMirrorConfig() {
        var settings = CampSettings.standard
        let apache = PortCheck.bindings(for: .apache, settings: settings)
        #expect(apache.map(\.port) == [8080, 8443])
        #expect(apache.allSatisfy { $0.address == "127.0.0.1" })
        #expect(PortCheck.bindings(for: .mariadb, settings: settings) == [PortBinding(port: 3306, address: "127.0.0.1", settingName: "MariaDB")])
        settings.bindAllInterfaces = true
        #expect(PortCheck.bindings(for: .mariadb, settings: settings).first?.address == "0.0.0.0")
        #expect(PortCheck.bindings(for: .proftpd, settings: settings) == [PortBinding(port: 2121, address: "127.0.0.1", settingName: "FTP")])
    }

    @Test func parsesLsof() {
        #expect(PortCheck.parseLsof("p4123\ncmysqld\nf21\n") == PortHolder(pid: 4123, command: "mysqld"))
        #expect(PortCheck.parseLsof("p10\ncfirst\nf3\np20\ncsecond\nf4\n") == PortHolder(pid: 10, command: "first"))
        #expect(PortCheck.parseLsof("p77\n") == PortHolder(pid: 77, command: nil))
        #expect(PortCheck.parseLsof("") == nil)
    }

    @Test func conflictMessages() {
        let binding = PortBinding(port: 3306, address: "127.0.0.1", settingName: "MariaDB")
        let brew = PortConflict(service: .mariadb, binding: binding, holder: PortHolder(pid: 4123, command: "mysqld")).message
        #expect(brew.contains("port 3306") && brew.contains("mysqld (PID 4123)") && brew.contains("MariaDB"))
        #expect(brew.contains("brew services stop mysql"))
        #expect(brew.contains("MariaDB port in Camp's Settings"))
        let unknown = PortConflict(service: .proftpd, binding: PortBinding(port: 2121, address: "127.0.0.1", settingName: "FTP"), holder: nil).message
        #expect(unknown.contains("port 2121") && unknown.contains("another app"))
    }

    @Test func detectsLiveListener() throws {
        let listener = try #require(openTestListener())
        var settings = CampSettings.standard
        let busy = PortBinding(port: listener.port, address: "127.0.0.1", settingName: "MariaDB")
        #expect(PortCheck.isInUse(busy))
        #expect(PortCheck.holder(of: listener.port)?.pid == getpid())
        settings.mariadbPort = listener.port
        #expect(PortCheck.firstConflict(for: .mariadb, settings: settings, grace: 0)?.binding.port == listener.port)
        close(listener.fd)
        #expect(!PortCheck.isInUse(busy))
        #expect(PortCheck.firstConflict(for: .mariadb, settings: settings, grace: 0) == nil)
    }
}

private func openTestListener() -> (fd: Int32, port: Int)? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    guard var addr = PortCheck.ipv4Address(port: 0, host: "127.0.0.1") else {
        close(fd)
        return nil
    }
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, listen(fd, 4) == 0 else {
        close(fd)
        return nil
    }
    var actual = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &actual) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
    }
    guard named == 0 else {
        close(fd)
        return nil
    }
    return (fd, Int(UInt16(bigEndian: actual.sin_port)))
}
