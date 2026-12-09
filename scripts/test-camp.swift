import Foundation
import Security

// Self-contained test suite for Camp core components and system integrity.

var passed = 0
var failed = 0

func assert(_ condition: Bool, _ message: String) {
    if condition {
        passed += 1
        print("  ✓ \(message)")
    } else {
        failed += 1
        print("  ✗ FAILED: \(message)")
    }
}

func testCampSettings() {
    print("\n--- Test: CampSettings ---")
    var settings = CampSettings.standard
    assert(settings.apachePort == 8080, "Default Apache port is 8080")
    assert(settings.mariadbPort == 3306, "Default MariaDB port is 3306")
    assert(settings.ftpPort == 2121, "Default FTP port is 2121")
    assert(!settings.bindAllInterfaces, "bindAllInterfaces defaults to false")

    // Validation edge case: duplicate ports
    settings.apachePort = 3306
    var threw = false
    do {
        _ = try settings.validated()
    } catch {
        threw = true
    }
    assert(threw, "Rejects duplicate service ports")

    // Validation edge case: privileged ports
    settings.apachePort = 80
    settings.mariadbPort = 3306
    threw = false
    do {
        _ = try settings.validated()
    } catch {
        threw = true
    }
    assert(threw, "Rejects ports below 1024 without usePrivilegedPorts")

    // Validation edge case: out of bounds port
    settings.apachePort = 70000
    threw = false
    do {
        _ = try settings.validated()
    } catch {
        threw = true
    }
    assert(threw, "Rejects ports > 65535")
}

