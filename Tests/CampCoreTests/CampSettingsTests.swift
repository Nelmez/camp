import Testing
@testable import CampCore

@Suite struct CampSettingsTests {
    @Test func defaults() {
        let settings = CampSettings.standard
        #expect(settings.apachePort == 8080)
        #expect(settings.mariadbPort == 3306)
        #expect(settings.ftpPort == 2121)
        #expect(!settings.bindAllInterfaces)
    }

    @Test func rejectsDuplicatePorts() {
        var settings = CampSettings.standard
        settings.apachePort = 3306
        #expect(throws: (any Error).self) { try settings.validated() }
    }

    @Test func rejectsPrivilegedPorts() {
        var settings = CampSettings.standard
        settings.apachePort = 80
        #expect(throws: (any Error).self) { try settings.validated() }
    }

    @Test func rejectsOutOfRangePorts() {
        var settings = CampSettings.standard
        settings.apachePort = 70000
        #expect(throws: (any Error).self) { try settings.validated() }
    }
}
