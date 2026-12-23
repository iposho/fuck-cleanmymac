#!/bin/bash
# End-to-end tests in a throw-away HOME. No network, no sudo, nothing outside the sandbox
# is modified: git/osascript/open/crontab/defaults/brew/mas/npm/softwareupdate are stubbed.
#
# Usage: tests/run.sh [-k]   (-k keeps the sandbox for inspection)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
KEEP=false
[[ "${1:-}" == "-k" ]] && KEEP=true

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/fcm-tests.XXXXXX")
REAL_HOME="$HOME"
export HOME="$SANDBOX/home"
STUBS="$SANDBOX/stubs"
mkdir -p "$HOME" "$STUBS"
export PATH="$STUBS:/usr/bin:/bin:/usr/sbin:/sbin"
export FC_NO_NOTIFY=true HEALTH_EXTERNAL_IP=false PYTHONDONTWRITEBYTECODE=1 FC_NONINTERACTIVE=true

cleanup() {
    if [[ "$KEEP" == true ]]; then
        echo "Sandbox kept: $SANDBOX"
    else
        chmod -R u+w "$SANDBOX" 2>/dev/null
        rm -rf "$SANDBOX"
    fi
}
trap cleanup EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ✗ %s\n' "$1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" | sed 's/^/      /' | tail -15; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
contains() { printf '%s' "$1" | grep -qF -- "$2"; }
section() { printf '\n▶ %s\n' "$1"; }

stub() {  # stub <name> <body>
    printf '#!/bin/bash\n%s\n' "$2" > "$STUBS/$1"
    chmod +x "$STUBS/$1"
}
stub osascript 'exit 0'
stub open 'echo "open $*" >> "$HOME/open.log"'
stub defaults 'exit 1'          # no SwiftBar preferences
stub crontab 'if [ "$1" = -l ]; then cat "$HOME/crontab" 2>/dev/null; else cat > "$HOME/crontab"; fi'
stub yarn 'exit 0'
stub pnpm 'exit 0'

# A snapshot of the working tree as a local git repo = what the installer clones.
SNAPSHOT="$SANDBOX/snapshot"
mkdir -p "$SNAPSHOT"
rsync -a --exclude .git --exclude .history --exclude '__pycache__' --exclude .DS_Store "$REPO/" "$SNAPSHOT/"
git -C "$SNAPSHOT" init -q -b main
git -C "$SNAPSHOT" -c user.email=t@t -c user.name=t add -A
git -C "$SNAPSHOT" -c user.email=t@t -c user.name=t commit -qm snapshot
INSTALL_DIR="$HOME/.scripts/fuck-cleanmymac"
PLUGINS="$SANDBOX/Plugins"

# ---------------------------------------------------------------------------
section "install into an empty HOME"
mkdir -p "$HOME/.scripts" "$PLUGINS/$(printf 'system-monitor.5s.py')"
echo "my own script" > "$HOME/.scripts/health.sh"             # foreign file → backup
echo "x" > "$PLUGINS/system-monitor.5s.py/system-monitor.5s.py" # old per-plugin folder → backup
echo "other" > "$PLUGINS/other.1m.sh"
touch "$HOME/.zshrc"

out=$(FC_REPO_URL="$SNAPSHOT" SWIFTBAR_PLUGIN_DIR="$PLUGINS" \
    bash "$SNAPSHOT/scripts/install.sh" --skip-deps --skip-cron < /dev/null 2>&1)
rc=$?
check "installer exits 0" test "$rc" -eq 0
[[ "$rc" -eq 0 ]] || bad "installer output" "$out"
check "repository cloned" test -f "$INSTALL_DIR/lib.sh"
for s in cleaner health update; do
    check "~/.scripts/$s.sh → installed copy" test "$(readlink "$HOME/.scripts/$s.sh")" = "$INSTALL_DIR/$s.sh"
done
check "foreign health.sh backed up, not deleted" \
    bash -c 'grep -qx "my own script" "$HOME"/.scripts/backups/*/health.sh'
check "config created" test -f "$HOME/.config/fuck-cleanmymac/cleaner.conf"
check "PATH line added to .zshrc" grep -q '.scripts' "$HOME/.zshrc"
if [[ -d /Applications/SwiftBar.app || -d "$REAL_HOME/Applications/SwiftBar.app" ]]; then
    check "plugin is a symlink into the install" \
        test "$(readlink "$PLUGINS/system-monitor.5s.py")" = "$INSTALL_DIR/swiftbar/system-monitor.5s.py"
    check "old plugin folder backed up" \
        bash -c 'test -f "$HOME"/.scripts/backups/*/system-monitor.5s.py/system-monitor.5s.py'
    check "other plugins untouched" test -f "$PLUGINS/other.1m.sh"
    check "plugin test run reported" contains "$out" "Plugin test run OK"
