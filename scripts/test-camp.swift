import Foundation
import Security

// Integration tests for an installed Camp stack (/opt/camp and
// /Library/Application Support/Camp). Pure-logic unit tests live in
// Tests/CampCoreTests and run with `swift test`.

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

func testSnapshots() {
    print("\n--- Test: Project Snapshots ---")
    let mgr = ProjectManager.shared
    let settings = CampSettings.load()
    let controller = ServiceController()
    let previousActive = mgr.load().activeProjectId
    guard let client = StackLayout.binary(["bin/mariadb", "bin/mysql"]) else {
        assert(false, "mariadb client not found")
        return
    }
    func sql(_ statement: String) -> ShellResult {
        let password = CredentialStore.get(account: CredentialStore.databaseAccount) ?? ""
        return Shell.run(executable: client.path, arguments: [
            "--socket=\(StackLayout.mysqlSocket.path)", "-u", "root", "--password=\(password)", "-N", "-B", "-e", statement,
        ])
    }

    do {
        let project = try mgr.createProject(
            name: "Snapshot Test \(UUID().uuidString.prefix(4))",
            features: ProjectFeatures(apache: false, mariadb: true, phpMyAdmin: false, ftp: false),
            template: .php,
            settings: settings
        )
        defer {
            try? mgr.deleteProject(id: project.id, moveToTrash: true, settings: settings, controller: controller)
            if let previousActive, previousActive != project.id {
                _ = try? mgr.switchProject(to: previousActive, settings: settings, controller: controller)
            }
        }
        _ = try mgr.switchProject(to: project.id, settings: settings, controller: controller)
        let snapshots = SnapshotManager(settings: settings, controller: controller)
        let index = project.htdocsUrl.appendingPathComponent("index.php")

        // 1. Running server: database is dumped.
        assert(sql("CREATE DATABASE snaptest; CREATE TABLE snaptest.t (v INT); INSERT INTO snaptest.t VALUES (1);").status == 0, "Created test database")
        try "before".write(to: index, atomically: true, encoding: .utf8)
        let first = try snapshots.create(for: project, label: "first")
        assert(first.database == .dump && first.databases.contains("snaptest"), "Running MariaDB is captured as a dump (\(first.database), \(first.databases))")

        try "after".write(to: index, atomically: true, encoding: .utf8)
        _ = sql("INSERT INTO snaptest.t VALUES (2); CREATE DATABASE snapextra;")
        let safety = try snapshots.restore(first, to: project)
        assert(safety.kind == .automatic, "Restore takes an automatic snapshot first")
        assert((try? String(contentsOf: index, encoding: .utf8)) == "before", "Restore puts web files back")
        assert(sql("SELECT COUNT(*) FROM snaptest.t").stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1", "Restore puts table rows back")
        assert(!sql("SHOW DATABASES").stdout.contains("snapextra"), "Restore drops databases created after the snapshot")

        // 2. Stopped server: data folder is copied and swapped back.
        controller.stop(.mariadb, settings: settings)
        let second = try snapshots.create(for: project, label: "stopped")
        assert(second.database == .dataFolder, "Stopped MariaDB is captured as its data folder")
        try controller.start(.mariadb, settings: settings)
        try StackBootstrap().waitForDatabase(port: settings.mariadbPort)
        _ = sql("DROP DATABASE snaptest;")
        _ = try snapshots.restore(second, to: project)
        assert(controller.status(.mariadb, settings: settings) == .running, "MariaDB runs again after a data folder restore")
        assert(sql("SELECT COUNT(*) FROM snaptest.t").stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1", "Data folder restore brings the database back")

        // 3. Delete.
        try snapshots.delete(second)
        assert(!snapshots.list(for: project).contains(where: { $0.id == second.id }), "Deleted snapshot is gone from the list")
    } catch {
        assert(false, "Snapshot test threw error: \(error)")
    }
}

func testDatabaseImportExport() {
    print("\n--- Test: Database import and export ---")
    let controller = ServiceController()
    let settings = CampSettings.load()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("camp-db-test-\(UUID().uuidString)")
    let name = "camp_import_test_\(Int.random(in: 1000...9999))"
    let client = MariaDBClient()
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try controller.start(.mariadb, settings: settings)
        try StackBootstrap().waitForDatabase(port: settings.mariadbPort)
        defer {
            try? client.execute("DROP DATABASE IF EXISTS `\(name)`")
            try? FileManager.default.removeItem(at: folder)
            controller.stop(.mariadb, settings: settings)
        }
        // A phpMyAdmin-style dump that names another database; Camp should
        // put its tables into `name` instead.
        let dump = """
        SET NAMES utf8mb4;
        CREATE DATABASE IF NOT EXISTS `someone_elses_db` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
        USE `someone_elses_db`;
        CREATE TABLE `uczniowie` (`id` int NOT NULL, `imie` varchar(50) NOT NULL, PRIMARY KEY (`id`)) DEFAULT CHARSET=utf8mb4;
        INSERT INTO `uczniowie` VALUES (1,'Łucja'),(2,'Jędrzej');

        """
        let source = folder.appendingPathComponent("lekcja.sql")
        try Data(dump.utf8).write(to: source)
        _ = Shell.run(executable: "/usr/bin/gzip", arguments: ["-k", source.path])
        let transfer = DatabaseTransfer(settings: settings, controller: controller)
        let result = try transfer.importDump(
            try DumpFile.open(source.appendingPathExtension("gz")),
            options: DatabaseImportOptions(target: .database(name)),
            job: DatabaseTransferJob()
        ) { _ in }
        assert(result.databases == [name], "Import reports the target database")
        let databases = try transfer.databases()
        assert(databases.contains(name), "Import created the target database")
        assert(!databases.contains("someone_elses_db"), "Import ignored the dump's own CREATE DATABASE")

        let check = try client.withDefaultsFile { defaults in
            Shell.run(executable: try MariaDBClient.clientPath(), arguments: [
                "--defaults-file=\(defaults.path)", "--default-character-set=utf8mb4", "-N", "-B",
                "-e", "SELECT imie FROM `\(name)`.uczniowie ORDER BY id",
            ])
        }
        assert(check.stdout == "Łucja\nJędrzej\n", "Imported rows keep their Polish letters (got \(check.combined))")

        // Importing again without replace hits the existing table, and keeps the database.
        do {
            _ = try transfer.importDump(try DumpFile.open(source), options: DatabaseImportOptions(target: .database(name)), job: DatabaseTransferJob()) { _ in }
            assert(false, "Re-import without replace should fail on the existing table")
        } catch {
            assert(error.localizedDescription.contains("1050") || error.localizedDescription.contains("already exists"), "Re-import explains the existing table: \(error.localizedDescription)")
        }
        _ = try transfer.importDump(try DumpFile.open(source), options: DatabaseImportOptions(target: .database(name), replaceExisting: true), job: DatabaseTransferJob()) { _ in }
        assert(true, "Re-import with replace succeeds")

        let exported = folder.appendingPathComponent("export.sql.gz")
        try transfer.export(name, to: exported, job: DatabaseTransferJob()) { _ in }
        let text = Shell.run(executable: "/usr/bin/gzip", arguments: ["-dc", exported.path]).stdout
        assert(text.contains("CREATE DATABASE") && text.contains("Jędrzej"), "Export writes a complete, compressed dump")
    } catch {
        assert(false, "Database import/export test threw error: \(error.localizedDescription)")
    }
}

@main
enum CampTests {
    static func main() {
        testCredentialStore()
        testMachOExternalDependencies()
        testStackLayoutAndBinaries()
        testConfigurationSyntax()
        testForeignMyCnfIsolation()
        testServiceControllerIdempotence()
        testPHPDatabaseConnectivity()
        testDatabaseImportExport()
        testProFTPDLifecycleAndLogin()
        testServiceMetrics()
        testProjectSystem()
        testSnapshots()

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