func openTestListener() -> (fd: Int32, port: Int)? {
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

func testPortCheck() {
    print("\n--- Test: Port conflict detection ---")
    var settings = CampSettings.standard

    // Bindings mirror what ConfigWriter renders.
    let apache = PortCheck.bindings(for: .apache, settings: settings)
    assert(apache.map(\.port) == [8080, 8443], "Apache needs its HTTP and HTTPS ports")
    assert(apache.allSatisfy { $0.address == "127.0.0.1" }, "Apache binds loopback by default")
    assert(PortCheck.bindings(for: .mariadb, settings: settings) == [PortBinding(port: 3306, address: "127.0.0.1", settingName: "MariaDB")], "MariaDB needs its port on the bind address")
    settings.bindAllInterfaces = true
    assert(PortCheck.bindings(for: .mariadb, settings: settings).first?.address == "0.0.0.0", "MariaDB binds all interfaces when enabled")
    assert(PortCheck.bindings(for: .proftpd, settings: settings) == [PortBinding(port: 2121, address: "127.0.0.1", settingName: "FTP")], "ProFTPD always binds loopback")
    settings.bindAllInterfaces = false

    // lsof -F parsing
    assert(PortCheck.parseLsof("p4123\ncmysqld\nf21\n") == PortHolder(pid: 4123, command: "mysqld"), "Parses lsof pid and command")
    assert(PortCheck.parseLsof("p10\ncfirst\nf3\np20\ncsecond\nf4\n") == PortHolder(pid: 10, command: "first"), "Keeps the first process when several listen")
    assert(PortCheck.parseLsof("p77\n") == PortHolder(pid: 77, command: nil), "Handles a pid with no command")
    assert(PortCheck.parseLsof("") == nil, "Empty lsof output means no holder")

    // Messages
    let binding = PortBinding(port: 3306, address: "127.0.0.1", settingName: "MariaDB")
    let brew = PortConflict(service: .mariadb, binding: binding, holder: PortHolder(pid: 4123, command: "mysqld")).message
    assert(brew.contains("port 3306") && brew.contains("mysqld (PID 4123)") && brew.contains("MariaDB"), "Message names the port, service and holder: \(brew)")
    assert(brew.contains("brew services stop mysql"), "Message suggests stopping Homebrew MySQL")
    assert(brew.contains("MariaDB port in Camp's Settings"), "Message points to the setting to change")
    let unknown = PortConflict(service: .proftpd, binding: PortBinding(port: 2121, address: "127.0.0.1", settingName: "FTP"), holder: nil).message
    assert(unknown.contains("port 2121") && unknown.contains("another app"), "Message works without a known holder: \(unknown)")

    // Live check against a real listener in this process.
    guard let listener = openTestListener() else {
        assert(false, "Could not open a test listener on 127.0.0.1")
        return
    }
    let busy = PortBinding(port: listener.port, address: "127.0.0.1", settingName: "MariaDB")
    assert(PortCheck.isInUse(busy), "Detects a port held by a listener (port \(listener.port))")
    let holder = PortCheck.holder(of: listener.port)
    assert(holder?.pid == getpid(), "lsof names this process as the holder (got \(String(describing: holder)))")
    settings.mariadbPort = listener.port
    let conflict = PortCheck.firstConflict(for: .mariadb, settings: settings, grace: 0)
    assert(conflict?.binding.port == listener.port, "firstConflict reports the busy MariaDB port")
    close(listener.fd)
    assert(!PortCheck.isInUse(busy), "Port is free again after the listener closes")
    assert(PortCheck.firstConflict(for: .mariadb, settings: settings, grace: 0) == nil, "No conflict once the port is free")
}

func testTemplateStore() {
    print("\n--- Test: TemplateStore & Config Rendering ---")
    let templates = [
        "my.cnf.tmpl",
        "php.ini.tmpl",
        "httpd.conf.tmpl",
        "proftpd.conf.tmpl",
        "phpmyadmin.config.inc.php.tmpl",
        "hello.cgi.tmpl",
        "index.php.tmpl",
    ]
    for tmpl in templates {
        do {
            let content = try TemplateStore.text(tmpl)
            assert(!content.isEmpty, "Template \(tmpl) is readable and non-empty")
        } catch {
            assert(false, "Failed to read template \(tmpl): \(error)")
        }
    }

    // Verify php.ini template has socket configuration
    if let phpIni = try? TemplateStore.text("php.ini.tmpl") {
        assert(phpIni.contains("mysqli.default_socket = \"{{SOCKET}}\""), "php.ini contains mysqli.default_socket")
        assert(phpIni.contains("pdo_mysql.default_socket = \"{{SOCKET}}\""), "php.ini contains pdo_mysql.default_socket")
    } else {
        assert(false, "Could not load php.ini.tmpl")
    }

    // Verify my.cnf template has skip-name-resolve
    if let myCnf = try? TemplateStore.text("my.cnf.tmpl") {
        assert(myCnf.contains("skip-name-resolve"), "my.cnf contains skip-name-resolve")
        assert(myCnf.contains("[client]"), "my.cnf contains [client] section")
    } else {
        assert(false, "Could not load my.cnf.tmpl")
    }

    // Verify proftpd.conf template directs runtime files to Camp data directories
    if let proftpd = try? TemplateStore.text("proftpd.conf.tmpl") {
        assert(proftpd.contains("PidFile \"{{RUN}}/proftpd.pid\""), "proftpd.conf contains PidFile")
        assert(proftpd.contains("ScoreboardFile \"{{RUN}}/proftpd.scoreboard\""), "proftpd.conf contains ScoreboardFile")
        assert(proftpd.contains("DelayTable \"{{RUN}}/proftpd.delay\""), "proftpd.conf contains DelayTable")
        assert(proftpd.contains("TransferLog \"{{LOGS}}/proftpd.xferlog\""), "proftpd.conf contains TransferLog")
    } else {
        assert(false, "Could not load proftpd.conf.tmpl")
    }

    // Verify phpmyadmin.config.inc.php template contains MARIADB_PORT and SOCKET
    if let pma = try? TemplateStore.text("phpmyadmin.config.inc.php.tmpl") {
        assert(pma.contains("{{MARIADB_PORT}}"), "phpmyadmin template contains MARIADB_PORT")
        assert(pma.contains("{{SOCKET}}"), "phpmyadmin template contains SOCKET")
    } else {
        assert(false, "Could not load phpmyadmin.config.inc.php.tmpl")
    }
}

func testProjectTemplateEscaping() {
    print("\n--- Test: Project template escaping ---")
    assert(ProjectManager.htmlEscaped("<a href=\"x\">Tom & Jerry's</a>") == "&lt;a href=&quot;x&quot;&gt;Tom &amp; Jerry&#39;s&lt;/a&gt;", "HTML escaping covers & < > \" '")
    assert(ProjectManager.phpSingleQuoted("it's C:\\temp") == "it\\'s C:\\\\temp", "PHP single-quoted escaping covers ' and \\")
    for name in ["project-blank.html.tmpl", "project-php.php.tmpl", "project-wordpress.php.tmpl", "project-phpmyadmin.php.tmpl"] {
        assert((try? TemplateStore.text(name)) != nil, "\(name) is available")
    }
}

func testSecrets() {
    print("\n--- Test: Secrets Generator ---")
    do {
        let empty = try Secrets.password(length: 0)
        assert(empty.isEmpty, "Zero length generates empty password")

        let pass20 = try Secrets.password(length: 20)
        assert(pass20.count == 20, "Generates 20 character password")

        let pass32 = try Secrets.password(length: 32)
        assert(pass32.count == 32, "Generates 32 character password")

        // Ensure randomness across multiple invocations
        let anotherPass = try Secrets.password(length: 20)
        assert(pass20 != anotherPass, "Consecutive generated passwords are distinct")
    } catch {
        assert(false, "Secrets generation threw error: \(error)")
    }
}

func testShellTimeout() {
    print("\n--- Test: Shell.run timeout ---")
    let quick = Shell.run(executable: "/bin/echo", arguments: ["camp"])
    assert(quick.status == 0 && quick.stdout == "camp\n", "A quick command returns its output")

    let start = Date()
    let slow = Shell.run(executable: "/bin/sleep", arguments: ["30"], timeout: 1)
    let elapsed = Date().timeIntervalSince(start)
    assert(slow.status == Shell.timedOutStatus, "A command past its timeout reports status 124 (got \(slow.status))")
    assert(elapsed < 10, "A command past its timeout is stopped promptly (took \(Int(elapsed))s)")

    let piped = Shell.run(executable: "/bin/cat", stdin: "hello")
    assert(piped.stdout == "hello", "stdin reaches the command")
}

func testCredentialStore() {
    print("\n--- Test: CredentialStore ---")
    let testAccount = "camp-test-\(UUID().uuidString)"
    let testSecret = "test-secret-\(UUID().uuidString)"

    do {
        try CredentialStore.set(account: testAccount, password: testSecret)
        let retrieved = CredentialStore.get(account: testAccount)
        assert(retrieved == testSecret, "Retrieved password matches stored password")

        try CredentialStore.remove(account: testAccount)
        assert(CredentialStore.get(account: testAccount) == nil, "Removed password is gone")

        let attrs = try FileManager.default.attributesOfItem(atPath: StackLayout.credentials.path)
        if let perms = attrs[.posixPermissions] as? NSNumber {
            assert(perms.intValue == 0o600, ".credentials file permissions are strictly 0600 (got \(String(perms.intValue, radix: 8)))")
        } else {
            assert(false, "Could not read .credentials permissions")
        }
    } catch {
        assert(false, "CredentialStore operations threw error: \(error)")
    }
}

func testMachOExternalDependencies() {
    print("\n--- Test: Mach-O External Dependency Audit ---")
    let roots = ["/opt/camp/bin", "/opt/camp/sbin", "/opt/camp/lib", "/opt/camp/modules", "/opt/camp/libexec"]
    var violations = [String]()

    for root in roots {
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { continue }
        while let rel = enumerator.nextObject() as? String {
            let fullPath = (root as NSString).appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDir), !isDir.boolValue else { continue }
            // Skip symlinks
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: fullPath)) != nil {
                continue
            }
            guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: fullPath)) else { continue }
            let data = handle.readData(ofLength: 4)
            try? handle.close()
            guard data.count == 4 else { continue }
            let bytes = [UInt8](data)
            let isMachO = (bytes == [0xfe, 0xed, 0xfa, 0xce] ||
                           bytes == [0xfe, 0xed, 0xfa, 0xcf] ||
                           bytes == [0xca, 0xfe, 0xba, 0xbe] ||
                           bytes == [0xcf, 0xfa, 0xed, 0xfe] ||
                           bytes == [0xce, 0xfa, 0xed, 0xfe])
            if isMachO {
                let res = Shell.run(executable: "/usr/bin/otool", arguments: ["-L", fullPath])
                for line in res.stdout.components(separatedBy: "\n").dropFirst() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.contains("/opt/homebrew") || trimmed.contains("/usr/local") {
                        violations.append("\(fullPath) -> \(trimmed)")
                    }
                }
            }
        }
    }

    assert(violations.isEmpty, "Zero binaries in /opt/camp depend on /opt/homebrew or /usr/local")
    if !violations.isEmpty {
        for v in violations {
            print("    Violating binary: \(v)")
        }
    }
}

