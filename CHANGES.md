# Changelog

## 2.5.0 (2026-12-23)

### New

- `EXCLUDE_PATHS` in `cleaner.conf`: folders or globs that are never planned or deleted. The cleaner's own state (`~/.cache/fuck-cleanmymac`, `~/.config/fuck-cleanmymac`) is always protected — `~/.cache` is a cleanup target now, so this also prevents a run from deleting its own plan and lock
- Menu bar: one-click quit for apps that stopped responding (force quit, ⚠️ in the menu bar title) and for the heaviest processes (over 150% CPU or a fifth of the RAM), at the top of the menu
- Menu bar: process names say what the process is — the app a helper belongs to, the script and project an interpreter runs (`next dev (kuzyak.in) · node`), what a system daemon does (`Spotlight indexing · mds_stores`)
- `deploy.sh --force` and `--help`
- Project build output (`CLEAN_PROJECT_ARTIFACTS`): `.next`, `.nuxt`, `.turbo`, `dist`, `coverage`, `storybook-static`, `__pycache__` and similar inside git projects under `PROJECT_DIRS`. A folder is planned only when git ignores it, no tracked file lives in it and nothing in it was written for `PROJECT_ARTIFACT_AGE_DAYS` (default 7). `node_modules` is never searched or removed unless you add it to `PROJECT_ARTIFACT_NAMES`
- More developer targets: `~/.cache`, Gradle caches, Rust toolchain downloads and temp files, Yarn Berry cache, Xcode SwiftUI previews and per-platform device logs

### Changed

- Cleanup and size estimates are faster: `du` runs in parallel, slow lookups (`brew cleanup -n`, `docker system df`, `yarn`/`pnpm`/`pip`/`uv cache dir`) are started in the background before the walk and cached for `ESTIMATE_CACHE_TTL`, and `--apply` reads the plan once instead of once per target
- `fc_run_timeout` fallback polls every 0.1 s for the first second and then backs off to 0.5 s: short commands keep their low latency, long ones no longer spawn a sleep process every 100 ms
- Docker cleanup safeguards: `--volumes` is used only when the *negotiated* API version is 1.42+ (Docker 23), i.e. both the client and the server report it — named volumes stay untouched on older setups
- Time Machine snapshots: `--scan` reports local APFS snapshots; `doctor.sh` shows them as info and only warns when free space is below 10 GB
- Summary report: distinguishes the size actually removed (`plan estimate` minus what was kept, or the measured size of the removed items on a plain run) from the APFS free space delta (`df`), and lists the kept size separately
- Tool output is parsed with `LC_ALL=C`, so brew/docker estimates do not break under a localized locale and sizes print `1.2 GB` instead of `1,2 GB`
- `brew cleanup` falls back to the cache folder size when the estimate cannot be parsed, instead of reporting `0 KB`
- The `--apply` summary counts changed items correctly (previously the “outside the folder” count was subtracted twice)

### Fixed