else
    echo "  - SwiftBar.app not installed: plugin checks skipped"
fi

check "doctor.sh linked" test "$(readlink "$HOME/.scripts/doctor.sh")" = "$INSTALL_DIR/doctor.sh"
chmod 644 "$INSTALL_DIR/lib.sh"; chmod 755 "$INSTALL_DIR/lib.sh"
check "installed tree stays clean after chmod (updates not blocked)" \
    test -z "$(git -C "$INSTALL_DIR" status --porcelain --untracked-files=no)"

section "re-install is idempotent"
out=$(FC_REPO_URL="$SNAPSHOT" SWIFTBAR_PLUGIN_DIR="$PLUGINS" \
    bash "$INSTALL_DIR/scripts/install.sh" --no-pull --skip-deps --skip-cron < /dev/null 2>&1)
check "second run exits 0" test $? -eq 0
check "no new backups for our own symlinks" bash -c '! printf "%s" "$1" | grep -q "moved to"' _ "$out"

# ---------------------------------------------------------------------------
section "SwiftBar plugin"
out=$(env -i HOME="$HOME" PATH=/usr/bin:/bin /usr/bin/python3 "$INSTALL_DIR/swiftbar/system-monitor.5s.py" 2>&1)
check "runs with system python and a minimal PATH" test $? -eq 0
check "menu bar line has no colour override" bash -c 'printf "%s\n" "$1" | head -1 | grep -q "| size=11$"' _ "$out"
check "paths in actions are quoted" bash -c '! printf "%s" "$1" | grep -E "bash=/[^\" ]* [^|]*param" | grep -v "bash=/usr/bin/open" | grep -q .' _ "$out"

# ---------------------------------------------------------------------------
section "cleaner: scan, plan, apply"
C="$HOME/Library/Caches"
mkdir -p "$C/keep-me" "$C/old" "$HOME/.Trash"
dd if=/dev/zero of="$C/old/blob" bs=1024 count=2048 2>/dev/null
# "old" must look like an old cache folder: RECENT_WRITE_GUARD_MIN keeps anything written
# in the last few minutes, which is exactly what a folder created a second ago looks like.
OLD_STAMP=$(date -v-1H '+%Y%m%d%H%M.%S')
touch -t "$OLD_STAMP" "$C/old/blob" "$C/old"
touch "$C/stable"
cat > "$HOME/.config/fuck-cleanmymac/cleaner.conf" <<'EOF'
CLEAN_DOCKER=false
CLEAN_PACKAGE_MANAGERS=false
CLEAN_TEMP_FILES=false
EOF
CLEANER="$INSTALL_DIR/cleaner.sh"

out=$(bash "$CLEANER" --scan --no-notify 2>&1)
check "scan shows size and path" bash -c 'printf "%s" "$1" | grep -qE "User caches +[0-9.]+ (KB|MB)"' _ "$out"
check "scan shows the folder and item count" contains "$out" "~/Library/Caches ("
check "scan lists disabled categories as skipped" contains "$out" "disabled in cleaner.conf"
check "scan deletes nothing" test -f "$C/old/blob"

bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
PLAN="$HOME/.cache/fuck-cleanmymac/cleanup-plan.tsv"
check "plan written with private permissions" test "$(stat -f %Lp "$PLAN")" = 600
sleep 1.1
touch "$C/keep-me"             # changed after the plan → kept
touch "$C/new-after-plan"      # not in the plan → kept
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "apply removes planned, unchanged items" test ! -e "$C/old"
check "apply keeps items changed since the plan" test -e "$C/keep-me"
check "apply keeps items created after the plan" test -e "$C/new-after-plan"
check "apply reports kept items" contains "$out" "changed or in use — kept"
check "applied plan is archived" test -f "$PLAN.applied"

bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
C_REAL=$(cd "$C" && pwd -P)
printf 'C\t90\tX\tEvil cmd\trm -rf ~\t0\tx\nT\t91\tX\tEvil dir\t/etc\t0\t1\tx\nI\t91\t0\t/etc/hosts\nT\t92\tX\tEvil item\t%s\t0\t1\tx\nI\t92\t0\t/etc/passwd\n' "$C_REAL" >> "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "unknown command id refused" contains "$out" "unknown command 'rm -rf ~' in plan — refused"
check "folder outside safe paths refused" contains "$out" "path refused by safety checks (/etc)"
check "item outside its folder refused" contains "$out" "outside ~/Library/Caches — refused"
check "/etc untouched" test -f /etc/hosts