func testStackLayoutAndBinaries() {
    print("\n--- Test: StackLayout & Binaries ---")
    assert(StackLayout.installed, "StackLayout reports stack is installed")
    assert(StackLayout.binary(["bin/httpd"]) != nil, "Found bin/httpd")
    assert(StackLayout.binary(["bin/php"]) != nil, "Found bin/php")
    assert(StackLayout.binary(["bin/perl"]) != nil, "Found bin/perl")
    assert(StackLayout.binary(["sbin/mariadbd", "bin/mariadbd"]) != nil, "Found mariadbd")
    assert(StackLayout.binary(["sbin/proftpd", "bin/proftpd"]) != nil, "Found proftpd")
    assert(StackLayout.binary(["bin/openssl"]) != nil, "Found bin/openssl")
}

func testServiceControllerIdempotence() {
    print("\n--- Test: ServiceController Idempotence ---")
    let controller = ServiceController()
    let settings = CampSettings.load()
    let initialStatus = controller.status(.mariadb, settings: settings)
    print("  Initial MariaDB status: \(initialStatus.rawValue)")

    // Test calling start on already running or stopped service
    do {
        try controller.start(.mariadb, settings: settings)
        assert(controller.status(.mariadb, settings: settings) == .running, "MariaDB is running after start")
        // Calling start again must be a clean no-op and not fail
        try controller.start(.mariadb, settings: settings)
        assert(controller.status(.mariadb, settings: settings) == .running, "MariaDB remains running after redundant start")
        controller.stop(.mariadb, settings: settings)
        assert(controller.status(.mariadb, settings: settings) == .stopped, "MariaDB is stopped after stop")
    } catch {
        assert(false, "ServiceController threw error: \(error)")
    }
}

