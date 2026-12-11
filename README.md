# Camp

A lightweight, native macOS control panel and local web development stack inspired by XAMPP. Built specifically for Apple Silicon and macOS 14+.

Camp packages and manages Apache HTTP Server, PHP, MariaDB, Perl, ProFTPD, and phpMyAdmin as user-space processes, with any number of isolated projects. No root privileges are needed to run services.

---

## Features

- **Native macOS Experience:** SwiftUI control panel and menu bar extra to start, stop, and restart services individually or all at once, with live CPU and memory use per service.
- **Multiple Projects:** Create isolated projects, each with its own document root, its own MariaDB data directory, and its own set of enabled services. Switching projects reconfigures Apache, MariaDB, and ProFTPD and stops services the new project doesn't use.
- **Snapshots:** Save a project's web files and database together in one click, then roll back to any snapshot. Restoring saves the current state first, so a restore can be undone too.
- **Health Dashboard:** Live CPU and memory graphs for each service over the last five minutes, MariaDB's slow queries (over 1 second), and alerts in the app, the menu bar, and (if you turn them on in Settings) macOS notifications when a service stays busy, uses too much memory, or MariaDB logs a burst of slow queries. The limits are adjustable.
- **Request Inspector:** Turn on recording in Settings or the Requests section to see every PHP request to your sites live, with its request and response headers, status, time taken, peak memory, and the SQL it ran (matched from MariaDB's general log by the connections the request opened). It is off by default because it slows pages a little and grows the logs. Authorization headers are hidden and phpMyAdmin requests are skipped.
- **Database Import and Export:** Drop a `.sql`, `.sql.gz` or `.zip` dump on the Database tab to load it into the active project's MariaDB, with a progress bar and a plain-language error if it fails. Export any database back to `.sql` or `.sql.gz`. phpMyAdmin stays available for everything else.
- **Starter Templates:** New projects can start from a Blank (HTML), Basic PHP, WordPress Ready, or phpMyAdmin Test template.
- **Complete Stack:**
  - **Apache 2.4** (with SSL support)
  - **PHP 8.3**
  - **MariaDB 11.8**
  - **Perl 5.42**
  - **ProFTPD 1.3.9**
  - **phpMyAdmin 5.2** (pre-installed and pre-configured)
- **User-Space & Rootless:** Services run as your user on ports above 1024, without `sudo`.
- **Zero-Config Bootstrap:** Creates configuration files, initializes MariaDB, and stores generated credentials in a file only your account can read on first launch.
- **Camp Share (optional, off by default):** A drop folder that phones and other computers on your Wi-Fi open by scanning a QR code, plus expiring share links with an optional password and download limit.
- **Built-in CLI:** Manage services and projects from the terminal with the same `Camp` binary.
- **Sparkle Updates:** In-app updates via Check for Updates, delivered as EdDSA-signed zip archives.

Exact component versions are pinned in [`stack/versions.env`](stack/versions.env).

---

## Quick Start

### Installation

1. Download the latest `Camp-<version>-*.dmg` from [Releases](https://github.com/Nelmez/camp/releases).
2. Open the disk image and double-click the `.pkg` installer inside. It installs **Camp** into `/Applications` and the server runtime into `/opt/camp`.
3. Launch **Camp** and create your first project.

Existing installations update themselves through **Check for Updates…** in the menu bar extra.

> Release builds are currently unsigned previews (ad-hoc signed, not notarized), so macOS Gatekeeper may warn when you open the installer or the app.

### Default Services & Endpoints

| Service | Protocol / Port | Local URL / Access |
|---|---|---|
| **Web Server (Apache)** | HTTP `8080` / HTTPS `8443` | `http://127.0.0.1:8080/` |
| **phpMyAdmin** | Web | `http://127.0.0.1:8080/phpmyadmin/` (when the active project enables it) |
| **MariaDB** | MySQL `3306` | `127.0.0.1:3306`, user `root` |
| **FTP (ProFTPD)** | FTP `2121` | `127.0.0.1:2121`, user `camp` |

Ports and "Listen on all interfaces" can be changed in **Settings**. By default services only listen on `127.0.0.1`.

> Generated passwords for MariaDB and FTP are shown after the first setup. Copy them from the Database and FTP tabs, or print them with `Camp passwords`.
>
> Camp keeps them in `/Library/Application Support/Camp/conf/.credentials`, readable only by your account (mode 600). phpMyAdmin needs the MariaDB password too, so it is also in `conf/camp-web.php` with the same permissions. Camp does not use the Keychain: its ad-hoc signature changes with each update, so the Keychain would ask for access after every update. Passwords that older versions put in the Keychain move into the file the first time Camp reads them.

---

## Projects

Each project gets its own folder and can turn services on or off:

| Feature | What it enables |
|---|---|
| Apache & PHP | Serves the project's `htdocs` folder |
| MariaDB | Runs MariaDB with the project's own data directory |
| phpMyAdmin | Exposes `/phpmyadmin` (needs Apache and MariaDB) |
| FTP | Runs ProFTPD with the project folder as the FTP home |

Only one project is active at a time. Its `htdocs` folder is Apache's document root, so the active project is always served at `http://127.0.0.1:8080/`.

### Snapshots

A snapshot saves a project's `htdocs` folder and its database at the same moment. Take one in the **Snapshots** section (or **Take Snapshot** in the project menu) before a risky plugin update or migration, and restore it if things go wrong.

- While the project's MariaDB is running, Camp saves its databases with `mariadb-dump --single-transaction`, so the site keeps working. The `mysql` system database is left out, so restoring never changes Camp's root password; database users your app created are not part of a dump.
- While MariaDB is stopped, Camp copies the whole data folder instead.
- Restoring first takes an automatic snapshot of the current state, then puts the files and database back. Databases created after the snapshot are dropped. A dump can only be restored into the active project.

Snapshots are kept until you delete them. Deleting a project with `--trash` (or the Trash option in the app) moves its snapshots to the Trash too.

If you used Camp before projects existed, the main window offers to import your existing `htdocs` and database as a project, and the CLI imports it automatically as a project named `default`.

---

## Camp Share

Camp Share is off until you turn it on in **Settings → Camp Share**. When it is off, nothing listens. When it is on:

- Camp runs a small web server inside the app on port `8765` (configurable), bound only to this Mac's Wi-Fi or Ethernet address, never to `0.0.0.0` and never on the internet. Connections from outside private and link-local address ranges are closed.
- The **Share** section shows a QR code for the drop folder (`~/Downloads/Camp Share` by default). Phones can send files to the Mac and download what is in the folder. The QR code carries an access key that changes each time Camp Share starts; the first visit swaps it for a cookie.
- **Share links** serve one file, or a zip of a folder or the active project's site files. Each link has a random 32-character token, expires after 1 hour, 1 day, or 7 days, and can have a download limit and a password (stored as a salted PBKDF2 hash). Ten wrong passwords lock a link. Opening a link shows a page; the download itself is a button, so chat app link previews do not use up downloads.
- Links are kept in `conf/share-links.json` (readable only by your account) and stop working whenever Camp Share is off.

---

## File Layout

Camp separates the application and server binaries from your data:

- **Application:** `/Applications/Camp.app`
- **Server runtime:** `/opt/camp/` (also linked as `/Library/Application Support/Camp/stack`)
- **Data root:** `/Library/Application Support/Camp/`
  - `projects/<id>/htdocs`: a project's document root
  - `projects/<id>/mysql`: a project's MariaDB data
  - `snapshots/<id>/<snapshot>`: a project's snapshots (`files.tar.gz` plus `database.sql.gz` or `mysql.tar.gz`)
  - `projects.json`: the project list and the active project
  - `conf/`: generated `httpd.conf`, `my.cnf`, `php.ini`, and `proftpd.conf`
  - `logs/`: Apache, MariaDB, and ProFTPD logs
  - `phpmyadmin/` or `htdocs/phpmyadmin/`: the shared phpMyAdmin install

---

## Command Line Interface

The CLI is built into the app binary. Running it with a command performs that command and exits instead of opening the window:

```sh
alias camp="/Applications/Camp.app/Contents/MacOS/Camp"
```

### Services

```sh
# Active project, service state with CPU and memory, PHP and Perl versions
camp status

# Start or stop services (defaults to all)
camp start [apache|mariadb|proftpd|all]
camp stop [apache|mariadb|proftpd|all]

# Print the MariaDB and FTP passwords
camp passwords

# Run first-time setup and print any newly generated passwords
camp bootstrap

# Regenerate config files for the active project
camp rewrite
```

`camp start` only starts services the active project enables, so `camp start all` on a project without FTP leaves ProFTPD stopped.

### Projects

```sh
# List projects; the active one is marked with *
camp project list

# Show the active project
camp project current

# Create a project (it becomes active if it is the first one)
camp project create <name> [--template blank|php|wordpress|phpmyadmin]
camp project create <name> [--apache] [--mariadb] [--phpmyadmin] [--ftp]

# Make another project active
camp project switch <name-or-id>

# Remove a project from Camp; --trash also moves its files and database to the Trash
camp project delete <name-or-id> [--trash]
```

Without feature flags, the template decides which services are on: `blank` and `php` enable Apache, `wordpress` adds MariaDB, and `phpmyadmin` adds MariaDB and phpMyAdmin. `--phpmyadmin` turns on Apache and MariaDB as well. Without `--trash`, `delete` leaves the project folder on disk.

### Snapshots

```sh
# List the active project's snapshots, newest first
camp snapshot list

# Save the web files and database, with an optional label
camp snapshot create "Before plugin update"

# Roll back (the current state is saved as an automatic snapshot first)
camp snapshot restore <snapshot-id|latest>

# Delete a snapshot
camp snapshot delete <snapshot-id>
```

Every snapshot command takes `--project <name-or-id>` to act on a project other than the active one.

### Databases

```sh
# List the active project's databases
camp db list

# Import a dump (.sql, .sql.gz, or a .zip with a .sql inside)
camp db import ~/Downloads/lesson.sql
camp db import lesson.sql.gz --into shop --replace
camp db import homework.zip --entry homework/shop.sql
camp db import full-server.sql --as-in-file

# Export a database; a name ending in .gz is compressed
camp db export shop
camp db export shop ~/Desktop/shop.sql.gz
```

Imports stream the file straight into the `mariadb` client, so they are not limited by PHP's upload size the way phpMyAdmin is. By default everything goes into one database: the one the dump creates, or one named after the file, created with `utf8mb4` if it does not exist. The dump's own `CREATE DATABASE`, `DROP DATABASE` and `USE` lines are skipped, so a dump made on another machine loads under whatever name you pick. `--into` picks the database, `--replace` empties it first, and `--as-in-file` runs those lines instead (for dumps of several databases). If an import into a new database fails, Camp removes the half-imported database. MariaDB starts automatically if it is not running. Exports include `CREATE DATABASE` and `USE`, so phpMyAdmin or `mariadb < file` can load them too.

---

## Building from Source

### Prerequisites

- Apple Silicon Mac running macOS 14 Sonoma or newer
- Xcode Command Line Tools (`xcode-select --install`)
- CMake (`brew install cmake`)

### Build Steps

Clone the repository and compile the stack:

```sh
git clone https://github.com/Nelmez/camp.git
cd camp

# Build the complete Camp.app bundle (compiles stack and app)
./scripts/bundle-app.sh

# Or build Swift targets directly
swift build -c release
```

To create an unsigned local installer package and DMG preview:

```sh
./scripts/package-installer.sh --local-unsigned
./scripts/package-dmg.sh --local-unsigned
```

### Tests

```sh
# Unit tests (Swift Testing, Tests/CampCoreTests): no installed stack needed; CI runs these
swift test

# Integration tests: need the stack installed under /opt/camp (start and stop services)
./scripts/test-camp.sh
```

CI (`.github/workflows/ci.yml`) builds Camp and runs the unit tests on an Apple silicon macOS runner for every push to `main` and every pull request.

---

## License

Camp is open source licensed under the [MIT License](LICENSE).