# A tool that is not installed (bun here) is a skip, not a failure
bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
printf 'C\t93\t%s\tbun cache\tbun_cache\t0\tdownload cache\n' "🗑  System" >> "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "missing tool is skipped, not an error" contains "$out" "bun cache: its tool is not available — skipped"
check "missing tool does not count as a failure" bash -c '! printf "%s" "$1" | grep -q "bun cache.*❌\|❌.*bun cache"' _ "$out"

bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
chmod 666 "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "world-writable plan refused" contains "$out" "writable by others"

# --- exclusions, protected state, path normalization --------------------------
section "cleaner: exclusions and path normalization"
mkdir -p "$HOME/.cache/tool-a" "$HOME/.cache/fuck-cleanmymac"
echo "keep" > "$HOME/.cache/tool-a/data"
printf 'CLEAN_DOCKER=false\nCLEAN_PACKAGE_MANAGERS=true\nCLEAN_TEMP_FILES=false\nEXCLUDE_PATHS=("$HOME/.cache/tool-a")\n' \
    > "$HOME/.config/fuck-cleanmymac/cleaner.conf"
bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
check "excluded folder is not planned" \
    bash -c '! grep -q "\.cache/tool-a" "$1"' _ "$PLAN"
check "cleaner state is never planned" \
    bash -c '! grep -E "^[TIC]\t" "$1" | grep -q "cache/fuck-cleanmymac"' _ "$PLAN"
check "other cache folders are still planned" bash -c 'grep -q "cache" "$1"' _ "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "excluded folder survives apply" test -f "$HOME/.cache/tool-a/data"

bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
printf 'T\t94\tX\tEscape via ..\t/tmp/../etc\t0\t1\tx\nI\t94\t0\t/etc/hosts\n' >> "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "path with .. is normalized before the safety check" \
    contains "$out" "path refused by safety checks (/tmp/../etc)"
check "/etc untouched after .. attempt" test -f /etc/hosts

bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
printf 'T\t95\tX\tExcluded by config\t%s\t0\t1\tx\nI\t95\t0\t%s/.cache/tool-a/data\n' \
    "$HOME/.cache" "$HOME" >> "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "apply honors EXCLUDE_PATHS from the config" test -f "$HOME/.cache/tool-a/data"

# pip exits 1 with "ERROR: No matching packages" when its cache is already empty
stub pip3 'if [ "$1" = cache ]; then echo "ERROR: No matching packages" >&2; exit 1; fi'
bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
printf 'C\t96\t%s\tpip cache\tpip_cache\t0\tdownload cache\n' "📦 Developer caches" >> "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "empty pip cache is a success, not a failure" contains "$out" "pip cache: done"

# --- recent writes, orphan plan lines, summary accounting ----------------------
section "cleaner: recent writes and plan integrity"
mkdir -p "$C/idle/sub" "$C/active/sub"
echo idle > "$C/idle/sub/file"
echo active > "$C/active/sub/file"
# Back-date the idle folder's contents so only the active one counts as "recent".
touch -t "$OLD_STAMP" "$C/idle/sub/file" "$C/idle/sub" "$C/idle"
printf 'CLEAN_DOCKER=false\nCLEAN_PACKAGE_MANAGERS=false\nCLEAN_TEMP_FILES=false\n' \
    > "$HOME/.config/fuck-cleanmymac/cleaner.conf"
bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
echo more >> "$C/active/sub/file"   # writing inside does not change the folder's mtime
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "folder with a recent write inside is kept" test -f "$C/active/sub/file"
check "idle folder is still removed" test ! -e "$C/idle"
check "kept folder is reported as in use" contains "$out" "changed or in use"
check "summary separates removed from kept size" contains "$out" "Kept (changed, in use or locked)"

# A plain run has no plan sizes: the summary must measure what it actually removed.
mkdir -p "$C/run-old/sub"
dd if=/dev/zero of="$C/run-old/sub/blob" bs=1024 count=1024 2>/dev/null
touch -t "$OLD_STAMP" "$C/run-old/sub/blob" "$C/run-old/sub" "$C/run-old"
out=$(bash "$CLEANER" --no-notify 2>&1)
check "run mode still removes old folders" test ! -e "$C/run-old"
check "run mode reports the measured size" contains "$out" "Removed: ~"

bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
printf 'I\t999\t0\t%s/nothing\n' "$HOME" >> "$PLAN"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "item that belongs to no target is reported" contains "$out" "belong to no target"

# --- build output inside git projects ------------------------------------------
section "cleaner: project build artifacts"
P="$HOME/code/app"
mkdir -p "$P/src" "$P/.next/cache" "$P/dist" "$P/coverage" "$P/node_modules/pkg/dist" \
    "$P/packages/ui/dist" "$HOME/code/tracked/dist" "$HOME/code/loose/dist"