func testConfigurationSyntax() {
    print("\n--- Test: Configuration Syntax ---")
    if let httpd = StackLayout.binary(["bin/httpd"]) {
        let conf = StackLayout.conf.appendingPathComponent("httpd.conf")
        if FileManager.default.fileExists(atPath: conf.path) {
            let res = Shell.run(executable: httpd.path, arguments: ["-t", "-f", conf.path])
            assert(res.status == 0, "Apache httpd -t syntax is valid (exit \(res.status))")
        } else {
            assert(false, "httpd.conf not found")
        }
    } else {
        assert(false, "httpd binary not found")
    }

    if let proftpd = StackLayout.binary(["sbin/proftpd", "bin/proftpd"]) {
        let conf = StackLayout.conf.appendingPathComponent("proftpd.conf")
        if FileManager.default.fileExists(atPath: conf.path) {
            let res = Shell.run(executable: proftpd.path, arguments: ["-t", "-c", conf.path])
            assert(res.status == 0, "ProFTPD proftpd -t syntax is valid (exit \(res.status))")
        } else {
            assert(false, "proftpd.conf not found")
        }
    } else {
        assert(false, "proftpd binary not found")
    }
}

func testForeignMyCnfIsolation() {
    print("\n--- Test: Foreign ~/.my.cnf Isolation ---")
    let home = FileManager.default.homeDirectoryForCurrentUser
    let myCnf = home.appendingPathComponent(".my.cnf")
    let backup = home.appendingPathComponent(".my.cnf.camp-test-backup")

    let hadExisting = FileManager.default.fileExists(atPath: myCnf.path)
    if hadExisting {
        try? FileManager.default.moveItem(at: myCnf, to: backup)
    }

    let poisonConfig = """
    [mariadbd]
    totally_invalid_server_directive_should_be_ignored = 12345
    [client]
    totally_invalid_client_directive_should_be_ignored = 67890
    """
    do {
        try poisonConfig.write(to: myCnf, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: myCnf)
            if hadExisting {
                try? FileManager.default.moveItem(at: backup, to: myCnf)
            }
        }

        if let client = StackLayout.binary(["bin/mariadb", "bin/mysql"]) {
            let campCnf = StackLayout.conf.appendingPathComponent("my.cnf")
            let res = Shell.run(executable: client.path, arguments: [
                "--defaults-file=\(campCnf.path)",
                "-e", "SELECT 1",
            ])
            assert(!res.combined.contains("totally_invalid_client_directive_should_be_ignored"), "Client with --defaults-file ignored poisoned ~/.my.cnf directives")
        } else {
            assert(false, "mariadb client binary not found")
        }
    } catch {
        assert(false, "Failed to write poisoned ~/.my.cnf: \(error)")
    }
}