- The quit action re-checks that the PID still belongs to the process shown in the menu (the list can be 15 s old) and refuses PID 0 and 1
- Keyboard lock: a PID file left behind by a power loss no longer shows the keyboard as locked, and `unlock` no longer signals an unrelated process that inherited the PID; lock notifications go through SwiftBar too
- Installer: when SwiftBar is pointed straight at a checkout's `swiftbar/` folder, install/uninstall no longer move the real plugin files to backups or delete its README; `doctor.sh` no longer flags that setup
- Uninstall removes cron lines written as `~/.scripts/…` or `$HOME/.scripts/…` (they survived before and kept calling a missing script), and deletes only its own logs from `~/.scripts/logs` instead of the whole folder
- `deploy.sh` refuses to run when the installed copy has uncommitted changes or commits of its own (`reset --hard` silently discarded them), when started from the installed copy, or with an unknown option
- A missing or too old python3 no longer aborts the whole install; the plugin needs Python 3.9+ (3.8 was claimed but could not run it)
- `doctor.sh` no longer fails on unrelated cron lines such as `cd /x && ./update.sh` or on quoted script paths; the installer no longer takes `db-cleaner.sh` or a commented-out line for an existing schedule
- `health.sh`: load average is read correctly under comma-decimal locales; a failed SMART status or media errors now lead the summary and the notification
- `update.sh`: an offline `softwareupdate` (“Can’t connect to the Apple Software Update server”) is a failed check, not “macOS is up to date”
- `update.sh`: upgrades run with a time limit (60 min for Homebrew and the App Store, 15 for npm/pnpm), so a stuck installer no longer holds the lock while every later run quietly exits; the exit code is non-zero when an upgrade failed, not only when a check failed; pinned Homebrew formulae are no longer reported as “still outdated”; App Store updates that need a password are skipped with a clear message when there is no terminal
- The built-in timeout (used when `timeout` is not installed) stops the whole process tree: a surviving grandchild kept the output pipe open and the script hung past its limit
- Lock: two runs starting at the same moment could both proceed; a state folder that cannot be written is reported as an error (exit 1) instead of looking like “already running”
- `doctor.sh --online` no longer says “checked just now” when GitHub could not be reached
- Installer creates `~/.zshrc` when no shell config exists, so the PATH line is not silently skipped; uninstall removes the PATH line it added
- Clicking the “cleanup completed” notification opened Script Editor, because the notification was posted by `osascript`. When SwiftBar runs the menu bar plugin, notifications of `cleaner.sh`, `update.sh` and `health.sh` are now posted through SwiftBar and a click opens the report of that run. Without SwiftBar the old `osascript` notification is used
- pnpm before 12.25 leaves the global virtual store (`<store>/links`) in place once the last project stops using it: `pnpm store prune` prints “No registered project uses the global virtual store”, removes 0 files and keeps gigabytes. The cleaner now empties that folder after the prune, but only when pnpm reported it unused, no registered project, global install or dlx cache links into it and it was not written within `RECENT_WRITE_GUARD_MIN`
- **Data-loss race:** a folder whose contents were written within `RECENT_WRITE_GUARD_MIN` minutes (default 15) is now kept. Writing into an existing file never changes the folder's own mtime, so the plan's mtime check alone could delete a cache or `/tmp` folder that a running build or editor was still using
- Plan lines that belong to no target (`I` without a matching `T`) are counted and reported instead of being silently ignored
- Safety check `..`/symlink bypass: plans naming `/tmp/../etc` passed validation because the path was only resolved when it existed. Paths are now normalized (including the parent of a path that no longer exists) before the HOME/temp check
- A failed `realpath` (macOS < 12) made every cleanup silently skip as “resolves elsewhere”; the resolved path is now computed once with a portable helper
- The Time Machine hint suggested `tmutil deletelocalsnapshots /`, which takes a snapshot date, not a mount point; it now shows a real date plus `thinlocalsnapshots` for all snapshots


## 2.4.1 (2026-09-24)

### Fixed

- Cleanup reported `❌ Unavailable simulators: failed (exit 72)` on Macs with the Command Line Tools but no Xcode: `xcrun` exists there, `simctl` does not. The target is now offered only when `xcrun --find simctl` succeeds, and the scan explains the skip
- A cleanup command whose tool is missing is reported as a skip instead of a failure


## 2.4.0 (2026-09-19)

### New

- **Cleanup scan** — `cleaner.sh --scan` (alias `--dry-run`): size of every category, exact folders, item counts, why each target is safe to remove, and every skipped target with its reason
- **Plan → apply** — `cleaner.sh --plan` saves the exact files to remove (with modification times); `cleaner.sh --apply` re-validates every folder and removes only files unchanged since the plan. Commands are whitelisted ids, tampered or foreign plans are refused. A normal run uses the same engine
- **doctor.sh** — diagnoses dependencies, installation, configuration (typos, invalid values), permissions (Trash/Full Disk Access, Accessibility), the SwiftBar plugin, cron schedule and recent failures, with a fix for each problem; `--online` checks for toolkit updates
- **SwiftBar** — *Scan*, *Create / Review / Apply Plan* in Clean Up; *Check Setup (doctor)*
- **tests/run.sh** — end-to-end tests in a throw-away HOME (install, plugin, scan/plan/apply, update failures, keyboard lock, doctor, uninstall)

### Fixed