echo code > "$P/src/index.js"
printf '.next/\ndist/\nnode_modules/\n' > "$P/.gitignore"
dd if=/dev/zero of="$P/.next/cache/blob" bs=1024 count=1024 2>/dev/null
for f in "$P/dist/app.js" "$P/coverage/lcov.info" "$P/node_modules/pkg/dist/index.js" \
    "$P/packages/ui/dist/ui.js" "$HOME/code/tracked/dist/keep.js" "$HOME/code/loose/dist/x.js"; do
    echo built > "$f"
done
printf 'dist/\n' > "$HOME/code/tracked/.gitignore"
for repo in "$P" "$HOME/code/tracked"; do
    git -C "$repo" init -q -b main
    git -C "$repo" -c user.email=t@t -c user.name=t add -A
done
git -C "$HOME/code/tracked" add -f dist/keep.js      # ignored by pattern, but tracked
git -C "$P" -c user.email=t@t -c user.name=t commit -qm init
git -C "$HOME/code/tracked" -c user.email=t@t -c user.name=t commit -qm init
# Everything is "old" except app/dist, which was built just now.
AGED_STAMP=$(date -v-30d '+%Y%m%d%H%M.%S')
for d in "$P/.next" "$P/coverage" "$P/node_modules" "$P/packages/ui/dist" \
    "$HOME/code/tracked/dist" "$HOME/code/loose/dist"; do
    find "$d" -exec touch -t "$AGED_STAMP" {} +
done
printf 'CLEAN_DOCKER=false\nCLEAN_PACKAGE_MANAGERS=false\nCLEAN_TEMP_FILES=false\nPROJECT_DIRS=("$HOME/code")\n' \
    > "$HOME/.config/fuck-cleanmymac/cleaner.conf"
out=$(bash "$CLEANER" --plan --no-notify 2>&1)
check "scan reports the projects category" contains "$out" "Build artifacts in projects"
check "recently built folder is reported as kept" contains "$out" "1 folder kept (written in the last 7 days)"
out=$(bash "$CLEANER" --apply --no-notify 2>&1)
check "old ignored build folder is removed" test ! -e "$P/.next"
check "build folder of a workspace package is removed" test ! -e "$P/packages/ui/dist"
check "recently built folder is kept" test -f "$P/dist/app.js"
check "folder that git does not ignore is kept" test -f "$P/coverage/lcov.info"
check "folder with a tracked file is kept" test -f "$HOME/code/tracked/dist/keep.js"
check "folder outside a git project is kept" test -f "$HOME/code/loose/dist/x.js"
check "node_modules is never searched" test -f "$P/node_modules/pkg/dist/index.js"
check "sources are untouched" test -f "$P/src/index.js"
check "project tree stays clean for git" test -z "$(git -C "$P" status --porcelain)"

mkdir -p "$P/.next/cache"; echo x > "$P/.next/cache/blob"
find "$P/.next" -exec touch -t "$AGED_STAMP" {} +
printf 'CLEAN_DOCKER=false\nCLEAN_PACKAGE_MANAGERS=false\nCLEAN_TEMP_FILES=false\nCLEAN_PROJECT_ARTIFACTS=false\nPROJECT_DIRS=("$HOME/code")\n' \
    > "$HOME/.config/fuck-cleanmymac/cleaner.conf"
out=$(bash "$CLEANER" --no-notify -v 2>&1)
check "CLEAN_PROJECT_ARTIFACTS=false leaves projects alone" test -e "$P/.next"
check "disabled category is listed as skipped" contains "$out" "project artifacts: disabled in cleaner.conf"

# --- pnpm: global virtual store that prune leaves behind ---------------------
section "pnpm: orphaned global virtual store"
STORE="$HOME/Library/pnpm/store/v11"
stub pnpm 'case "$*" in
    "store path") echo "$HOME/Library/pnpm/store/v11" ;;
    "store prune") echo "No registered project uses the global virtual store"; echo "Removed 0 files (0 bytes)" ;;