func testPHPDatabaseConnectivity() {
    print("\n--- Test: PHP MariaDB Socket & TCP Connectivity ---")
    guard let php = StackLayout.binary(["bin/php"]) else {
        assert(false, "php binary not found")
        return
    }

    let controller = ServiceController()
    let settings = CampSettings.load()

    do {
        try controller.start(.mariadb, settings: settings)
        defer {
            controller.stop(.mariadb, settings: settings)
        }

        let password = CredentialStore.get(account: CredentialStore.databaseAccount) ?? ""
        let port = settings.mariadbPort
        let socket = StackLayout.mysqlSocket.path

        // Test mysqli socket
        let codeMysqliSocket = """
        $m = @new mysqli('localhost', 'root', '\(password)', '', 0, '\(socket)');
        if ($m->connect_errno) { echo $m->connect_error; exit(1); }
        $res = $m->query('SELECT 1');
        exit($res ? 0 : 2);
        """
        let resMysqliSocket = Shell.run(executable: php.path, arguments: ["-r", codeMysqliSocket])
        assert(resMysqliSocket.status == 0, "PHP mysqli connects via Unix socket: \(resMysqliSocket.combined)")

        // Test mysqli TCP
        let codeMysqliTCP = """
        $m = @new mysqli('127.0.0.1', 'root', '\(password)', '', \(port));
        if ($m->connect_errno) { echo $m->connect_error; exit(1); }
        $res = $m->query('SELECT 1');
        exit($res ? 0 : 2);
        """
        let resMysqliTCP = Shell.run(executable: php.path, arguments: ["-r", codeMysqliTCP])
        assert(resMysqliTCP.status == 0, "PHP mysqli connects via 127.0.0.1 TCP: \(resMysqliTCP.combined)")

        // Test PDO socket
        let codePDOSocket = """
        try {
            $pdo = new PDO('mysql:unix_socket=\(socket)', 'root', '\(password)');
            $st = $pdo->query('SELECT 1');
            exit($st ? 0 : 2);
        } catch (Exception $e) {
            echo $e->getMessage();
            exit(1);
        }
        """
        let resPDOSocket = Shell.run(executable: php.path, arguments: ["-r", codePDOSocket])
        assert(resPDOSocket.status == 0, "PHP PDO connects via Unix socket: \(resPDOSocket.combined)")

        // Test PDO TCP
        let codePDOTCP = """
        try {
            $pdo = new PDO('mysql:host=127.0.0.1;port=\(port)', 'root', '\(password)');
            $st = $pdo->query('SELECT 1');
            exit($st ? 0 : 2);
        } catch (Exception $e) {
            echo $e->getMessage();
            exit(1);
        }
        """
        let resPDOTCP = Shell.run(executable: php.path, arguments: ["-r", codePDOTCP])
        assert(resPDOTCP.status == 0, "PHP PDO connects via 127.0.0.1 TCP: \(resPDOTCP.combined)")
    } catch {
        assert(false, "Failed to start MariaDB for PHP test: \(error)")
    }
}

