import Testing
@testable import CampCore

@Suite struct TemplateTests {
    @Test(arguments: [
        "my.cnf.tmpl", "php.ini.tmpl", "httpd.conf.tmpl", "proftpd.conf.tmpl",
        "phpmyadmin.config.inc.php.tmpl", "hello.cgi.tmpl", "index.php.tmpl",
        "project-blank.html.tmpl", "project-php.php.tmpl",
        "project-wordpress.php.tmpl", "project-phpmyadmin.php.tmpl",
    ])
    func templateIsReadable(_ name: String) throws {
        #expect(!(try TemplateStore.text(name)).isEmpty)
    }

    @Test func phpIniSetsSockets() throws {
        let text = try TemplateStore.text("php.ini.tmpl")
        #expect(text.contains("mysqli.default_socket = \"{{SOCKET}}\""))
        #expect(text.contains("pdo_mysql.default_socket = \"{{SOCKET}}\""))
    }

    @Test func myCnfIsLocalOnly() throws {
        let text = try TemplateStore.text("my.cnf.tmpl")
        #expect(text.contains("skip-name-resolve"))
        #expect(text.contains("[client]"))
    }

    @Test func proftpdKeepsRuntimeFilesInCamp() throws {
        let text = try TemplateStore.text("proftpd.conf.tmpl")
        #expect(text.contains("PidFile \"{{RUN}}/proftpd.pid\""))
        #expect(text.contains("ScoreboardFile \"{{RUN}}/proftpd.scoreboard\""))
        #expect(text.contains("DelayTable \"{{RUN}}/proftpd.delay\""))
        #expect(text.contains("TransferLog \"{{LOGS}}/proftpd.xferlog\""))
    }

    @Test func phpMyAdminUsesPortAndSocket() throws {
        let text = try TemplateStore.text("phpmyadmin.config.inc.php.tmpl")
        #expect(text.contains("{{MARIADB_PORT}}"))
        #expect(text.contains("{{SOCKET}}"))
    }

    @Test func projectNameEscaping() {
        #expect(ProjectManager.htmlEscaped("<a href=\"x\">Tom & Jerry's</a>") == "&lt;a href=&quot;x&quot;&gt;Tom &amp; Jerry&#39;s&lt;/a&gt;")
        #expect(ProjectManager.phpSingleQuoted("it's C:\\temp") == "it\\'s C:\\\\temp")
    }
}