- `update.sh`: a failed check (Homebrew, App Store, npm, pnpm, macOS) was reported as "up to date"; it is now "could not check" with the reason in the log, and the script exits non-zero
- Keyboard unlock reported success before the lock process had stopped; unlock now confirms the stop (SIGTERM, then SIGKILL) and reports a failure otherwise. Two simultaneous locks are prevented with an exclusive lock file
- Installer deleted existing files before linking; they are now moved to `~/.scripts/backups/`. Uninstall removes only its own symlinks
- Installer `chmod +x` made the installed copy look modified and blocked updates (`core.fileMode=false` now)
- Cleanup refused every path when `HOME` contained a symlink
- Health notification showed values twice (`SSD wear: 7%7`)
- QUICKSTART pointed to a non-existent `/main/install.sh`; manual install copied scripts without `lib.sh`

### Changed

- `fc_setup_path` appends missing tool folders instead of overriding the caller's `PATH`
- Installer checks Python 3.8+ and test-runs the SwiftBar plugin before linking it


## 2.3.0 (2026-09-19)

### New

- **SwiftBar: Keyboard Cleaning Mode** — lock the keyboard for 1 min, 5 min or until unlocked, countdown in the menu bar, ⌘⌃⌥K or menu unlock, display kept awake, Accessibility permission check with a shortcut to Settings
- **SwiftBar menu redesign** — *Clean Up* submenu with dry-run preview and last-run summary, Top CPU + Top Memory, System Tools submenu, Disk Utility and Keyboard Cleaning Mode as top-level items, settings shortcut
- **cleaner.sh** — one grouped log line per app, iOS DeviceSupport + old iPhone/iPad firmware, `uv cache prune`, all Chrome/Brave/Edge/Arc profiles, more Electron apps (Windsurf, Discord, Figma, Obsidian, Postman), Xcode simulator caches, per-run counters, `TEMP_FILE_AGE_DAYS`
- **health.sh** — SMART status, power-on hours, media errors, SSD temperature fallback, memory pressure, `HEALTH_EXTERNAL_IP=false`
- **lib.sh** — single-instance lock, log rollover at 1 MB, nvm / pnpm / bun / cargo on `PATH` for cron
- **install.sh** — `--no-pull`, `SWIFTBAR_PLUGIN_DIR`, plugin installed as a symlink to the repository

### Fixed

- Keyboard lock never worked: `fork()` after loading CoreFoundation, 64-bit pointer truncated by ctypes, errors hidden from SwiftBar, unlock delayed until the next key press, `keyboard-lock.py` run by SwiftBar as a separate plugin
- SwiftBar actions broke on paths with spaces (`Application Support`); a submenu parent cannot be clicked
- RAM was overstated: "stored in compressor" (uncompressed size) was counted instead of RAM occupied by the compressor
- SSD wear was never shown (`smartctl -i` has no health data; NVMe drives do not print "SMART support")
- Firewall status was "Unknown"; battery "~0 years" estimate; empty `Time Remaining: 0:00`
- `/tmp` cleanup deleted ssh-agent / tmux sockets and files of running programs
- `~/Library/Caches` always reported ❌ because of a few protected folders (now ⚠️ partial)
- Telegram media cache was never found (`stable/account-*`); Arc cache path; Chrome only cleaned the Default profile
- `gem cleanup` removed old gem versions (not a cache) — dropped
- Log rotation deleted logs during `--dry-run`
- Config file overrode `--verbose` / `--no-notify`
- `update.sh` under cron used Homebrew's npm instead of the nvm one, cut scoped npm names (`@scope/pkg` → `pkg`), could not parse pnpm's table output, reported partial Homebrew failures as a total failure
- `curl … | bash` install: `read` consumed the rest of the script
- Installer reported "Repository updated" even when `git pull` failed; overwrote a custom SwiftBar plugin folder
- Uninstall left cron entries for `update.sh` / `health.sh`
- `deploy.sh` required pushing to GitHub; now deploys local commits

### Changed

- SwiftBar plugin reads CPU / memory from the kernel (no `ps`/`vm_stat`/`sysctl` per refresh): ~150 ms → ~40 ms
- Faster `fc_run_timeout` polling (100 ms), no `tee` per log line, subprocess-free `fc_count_lines`
- Health report no longer runs `system_profiler`

## 2.2.2 (2026-06-22)

### New