func testProFTPDLifecycleAndLogin() {
    print("\n--- Test: ProFTPD Lifecycle & Login ---")
    let controller = ServiceController()
    let settings = CampSettings.load()

    do {
        try ConfigWriter().write(settings: settings)
        try controller.start(.proftpd, settings: settings)
        defer {
            controller.stop(.proftpd, settings: settings)
        }

        assert(controller.status(.proftpd, settings: settings) == .running, "ProFTPD is running after start")

        let ftpPassword = CredentialStore.get(account: CredentialStore.ftpAccount) ?? ""
        let curlResult = Shell.run(
            executable: "/usr/bin/curl",
            arguments: [
                "-s",
                "-u",
                "camp:\(ftpPassword)",
                "ftp://127.0.0.1:\(settings.ftpPort)/"
            ]
        )
        assert(curlResult.status == 0, "ProFTPD accepts curl login and returns exit 0 (got \(curlResult.status): \(curlResult.combined))")
        assert(curlResult.stdout.contains("README.txt"), "ProFTPD directory listing contains README.txt")
        assert(FileManager.default.fileExists(atPath: StackLayout.run.appendingPathComponent("proftpd.delay").path), "ProFTPD created DelayTable in run directory")
    } catch {
        assert(false, "Failed during ProFTPD lifecycle test: \(error)")
    }
}

func testServiceMetrics() {
    print("\n--- Test: ServiceMetrics & Process Tree Aggregation ---")
    let metrics = ServiceMetrics(cpuPercent: 1.54, memoryBytes: 52_428_800)
    assert(metrics.formattedCPU == "1.5%", "Formats CPU percentage to 1 decimal place")
    assert(!metrics.formattedMemory.isEmpty, "Formats memory footprint non-empty: \(metrics.formattedMemory)")
    assert(metrics.summary.contains("1.5% CPU"), "Summary contains formatted CPU: \(metrics.summary)")

    // Test process table parsing
    let processes = ServiceController.parseProcessTable()
    assert(!processes.isEmpty, "Process table parser returns running processes (got \(processes.count))")

    // Test current process metric extraction
    let myPid = getpid()
    let selfMetrics = ServiceController.calculateMetrics(for: myPid, in: processes)
    assert(selfMetrics.memoryBytes > 0, "Calculated non-zero memory for current process: \(selfMetrics.formattedMemory)")
    assert(selfMetrics.cpuPercent >= 0.0, "Calculated non-negative CPU for current process: \(selfMetrics.formattedCPU)")

    // Test synthetic multi-process hierarchy aggregation (e.g. Apache root + child workers)
    let syntheticProcesses: [ProcessRow] = [
        ProcessRow(pid: 1000, ppid: 1, cpu: 0.5, rssKB: 10240), // root
        ProcessRow(pid: 1001, ppid: 1000, cpu: 1.2, rssKB: 5120), // child 1
        ProcessRow(pid: 1002, ppid: 1000, cpu: 0.8, rssKB: 5120), // child 2
        ProcessRow(pid: 1003, ppid: 1001, cpu: 0.3, rssKB: 2048), // grandchild
        ProcessRow(pid: 2000, ppid: 1, cpu: 99.0, rssKB: 99999), // unrelated process
    ]
    let aggregated = ServiceController.calculateMetrics(for: 1000, in: syntheticProcesses)
    let expectedCPU = 0.5 + 1.2 + 0.8 + 0.3 // 2.8
    let expectedBytes: UInt64 = (10240 + 5120 + 5120 + 2048) * 1024
    assert(abs(aggregated.cpuPercent - expectedCPU) < 0.001, "Hierarchy aggregation correctly sums all descendant CPUs (expected \(expectedCPU), got \(aggregated.cpuPercent))")
    assert(aggregated.memoryBytes == expectedBytes, "Hierarchy aggregation correctly sums all descendant RSS memory (expected \(expectedBytes), got \(aggregated.memoryBytes))")
}

