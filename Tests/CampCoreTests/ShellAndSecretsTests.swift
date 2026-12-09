import Foundation
import Testing
@testable import CampCore

@Suite struct SecretsTests {
    @Test func lengths() throws {
        #expect(try Secrets.password(length: 0).isEmpty)
        #expect(try Secrets.password(length: 20).count == 20)
        #expect(try Secrets.password(length: 32).count == 32)
    }

    @Test func distinct() throws {
        #expect(try Secrets.password(length: 20) != Secrets.password(length: 20))
    }
}

@Suite struct ShellTests {
    @Test func returnsOutput() {
        let result = Shell.run(executable: "/bin/echo", arguments: ["camp"])
        #expect(result.status == 0)
        #expect(result.stdout == "camp\n")
    }

    @Test func passesStdin() {
        #expect(Shell.run(executable: "/bin/cat", stdin: "hello").stdout == "hello")
    }

    @Test func stopsCommandsPastTheirTimeout() {
        let start = Date()
        let result = Shell.run(executable: "/bin/sleep", arguments: ["30"], timeout: 1)
        #expect(result.status == Shell.timedOutStatus)
        #expect(Date().timeIntervalSince(start) < 10)
    }
}