esac'
pnpm_fixture() {
    rm -rf "$STORE" "$HOME/code/pn"
    mkdir -p "$STORE/links/@/left-pad/1.0.0" "$STORE/projects" "$HOME/code/pn/node_modules"
    echo pkg > "$STORE/links/@/left-pad/1.0.0/index.js"
    find "$STORE/links" -exec touch -t "$AGED_STAMP" {} +
    ln -s "$HOME/code/pn" "$STORE/projects/abc123"
}
pnpm_apply() {
    printf 'CLEAN_DOCKER=false\nCLEAN_PACKAGE_MANAGERS=false\nCLEAN_TEMP_FILES=false\nCLEAN_PROJECT_ARTIFACTS=false\n' \
        > "$HOME/.config/fuck-cleanmymac/cleaner.conf"
    bash "$CLEANER" --plan --no-notify > /dev/null 2>&1
    printf 'C\t97\t%s\tpnpm store\tpnpm_prune\t0\tunused packages\n' "📦 Developer caches" >> "$PLAN"
    bash "$CLEANER" --apply --no-notify 2>&1
}
pnpm_fixture
out=$(pnpm_apply)
check "unused global virtual store is emptied" test ! -e "$STORE/links/@"
check "the store folder itself stays" test -d "$STORE/links"
check "report says what was removed" contains "$out" "removed the unused global virtual store"

pnpm_fixture
ln -s "$STORE/links/@/left-pad/1.0.0" "$HOME/code/pn/node_modules/left-pad"
out=$(pnpm_apply)
check "store linked from a project is kept" test -f "$STORE/links/@/left-pad/1.0.0/index.js"
check "report says why it was kept" contains "$out" "still linked from a project — kept"

pnpm_fixture
echo fresh > "$STORE/links/@/left-pad/1.0.0/new.js"
out=$(pnpm_apply)
check "store written a moment ago is kept" test -f "$STORE/links/@/left-pad/1.0.0/new.js"

pnpm_fixture
stub pnpm 'case "$*" in
    "store path") echo "$HOME/Library/pnpm/store/v11" ;;
    "store prune") echo "Removed 0 files (0 bytes)" ;;
esac'
out=$(pnpm_apply)
check "store is kept unless pnpm itself reports it unused" test -f "$STORE/links/@/left-pad/1.0.0/index.js"
stub pnpm 'exit 0'
rm -rf "$HOME/Library/pnpm" "$HOME/code"

# --- menu bar: readable process names, guarded quit ---------------------------
section "SwiftBar plugin: process names and quit"
out=$(/usr/bin/python3 - "$INSTALL_DIR/swiftbar/system-monitor.5s.py" <<'PYEOF' 2>&1
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("monitor", sys.argv[1])
spec = importlib.util.spec_from_loader("monitor", loader)
m = importlib.util.module_from_spec(spec)
sys.argv = [sys.argv[1]]
loader.exec_module(m)
cases = [
    (("node", "/usr/local/bin/node", "node /Users/me/site/node_modules/.bin/next dev -p 3000"), "next dev (site) · node"),
    (("python3.12", "/usr/bin/python3.12", "python3.12 -m http.server 8000"), "http.server 8000 · python3.12"),
    (("mds_stores", "/System/Library/mds_stores", ""), "Spotlight indexing · mds_stores"),
    (("Google Chrome Helper (Renderer)", "/Applications/Google Chrome.app/Contents/Frameworks/X/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)", ""), "Google Chrome — Helper (Renderer)"),
    (("Safari", "/Applications/Safari.app/Contents/MacOS/Safari", ""), "Safari"),
    (("node", "/usr/local/bin/node", "node"), "node"),
]
for args, want in cases:
    got = m.describe(*args)
    print("OK" if got == want else f"MISMATCH {args[0]!r}: {got!r} != {want!r}")
PYEOF
)
check "process names are readable" bash -c '[ "$(printf "%s\n" "$1" | grep -c "^OK$")" -eq 6 ] && ! printf "%s" "$1" | grep -q MISMATCH' _ "$out"
[[ "$out" == *MISMATCH* || "$out" == *Traceback* ]] && bad "describe output" "$out"
sleep 30 & VICTIM=$!
/usr/bin/python3 "$INSTALL_DIR/swiftbar/system-monitor.5s.py" kill "$VICTIM" not-sleep
check "quit is refused when the PID is another process" kill -0 "$VICTIM"
/usr/bin/python3 "$INSTALL_DIR/swiftbar/system-monitor.5s.py" kill 1 launchd; rc=$?
check "PID 1 is never signalled" test "$rc" -ne 0
/usr/bin/python3 "$INSTALL_DIR/swiftbar/system-monitor.5s.py" kill "$VICTIM" sleep force
sleep 0.3
check "quit works when the name matches" bash -c '! kill -0 "$1" 2>/dev/null' _ "$VICTIM"