func testProjectSystem() {
    print("\n--- Test: Projects & Templates System ---")
    let mgr = ProjectManager.shared
    let settings = CampSettings.standard
    let controller = ServiceController()

    defer {
        let active = mgr.activeProject
        try? ConfigWriter().write(settings: settings, project: active)
    }

    // 1. Feature dependency rules
    let pmaWithoutDB = ProjectFeatures(apache: true, mariadb: false, phpMyAdmin: true, ftp: false)
    assert(!pmaWithoutDB.phpMyAdmin, "phpMyAdmin is disabled when MariaDB is disabled")

    let pmaWithoutApache = ProjectFeatures(apache: false, mariadb: true, phpMyAdmin: true, ftp: false)
    assert(!pmaWithoutApache.phpMyAdmin, "phpMyAdmin is disabled when Apache is disabled")

    let pmaValid = ProjectFeatures(apache: true, mariadb: true, phpMyAdmin: true, ftp: true)
    assert(pmaValid.phpMyAdmin, "phpMyAdmin is enabled when both Apache and MariaDB are enabled")
    assert(pmaValid.summary.contains("Apache") && pmaValid.summary.contains("MariaDB") && pmaValid.summary.contains("phpMyAdmin") && pmaValid.summary.contains("FTP"), "Feature summary lists all enabled features")

    // 2. ID Sanitization
    let slug1 = mgr.sanitizeId(name: "Hello World 123", existingProjects: [])
    assert(slug1 == "hello-world-123", "Sanitizes name to kebab-case slug (got \(slug1))")

    let slugSpecial = mgr.sanitizeId(name: "Super! @#$% Store -- test", existingProjects: [])
    assert(slugSpecial == "super-store-test", "Strips special characters and collapses hyphens (got \(slugSpecial))")

    let dummyProject = CampProject(id: "blog", name: "Blog")
    let slugCollision = mgr.sanitizeId(name: "Blog", existingProjects: [dummyProject])
    assert(slugCollision == "blog-2", "Appends collision suffix on duplicate project id (got \(slugCollision))")

    // Test collision avoidance when directory exists on disk but not in projects config
    let diskCollisionDir = StackLayout.projectsRoot.appendingPathComponent("disk-retained-test", isDirectory: true)
    try? FileManager.default.createDirectory(at: diskCollisionDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: diskCollisionDir) }
    let diskSlugCollision = mgr.sanitizeId(name: "disk-retained-test", existingProjects: [])
    assert(diskSlugCollision == "disk-retained-test-2", "Avoids collision with retained directories on disk (got \(diskSlugCollision))")

    // 3. Project Creation & Template Provisioning
    let testName = "UnitTest Project \(UUID().uuidString.prefix(6))"
    do {
        let project = try mgr.createProject(
            name: testName,
            features: ProjectFeatures(apache: true, mariadb: true, phpMyAdmin: false, ftp: false),
            template: .php,
            settings: settings
        )
        assert(FileManager.default.fileExists(atPath: project.rootUrl.path), "Created project root directory")
        assert(FileManager.default.fileExists(atPath: project.htdocsUrl.path), "Created project htdocs directory")
        assert(FileManager.default.fileExists(atPath: project.mysqlDataUrl.path), "Created project mysql directory")
        assert(project.isMariaDBInitialized, "Created project has initialized MariaDB system tables")
        assert(FileManager.default.fileExists(atPath: project.manifestUrl.path), "Created project manifest project.json")

        let indexFile = project.htdocsUrl.appendingPathComponent("index.php")
        assert(FileManager.default.fileExists(atPath: indexFile.path), "Provisioned PHP template index.php")
        let indexContent = (try? String(contentsOf: indexFile, encoding: .utf8)) ?? ""
        assert(indexContent.contains(testName), "Template content contains rendered project name")

        // Test other templates provisioning
        let blankProj = try mgr.createProject(name: "Blank Test \(UUID().uuidString.prefix(4))", features: .standard, template: .blank, settings: settings)
        defer { try? mgr.deleteProject(id: blankProj.id, moveToTrash: true, settings: settings, controller: ServiceController()) }
        assert(FileManager.default.fileExists(atPath: blankProj.htdocsUrl.appendingPathComponent("index.html").path), "Provisioned Blank template index.html")

        let wpProj = try mgr.createProject(name: "WP Test \(UUID().uuidString.prefix(4))", features: .standard, template: .wordpress, settings: settings)
        defer { try? mgr.deleteProject(id: wpProj.id, moveToTrash: true, settings: settings, controller: ServiceController()) }
        let wpContent = (try? String(contentsOf: wpProj.htdocsUrl.appendingPathComponent("index.php"), encoding: .utf8)) ?? ""
        assert(wpContent.contains("wordpress") || wpContent.contains("WordPress"), "Provisioned WordPress template index.php")

        let pmaTmplProj = try mgr.createProject(name: "PMA Test \(UUID().uuidString.prefix(4))", features: .standard, template: .phpmyadmin, settings: settings)
        defer { try? mgr.deleteProject(id: pmaTmplProj.id, moveToTrash: true, settings: settings, controller: controller) }
        let pmaTmplContent = (try? String(contentsOf: pmaTmplProj.htdocsUrl.appendingPathComponent("index.php"), encoding: .utf8)) ?? ""
        assert(pmaTmplContent.contains("phpmyadmin") || pmaTmplContent.contains("phpMyAdmin"), "Provisioned phpMyAdmin template index.php")

        // 4. ConfigWriter with project
        try ConfigWriter().writeApacheConfig(settings: settings, project: project)
        let httpdConf = try String(contentsOf: StackLayout.conf.appendingPathComponent("httpd.conf"), encoding: .utf8)
        assert(httpdConf.contains(project.htdocsUrl.path), "httpd.conf points DocumentRoot to project htdocs")
        assert(!httpdConf.contains("Alias /phpmyadmin"), "httpd.conf excludes phpMyAdmin alias when feature is disabled")

        // Test with phpMyAdmin enabled
        var pmaProject = project
        pmaProject.features.phpMyAdmin = true
        try ConfigWriter().writeApacheConfig(settings: settings, project: pmaProject)
        let httpdConfPMA = try String(contentsOf: StackLayout.conf.appendingPathComponent("httpd.conf"), encoding: .utf8)
        assert(httpdConfPMA.contains("Alias /phpmyadmin"), "httpd.conf includes phpMyAdmin alias when feature is enabled")

        // 5. Test Project deletion with moveToTrash: false (retain on disk)
        let retainProj = try mgr.createProject(name: "Retain Test \(UUID().uuidString.prefix(4))", features: .standard, template: .blank, settings: settings)
        let retainPath = retainProj.rootUrl.path
        try mgr.deleteProject(id: retainProj.id, moveToTrash: false, settings: settings, controller: controller)
        let afterRetainDelete = mgr.load()
        assert(!afterRetainDelete.projects.contains(where: { $0.id == retainProj.id }), "Project removed from configuration when retained")
        assert(FileManager.default.fileExists(atPath: retainPath), "Project directory remains on disk when moveToTrash is false")
        try? FileManager.default.removeItem(atPath: retainPath)

        // 6. Test Project deletion with moveToTrash: true
        try mgr.deleteProject(id: project.id, moveToTrash: true, settings: settings, controller: controller)
        let postDeleteConfig = mgr.load()
        assert(!postDeleteConfig.projects.contains(where: { $0.id == project.id }), "Project removed from configuration after delete")
        assert(!FileManager.default.fileExists(atPath: project.rootUrl.path), "Project directory moved to Trash")
    } catch {
        assert(false, "Project system test threw error: \(error)")
    }
}

@main
enum CampTests {
    static func main() {
        // `--unit` runs only the tests that need no installed stack under /opt/camp
        // and no writable /Library/Application Support/Camp, e.g. on CI runners.
        let unitOnly = CommandLine.arguments.dropFirst().contains("--unit")

        testCampSettings()
        testPortCheck()
        testTemplateStore()
        testSecrets()
        testShellTimeout()
        testProjectTemplateEscaping()

        if unitOnly {
            finish()
        }

        testCredentialStore()
        testMachOExternalDependencies()
        testStackLayoutAndBinaries()
        testConfigurationSyntax()
        testForeignMyCnfIsolation()
        testServiceControllerIdempotence()
        testPHPDatabaseConnectivity()
        testProFTPDLifecycleAndLogin()
        testServiceMetrics()
        testProjectSystem()

        finish()
    }

    static func finish() -> Never {
        print("\n===============================")
        print("Summary: \(passed) passed, \(failed) failed")
        print("===============================\n")

        if failed > 0 {
            exit(1)
        } else {
            exit(0)
        }
    }
}