- **Keyboard Lock** — SwiftBar menu action to block keyboard input for cleaning; unlock via menu or ⌘⌃⌥K; mouse and display stay active

## 2.2.1 (2026-06-22)

### New

- **VERSION file** — toolkit version tracked in repo root; shown in SwiftBar dropdown menu
- **CPU temperature in menu bar** — SwiftBar status line shows CPU temp when `osx-cpu-temp` or `istats` is available
- **CPU temperature in health notification** — summary notification includes temp reading
- **swiftbar/.swiftbarignore** — excludes README and cache files when repo `swiftbar/` folder is used as SwiftBar plugin directory

### Fixed

- **update.sh / health.sh logging** — both scripts now write to `~/.scripts/logs/update.log` and `health.log` on every run (interactive and cron); previously logs were only created when cron redirected stdout
- **SwiftBar log links** — log entries and logs folder use `/usr/bin/open` for reliable file opening on macOS
- **SwiftBar README plugin error** — install/deploy now set plugin directory to `~/Library/Application Support/SwiftBar/Plugins` and remove accidental `README.md` plugin bundles

### Changed

- Cron examples for `update.sh` and `health.sh` no longer need `>> log` redirect (scripts handle logging internally)
- Added `fc_init_run_log()` helper in `lib.sh` for shared run logging

## 2.2.0 (2026-04-14)

### New

- **Spotify cache cleaning** — clears `com.spotify.client` and `PersistentCache`
- **Chrome cache cleaning** — enabled under `CLEAN_BROWSER_CACHES`
- **deploy.sh** — syncs local repo to installed copy at `~/.scripts/fuck-cleanmymac` via `fetch + reset`; supports `--push` flag
- **uninstall.sh** — dedicated uninstaller wrapper
- **SwiftBar logs submenu** — collapsible submenus for processes and logs (cleanup, update, health); pipe character escaping in log lines
- **SwiftBar script path fallback** — when plugin is a copy (not symlink), falls back to `~/.scripts/` to find scripts

### Fixed

- **Path validation** — `eval echo` replaced with safe `${path/#\~/$HOME}` expansion; temp dir patterns tightened to reject `/tmp-evil` style paths
- **macOS realpath** — removed unsupported `-m` flag
- **npm cache** — fallback to manual `~/.npm` removal when `npm cache clean` fails or npm is not installed
- **Temp dir cleanup** — best-effort mode for `/tmp` and `/var/tmp` (skips system-locked files instead of reporting failure)
- **deploy.sh** — uses `fetch + reset --hard` instead of `pull` to avoid merge conflicts in installed copy
- **Log summary extraction** — matches both `SUMMARY` and `ИТОГО` keywords

### Changed

- Moved `install.sh`, `deploy.sh`, `uninstall.sh` into `scripts/` directory
- Unified summary marker to `SUMMARY:` across all scripts (update.sh was `ИТОГО`)
- SwiftBar UI translated to English
- Removed `cleaner.conf` ghost options (`ALLOWED_PATHS`, `EXCLUDE_PATHS`, `MAX_DEPTH`, `MIN_FILE_AGE_DAYS`) that were never implemented
- Deleted outdated `COMPLETION_REPORT.md` and `STATUS.md`
- Updated `README.md`: project structure, deploy workflow, correct config options, cron examples
- Updated `QUICKSTART.md`: correct config values (`false` not `"no"`), fixed cron example

## 2.1.0 (2024-03-31)

- **Configuration file** (`cleaner.conf`) — multi-location search, 10+ toggles for cleaning targets
- **Dry-run mode** (`--dry-run`) — preview what will be deleted with `🏜 [DRY-RUN]` prefix
- **CLI flags** — `--dry-run`, `--verbose`, `--no-notify`, `--help`
- **SwiftBar plugin** — real-time CPU, RAM, disk monitoring in menu bar; process list with kill action
- Full English translation of all scripts, comments, and documentation
- Added `load_config()`, `parse_arguments()`, `show_help()`, `debug_log()` to cleaner.sh
- Timestamped log files with 90-day auto-rotation
- Path validation blocks system directories (`/`, `/System`, `/usr`, `/bin`, `/sbin`, `/etc`, `/private`)

---

**Compatibility**: macOS 10.12+ / bash 4.0+