# --- shared helpers: lock and timeout ------------------------------------------
section "lib: lock and timeout"
LOCKS="$HOME/.cache/fuck-cleanmymac"
lock_try() { bash -c 'source "$1/lib.sh"; fc_acquire_lock probe; echo "rc=$?"' _ "$INSTALL_DIR" 2>&1; }
rm -rf "$LOCKS/probe.lock"; mkdir -p "$LOCKS/probe.lock"
check "a lock that is being created is respected" contains "$(lock_try)" "rc=1"
touch -t "$OLD_STAMP" "$LOCKS/probe.lock"
check "a stale lock without a PID is reclaimed" contains "$(lock_try)" "rc=0"
mkdir -p "$LOCKS/probe.lock"; echo 999999 > "$LOCKS/probe.lock/pid"
check "a lock of a dead PID is reclaimed" contains "$(lock_try)" "rc=0"
mkdir -p "$LOCKS/probe.lock"; echo $$ > "$LOCKS/probe.lock/pid"
check "a lock of a live PID is respected" contains "$(lock_try)" "rc=1"
rm -rf "$LOCKS/probe.lock"
chmod 555 "$LOCKS"
out=$(lock_try)
chmod 755 "$LOCKS"
check "an unwritable state folder is an error, not 'already running'" contains "$out" "rc=2"
# Fallback timeout (no timeout(1) on PATH): the grandchild must die too, or a caller reading
# the output would wait for it.
mkdir -p "$SANDBOX/nobin"
for tool in bash sleep pgrep kill date stat cat mkdir rm; do ln -sf "$(command -v $tool)" "$SANDBOX/nobin/$tool"; done
t0=$(date +%s)
out=$(PATH="$SANDBOX/nobin" bash -c 'source "$1/lib.sh"; fc_run_timeout 1 bash -c "sleep 20 & wait"; echo "rc=$?"' _ "$INSTALL_DIR" 2>&1)
t1=$(date +%s)
check "fallback timeout returns 124" contains "$out" "rc=124"
check "fallback timeout does not wait for grandchildren" test $((t1 - t0)) -lt 8

# --- notifications: SwiftBar owns them, so a click opens the report -----------
section "notifications"
echo report > "$HOME/report.log"
notify() {  # notify <pgrep exit code>: sends one notification, prints what was called
    : > "$HOME/open.log"; : > "$HOME/osascript.log"
    stub pgrep "exit $1"
    stub osascript 'echo "$*" >> "$HOME/osascript.log"'
    SWIFTBAR_PLUGIN_DIR="$PLUGINS" bash -c 'source "$1/lib.sh"; fc_notify "fuck cleanmymac" "Freed 1.5 GB & more" "Готово" "$HOME/report.log"' _ "$INSTALL_DIR"
    cat "$HOME/open.log" "$HOME/osascript.log"
}
touch "$PLUGINS/system-monitor.5s.py"
out=$(notify 0)
check "sent through SwiftBar when it runs our plugin" contains "$out" "swiftbar://notify?plugin=system-monitor"
check "click opens the report" contains "$out" "&bash=/usr/bin/open&param1=$(printf '%s' "$HOME/report.log" | od -An -v -tx1 | tr -d ' \n' | sed 's/../%&/g')&terminal=false"
check "text is percent-encoded (no raw & or spaces)" bash -c '! printf "%s" "$1" | grep -q "1.5 GB\|& more"' _ "$out"
check "osascript is not used then" bash -c '! printf "%s" "$1" | grep -q "display notification"' _ "$out"
out=$(notify 1)
check "falls back to osascript without SwiftBar" contains "$out" "display notification"
check "no SwiftBar URL in the fallback" bash -c '! printf "%s" "$1" | grep -q "swiftbar://"' _ "$out"
rm -f "$STUBS/pgrep"
stub osascript 'exit 0'

# --- docker: --volumes only where the API makes it safe ----------------------
section "docker: named volumes are protected on old API"
docker_stub() {  # docker_stub "<client api> <server api>"
    cat > "$STUBS/docker" <<EOF
#!/bin/bash
case "\$1" in
    info) exit 0 ;;
    version) echo "$1" ;;
    system) case "\$2" in df) echo "0B" ;; prune) echo "prune \$*" >> "\$HOME/docker.log" ;; esac ;;
    builder) echo "builder \$*" >> "\$HOME/docker.log" ;;
esac
exit 0
EOF
    chmod +x "$STUBS/docker"
}
printf 'CLEAN_DOCKER=true\nCLEAN_PACKAGE_MANAGERS=false\nCLEAN_APP_CACHES=false\nCLEAN_BROWSER_CACHES=false\nCLEAN_SYSTEM_CACHES=false\nCLEAN_TRASH=false\nCLEAN_TEMP_FILES=false\n' \
    > "$HOME/.config/fuck-cleanmymac/cleaner.conf"
for case_ in "1.41 1.41:no" "1.44 1.44:yes" "1.44 1.41:no" "1.41 1.44:no"; do
    api_spec="${case_%:*}"; want="${case_##*:}"
    docker_stub "$api_spec"
    : > "$HOME/docker.log"
    bash "$CLEANER" --no-notify > /dev/null 2>&1
    if [ "$want" = yes ]; then
        check "api $api_spec: --volumes passed" bash -c 'grep -q -- "--volumes" "$HOME/docker.log"'
    else
        check "api $api_spec: --volumes omitted" bash -c '! grep -q -- "--volumes" "$HOME/docker.log"'
    fi
    check "api $api_spec: prune still runs" bash -c 'grep -q prune "$HOME/docker.log"'
done
rm -f "$STUBS/docker"

# ---------------------------------------------------------------------------
section "update: failed checks are never 'up to date'"
stub brew 'case "$1" in update) exit 0;; outdated) echo "Error: simulated failure" >&2; exit 2;; *) exit 0;; esac'
stub mas 'exit 0'
stub softwareupdate 'echo "No new software available." >&2; exit 0'
stub npm 'case "$1" in prefix) echo "$HOME/npm";; outdated) exit 0;; esac'
mkdir -p "$HOME/npm/lib/node_modules"
out=$(UPDATE_NPM_BINS="$STUBS/npm" bash "$INSTALL_DIR/update.sh" 2>&1; echo "rc=$?")
log=$(cat "$HOME/.scripts/logs/update.log")
check "brew failure reported" contains "$log" "Could not check Homebrew (exit code 2)"
check "brew failure reason logged" contains "$log" "simulated failure"
check "no false 'Homebrew up to date'" bash -c '! printf "%s" "$1" | grep -q "All Homebrew packages are up to date"' _ "$log"
check "summary lists failed source" contains "$log" "Could not check: Homebrew"
check "non-zero exit on failed check" contains "$out" "rc=1"
check "working sources still checked" contains "$log" "macOS is up to date"

stub brew 'case "$1" in outdated) exit 0;; *) exit 0;; esac'
stub softwareupdate 'echo "Cannot connect to the server" >&2; exit 1'
stub npm 'case "$1" in prefix) echo "$HOME/npm";; outdated) echo "npm ERR! network" >&2; exit 1;; esac'
: > "$HOME/.scripts/logs/update.log"
UPDATE_NPM_BINS="$STUBS/npm" bash "$INSTALL_DIR/update.sh" > /dev/null 2>&1
log=$(cat "$HOME/.scripts/logs/update.log")
check "npm network error is a failed check" contains "$log" "Could not check npm"
check "softwareupdate error is a failed check" contains "$log" "Could not check macOS updates"
check "brew success still reported" contains "$log" "All Homebrew packages are up to date"

stub npm 'case "$1" in prefix) echo "$HOME/npm";; outdated) echo "$HOME/npm/lib/node_modules/@s/p:@s/p@2.0.0:@s/p@1.0.0:@s/p@2.0.0:global"; exit 1;; update) exit 0;; esac'
: > "$HOME/.scripts/logs/update.log"
UPDATE_NPM_BINS="$STUBS/npm" bash "$INSTALL_DIR/update.sh" > /dev/null 2>&1
log=$(cat "$HOME/.scripts/logs/update.log")
check "npm exit 1 with results is a successful check" contains "$log" "@s/p: 1.0.0 → 2.0.0"

# ---------------------------------------------------------------------------
section "health summary"
out=$(bash "$INSTALL_DIR/health.sh" > /dev/null 2>&1; grep '^Summary:' "$HOME/.scripts/logs/health.log" | tail -1)
check "summary line present" contains "$out" "Summary: SSD wear:"
check "no duplicated values (e.g. 7%7)" bash -c '! printf "%s" "$1" | grep -qE "[0-9]%[0-9]|N/A[0-9]"' _ "$out"

# ---------------------------------------------------------------------------
section "keyboard lock: unlock is confirmed, single daemon"
KL="$INSTALL_DIR/swiftbar/keyboard-lock.py"
FAKE="$SANDBOX/keyboard-lock-fake.py"
cat > "$FAKE" <<'EOF'
import fcntl, os, signal, sys, time, pathlib
d = pathlib.Path.home() / ".config/fuck-cleanmymac"; d.mkdir(parents=True, exist_ok=True)
fd = os.open(d / "keyboard-lock.lock", os.O_CREAT | os.O_RDWR, 0o600); fcntl.flock(fd, fcntl.LOCK_EX)
if sys.argv[1] == "stubborn": signal.signal(signal.SIGTERM, signal.SIG_IGN)
if sys.argv[1] != "orphan": (d / "keyboard-lock.pid").write_text(f"{os.getpid()} 0")
print("ready", flush=True); time.sleep(30)
EOF
for mode in polite stubborn; do
    python3 "$FAKE" "$mode" > /dev/null & sleep 0.5
    check "$mode: second daemon refused" bash -c '[ "$(python3 "$1" _daemon 60)" = error:already-locked ]' _ "$KL"
    python3 "$KL" unlock > /dev/null 2>&1
    check "$mode: unlock stops the daemon" test "$(python3 "$KL" status)" = unlocked
done
python3 "$FAKE" orphan > /dev/null & ORPHAN=$!; sleep 0.5
python3 -c 'import time; time.sleep(30)' keyboard-lock-decoy & DECOY=$!; sleep 0.2
echo "$DECOY 0" > "$HOME/.config/fuck-cleanmymac/keyboard-lock.pid"
python3 "$KL" unlock > /dev/null 2>&1
check "unlock fails while the lock is still held" test $? -ne 0
check "PID file kept after a failed unlock" test -f "$HOME/.config/fuck-cleanmymac/keyboard-lock.pid"
kill "$ORPHAN" "$DECOY" 2>/dev/null

# ---------------------------------------------------------------------------
section "doctor"
rm -f "$PLAN" "$HOME"/.scripts/logs/cleaner_*.log   # leftovers of the tampering tests above
out=$(SWIFTBAR_PLUGIN_DIR="$PLUGINS" bash "$INSTALL_DIR/doctor.sh" 2>&1); rc=$?
check "doctor passes on a fresh install" test "$rc" -eq 0
[[ "$rc" -eq 0 ]] || bad "doctor output" "$(printf '%s' "$out" | grep -E '❌' )"
check "doctor reports the schedule section" contains "$out" "⏰ Schedule"
echo "CLEAN_TRASHH=false" >> "$HOME/.config/fuck-cleanmymac/cleaner.conf"
echo "CLEAN_DOCKER=maybe" >> "$HOME/.config/fuck-cleanmymac/cleaner.conf"
mv "$HOME/.scripts/update.sh" "$SANDBOX/update.sh.moved"
ln -s "$SANDBOX/missing/update.sh" "$HOME/.scripts/update.sh"
printf '0 9 * * 1 %s/.scripts/nope/cleaner.sh\n' "$HOME" > "$HOME/crontab"
out=$(SWIFTBAR_PLUGIN_DIR="$PLUGINS" bash "$INSTALL_DIR/doctor.sh" 2>&1); rc=$?
check "doctor fails on problems" test "$rc" -ne 0
check "doctor flags a config typo" contains "$out" "Unknown setting 'CLEAN_TRASHH'"
check "doctor flags an invalid value" contains "$out" "CLEAN_DOCKER='maybe' must be true or false"
check "doctor flags a broken link" contains "$out" "update.sh is a broken link"
check "doctor flags a cron job with a missing script" contains "$out" "which does not exist"
rm "$HOME/.scripts/update.sh"; mv "$SANDBOX/update.sh.moved" "$HOME/.scripts/update.sh"
sed -i '' '/CLEAN_TRASHH\|CLEAN_DOCKER=maybe/d' "$HOME/.config/fuck-cleanmymac/cleaner.conf"

# ---------------------------------------------------------------------------
section "uninstall"
echo "keep" > "$HOME/.scripts/mine.sh"
printf '0 9 * * 1 %s/.scripts/cleaner.sh\n5 5 * * * /usr/bin/true\n0 3 * * * ~/.scripts/health.sh\n1 1 * * * $HOME/.scripts/update.sh\n' "$HOME" > "$HOME/crontab"
mkdir -p "$HOME/.scripts/logs"; echo mine > "$HOME/.scripts/logs/my-own.log"
out=$(SWIFTBAR_PLUGIN_DIR="$PLUGINS" bash "$INSTALL_DIR/scripts/install.sh" --uninstall < /dev/null 2>&1)
check "our symlinks removed" test ! -e "$HOME/.scripts/cleaner.sh" -a ! -e "$HOME/.scripts/doctor.sh"
check "unrelated files kept" test -f "$HOME/.scripts/mine.sh"
check "our cron job removed, others kept" bash -c '! grep -q cleaner.sh "$HOME/crontab" && grep -q /usr/bin/true "$HOME/crontab"'
check "cron lines written with ~ or \$HOME are removed too" bash -c '! grep -q "health.sh\|update.sh" "$HOME/crontab"'
check "PATH line removed from .zshrc" bash -c '! grep -q "fuck-cleanmymac\|\.scripts" "$HOME/.zshrc"'
check "plugin symlink removed" test ! -e "$PLUGINS/system-monitor.5s.py"
check "other plugins untouched" test -f "$PLUGINS/other.1m.sh"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
