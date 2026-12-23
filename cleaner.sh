#!/bin/bash
set -uo pipefail

# Resolve symlinks so SCRIPT_DIR points at the real script location
_src="${BASH_SOURCE[0]}"
while [ -L "$_src" ]; do
    _dir="$(cd -P "$(dirname "$_src")" && pwd)"
    _src="$(readlink "$_src")"
    [[ $_src != /* ]] && _src="$_dir/$_src"
done
SCRIPT_DIR="$(cd -P "$(dirname "$_src")" && pwd)"
unset _src _dir

# shellcheck source=./lib.sh
source "$SCRIPT_DIR/lib.sh"
fc_setup_path

# Tool output is parsed (brew's "free approximately X", docker sizes) and numbers are
# formatted, so ask the tools for English output and a "." decimal separator.
export LC_ALL=C

# How it works
#   1. collect: every cleanup target is turned into plan entries
#        T  a folder whose direct children are removed (+ one I line per child with its mtime)
#        C  a whitelisted cleanup command (npm cache, brew cleanup, ...)
#   2. report (--scan / --plan) and/or apply (default run / --apply)
#   Applying re-validates every folder and removes only children that still exist
#   with the mtime recorded in the plan; anything changed since is kept.

# ============================================================================
# CONFIGURATION
# ============================================================================

VERBOSE_MODE=false
SHOW_NOTIFICATION=true
LOG_DIR="$HOME/.scripts/logs"
LOG_RETENTION_DAYS=90
VALIDATE_PATHS=true
TEMP_FILE_AGE_DAYS=2

# A folder whose contents were written this recently is never deleted: a process that is still
# writing (a build in /tmp, an editor cache) does not change the folder's own mtime, so the
# plan's mtime check cannot see it. 0 disables the check.
RECENT_WRITE_GUARD_MIN=15

# Never planned or deleted: exact paths, folders (their contents too) or globs. ~ is expanded.
# Our own state folders are always protected.
EXCLUDE_PATHS=()

# Size estimates that need an expensive tool call (brew cleanup -n, docker system df,
# node/python cache-dir lookups) are cached for this many seconds. 0 disables the cache.
ESTIMATE_CACHE_TTL=900

CLEAN_SYSTEM_CACHES=true
CLEAN_APP_CACHES=true
CLEAN_PACKAGE_MANAGERS=true
CLEAN_PROJECT_ARTIFACTS=true
CLEAN_BROWSER_CACHES=true
CLEAN_TRASH=true
CLEAN_TEMP_FILES=true
CLEAN_DOCKER=true

# Build output inside your git projects. A folder is planned only when git ignores it, no
# tracked file lives in it and nothing in it was written for PROJECT_ARTIFACT_AGE_DAYS
# (0 = any age; the RECENT_WRITE_GUARD_MIN check still applies).
# PROJECT_DIRS: where to look for projects; empty = the usual places that exist.
PROJECT_DIRS=()
PROJECT_DIRS_DEFAULT=("$HOME/Desktop" "$HOME/Projects" "$HOME/projects" "$HOME/Developer" "$HOME/dev"
    "$HOME/code" "$HOME/src" "$HOME/work" "$HOME/Sites" "$HOME/Documents/GitHub")
PROJECT_ARTIFACT_NAMES=(.next .nuxt .turbo .svelte-kit .parcel-cache .angular dist coverage
    storybook-static __pycache__ .pytest_cache .mypy_cache .ruff_cache)
PROJECT_ARTIFACT_AGE_DAYS=7
PROJECT_SCAN_DEPTH=6

MODE=run            # run | scan | plan | apply
PLAN_ARG=""
DEFAULT_PLAN_FILE="$FC_STATE_DIR/cleanup-plan.tsv"
PLAN_HEADER="# fuck-cleanmymac cleanup plan v1"
PLAN_MAX_AGE_HOURS=24

CONFIG_SOURCE=""
CLI_VERBOSE=""
CLI_NOTIFY=""

CLEANED_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

CAT_DOCKER="🐳 Docker"
CAT_DEV="📦 Developer caches"
CAT_PROJECTS="🏗  Projects"
CAT_APPS="🖥  Applications"
CAT_BROWSERS="🌐 Browsers"
CAT_SYSTEM="🗑  System"

load_config() {
    local config_file
    for config_file in \
        "$HOME/.config/fuck-cleanmymac/cleaner.conf" \
        "$HOME/.scripts/cleaner.conf" \
        "$SCRIPT_DIR/cleaner.conf"
    do
        if [ -f "$config_file" ]; then
            # shellcheck source=/dev/null
            source "$config_file"
            CONFIG_SOURCE="$config_file"
            return 0
        fi
    done
    return 0
}

# ============================================================================
# COMMAND-LINE ARGUMENTS
# ============================================================================

parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --scan|--dry-run|-n)
                MODE=scan
                ;;
            --plan|--apply)
                MODE="${1#--}"
                if [[ $# -gt 1 && "$2" != -* ]]; then
                    PLAN_ARG="$2"
                    shift
                fi
                ;;
            --verbose|-v)
                CLI_VERBOSE=true
                ;;
            --no-notify)
                CLI_NOTIFY=false
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                echo "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
        shift
    done
}

show_help() {
    cat << EOF
Usage: cleaner.sh [MODE] [OPTIONS]

Modes:
  (none)             Clean now
  -n, --scan         Show what would be cleaned: sizes, paths, reasons and skips.
                     Deletes nothing. (--dry-run is an alias)
      --plan [FILE]  Scan and save a cleanup plan (default: $DEFAULT_PLAN_FILE)
      --apply [FILE] Execute a saved plan. Paths are re-validated; files changed
                     after the plan was made are kept.

Options:
  -v, --verbose      More detail (every folder, skipped targets)
      --no-notify    Disable notifications
  -h, --help         Show this help message

Config: ~/.config/fuck-cleanmymac/cleaner.conf

Examples:
  cleaner.sh --scan
  cleaner.sh --plan && open -t "$DEFAULT_PLAN_FILE" && cleaner.sh --apply
EOF
}

# ============================================================================
# LOGGING
# ============================================================================

START_DATE=$(date "+%Y-%m-%d %H:%M:%S")
START_SEC=$(date +%s)
LOG_SEP="=================================================================================="
LOG_FILE=""

init_logging() {
    # Scans and plans get their own prefix so they never show up as the "last cleanup".
    local prefix="cleaner"
    case "$MODE" in
        scan|plan) prefix="cleaner-dryrun" ;;
    esac
    LOG_FILE=$(fc_prepare_log_file "$LOG_DIR" "$prefix")
}

log() {
    fc_log "$LOG_FILE" "$1"
}

log_ok() {
    CLEANED_COUNT=$((CLEANED_COUNT + 1))
    log "✅ $1"
}

log_warn() {
    WARN_COUNT=$((WARN_COUNT + 1))
    log "⚠️  $1"
}

log_fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    log "❌ $1"
}

debug_log() {
    if [ "$VERBOSE_MODE" = true ]; then
        log "🔍 $1"
    fi
}

# ============================================================================
# FORMATTING
# ============================================================================

fmt_kb() {
    awk -v k="${1:-0}" 'BEGIN {
        if (k >= 1048576) printf "%.1f GB", k / 1048576
        else if (k >= 1024) printf "%.0f MB", k / 1024
        else printf "%d KB", k
    }'
}

# "1.23GB", "345.6 MB", "12kB", "0B" (docker / brew output) → KB
human_to_kb() {
    awk '{
        s = $0; gsub(/[[:space:]]/, "", s)
        if (!match(s, /^[0-9.]+/)) next
        n = substr(s, 1, RLENGTH); u = toupper(substr(s, RLENGTH + 1, 2))
        m = 1 / 1024
        if (u ~ /^K/) m = 1; else if (u ~ /^M/) m = 1024
        else if (u ~ /^G/) m = 1048576; else if (u ~ /^T/) m = 1073741824
        total += n * m
    } END { printf "%d", total }'
}

# $HOME with symlinks resolved (e.g. /var → /private/var); plans store resolved paths.
HOME_REAL=$(cd "$HOME" 2>/dev/null && pwd -P || printf '%s' "$HOME")

tilde() {
    local path="${1/#$HOME_REAL/~}"
    printf '%s' "${path/#$HOME/~}"
}

plural() {
    if [ "$1" -eq 1 ]; then
        printf '%s %s' "$1" "$2"
    else
        printf '%s %ss' "$1" "$2"
    fi
}

du_kb() {
    if [ -e "$1" ]; then
        du -sk "$1" 2>/dev/null | awk '{s += $1} END {printf "%d", s}'
    else
        printf '0'
    fi
}

# Total size of a (non-empty) NUL-separated path list. du runs in parallel: a cache folder
# with thousands of children (Telegram media, node_modules) is otherwise measured serially.
du_total_kb() {
    local jobs
    jobs=$(sysctl -n hw.ncpu 2>/dev/null)
    [[ "$jobs" =~ ^[0-9]+$ ]] || jobs=2
    [ "$jobs" -gt 8 ] && jobs=8
    xargs -0 -n 32 -P "$jobs" du -sk 2>/dev/null | awk '{s += $1} END {printf "%d", s + 0}'
}

# ============================================================================
# PATH VALIDATION
# ============================================================================

expand_path() {
    local raw="$1"
    local expanded="${raw/#\~/$HOME}"
    expanded="${expanded//\$HOME/$HOME}"
    expanded="${expanded//\$\{HOME\}/$HOME}"
    printf '%s' "$expanded"
}

is_temp_path() {
    case "$1" in
        "/tmp"|"/tmp/"*|"/var/tmp"|"/var/tmp/"*|"/private/tmp"|"/private/tmp/"*|"/private/var/tmp"|"/private/var/tmp/"*)
            return 0
            ;;
    esac
    return 1
}

# Resolve symlinks and ".." even for paths that no longer exist, so "/tmp/../etc" can
# never be mistaken for a path inside a safe root.
normalize_path() {
    local path="$1" base parent
    [ -n "$path" ] || return 1
    base=$(basename "$path")
    case "$base" in
        ""|.|..) return 1 ;;
    esac

    if [ -e "$path" ] && fc_has_cmd realpath; then
        realpath "$path" 2>/dev/null && return 0
        return 1
    fi

    parent=$(dirname "$path")
    if [ -e "$parent" ] && fc_has_cmd realpath; then
        parent=$(realpath "$parent" 2>/dev/null) || return 1
    else
        # Parent is gone too: fall back to a lexical resolution.
        parent=$(cd -P "$parent" 2>/dev/null && pwd -P) || parent=$(dirname "$path")
    fi
    [ -n "$parent" ] || return 1

    if [ "$parent" = "/" ]; then
        printf '/%s' "$base"
    else
        printf '%s/%s' "${parent%/}" "$base"
    fi
}

# Allow removals only strictly inside the user home or the temp directories.
validate_path() {
    local raw="$1"
    [ -z "$raw" ] && return 1

    local expanded
    expanded=$(expand_path "$raw")
    expanded=$(normalize_path "$expanded") || {
        debug_log "Path rejected (cannot be resolved): $raw"
        return 1
    }
    expanded="${expanded%/}"

    if is_temp_path "$expanded"; then
        return 0
    fi

    # A degenerate HOME ("/" or a top-level folder) would make everything "inside home".
    local home
    for home in "$HOME_REAL" "$HOME"; do
        home="${home%/}"
        case "$home" in
            ""|/*/*) ;;
            *) debug_log "Refusing to clean: HOME ($home) is not a normal user folder"; return 1 ;;
        esac
        [ -n "$home" ] || continue
        case "$expanded" in
            "$home"|"$home/Library"|"$home/Library/Application Support"|"$home/Documents"|"$home/Desktop")
                debug_log "Path rejected (too broad): $expanded"
                return 1
                ;;
            "$home/"*)
                return 0
                ;;
        esac
    done

    debug_log "Path rejected (not inside HOME or temp folders): $expanded"
    return 1
}

# Protected paths: the user's EXCLUDE_PATHS plus our own state folders.
EXCLUDE_RESOLVED=()

# Resolve the HOME prefix and symlinks of an exclusion pattern (globs are kept as written).
normalize_pattern() {
    local pattern="$1"
    case "$pattern" in
        *[*?[]*)
            case "$pattern" in
                "$HOME"/*) printf '%s/%s' "$HOME_REAL" "${pattern#"$HOME"/}" ;;
                *) printf '%s' "$pattern" ;;
            esac
            ;;
        *)
            normalize_path "$pattern" 2>/dev/null || printf '%s' "$pattern"
            ;;
    esac
}

build_excludes() {
    EXCLUDE_RESOLVED=("$(normalize_pattern "$FC_STATE_DIR")" "$(normalize_pattern "$HOME/.config/fuck-cleanmymac")")
    if [ "${#EXCLUDE_PATHS[@]}" -gt 0 ]; then
        local pattern
        for pattern in "${EXCLUDE_PATHS[@]}"; do
            [ -n "$pattern" ] || continue
            EXCLUDE_RESOLVED+=("$(normalize_pattern "$(expand_path "$pattern")")")
        done
    fi
    return 0
}

# Exact path, anything below it, or a glob.
is_excluded_path() {
    local path="$1" pattern
    if [ "${#EXCLUDE_RESOLVED[@]}" -gt 0 ]; then
        for pattern in "${EXCLUDE_RESOLVED[@]}"; do
            # shellcheck disable=SC2254  # the pattern is a glob on purpose
            case "$path" in
                $pattern|$pattern/*) return 0 ;;
            esac
        done
    fi
    return 1
}

# stdin/stdout filter over "mtime<TAB>path" lines.
filter_excluded() {
    local mtime path
    while IFS=$'\t' read -r mtime path; do
        [ -n "$path" ] || continue
        is_excluded_path "$path" && continue
        printf '%s\t%s\n' "$mtime" "$path"
    done
}

# ============================================================================
# COLLECTOR — builds the plan, optionally with size estimates
# ============================================================================

PLAN_FILE=""
TARGET_SEQ=0
ITEM_TOTAL=0
COLLECT_SIZES=false
TOTAL_KB=0
LAST_COUNT=0
SKIPS=""

add_skip() {
    SKIPS="${SKIPS}   • $1"$'\n'
}

# --- report aggregation: consecutive targets with the same label form one line ---
R_CAT=""
R_CAT_KB=0
R_CAT_BUF=""
R_LABEL=""
R_KB=0
R_ITEMS=0
R_FOLDERS=0
R_PATHS=""
R_REASON=""
R_NOTE=""
R_EXCLUDED=false
R_WHERE=""

report_flush_label() {
    [ -z "$R_LABEL" ] && return 0
    local size where line
    size=$(fmt_kb "$R_KB")
    [ "$R_KB" = "-1" ] && size="size unknown"
    [ -n "$R_NOTE" ] && size="$size $R_NOTE"

    if [ "$R_FOLDERS" -gt 1 ]; then
        where="$(plural "$R_FOLDERS" folder), $(plural "$R_ITEMS" item)"
    elif [ -n "$R_PATHS" ]; then
        where=$(tilde "$(printf '%s' "$R_PATHS" | head -1)")
        [ "$R_ITEMS" -gt 0 ] && where="$where ($(plural "$R_ITEMS" item))"
    else
        where="$R_WHERE"
    fi

    line=$(printf '   • %-38s %s' "$R_LABEL" "$size")
    R_CAT_BUF="${R_CAT_BUF}${line}"$'\n'"      ${where} — ${R_REASON}"$'\n'
    if [ "$R_FOLDERS" -gt 1 ]; then
        local shown=3
        [ "$VERBOSE_MODE" = true ] && shown=1000
        while IFS= read -r line; do
            [ -n "$line" ] && R_CAT_BUF="${R_CAT_BUF}        $(tilde "$line")"$'\n'
        done <<< "$(printf '%s' "$R_PATHS" | head -"$shown")"
        [ "$R_FOLDERS" -gt "$shown" ] && R_CAT_BUF="${R_CAT_BUF}        … and $((R_FOLDERS - shown)) more (--verbose lists all)"$'\n'
    fi

    if [ "$R_EXCLUDED" = false ] && [ "$R_KB" -gt 0 ]; then
        R_CAT_KB=$((R_CAT_KB + R_KB))
    fi
    R_LABEL=""
}

report_flush_category() {
    report_flush_label
    if [ -n "$R_CAT" ] && [ -n "$R_CAT_BUF" ]; then
        log ""
        log "$R_CAT — $(fmt_kb "$R_CAT_KB")"
        log "${R_CAT_BUF%$'\n'}"
        TOTAL_KB=$((TOTAL_KB + R_CAT_KB))
    fi
    R_CAT=""
    R_CAT_KB=0
    R_CAT_BUF=""
}

# report_add <category> <label> <kb|-1> <items> <path> <reason> [note] [excluded_from_total] [where]
report_add() {
    [ "$COLLECT_SIZES" = true ] || return 0
    local category="$1" label="$2" kb="$3" items="$4" path="$5" reason="$6"
    local note="${7:-}" excluded="${8:-false}" where="${9:-}"

    [ "$category" != "$R_CAT" ] && { report_flush_category; R_CAT="$category"; }
    if [ "$label" != "$R_LABEL" ]; then
        report_flush_label
        R_LABEL="$label"; R_KB=0; R_ITEMS=0; R_FOLDERS=0; R_PATHS=""
        R_REASON="$reason"; R_NOTE="$note"; R_EXCLUDED="$excluded"; R_WHERE="$where"
    fi
    if [ "$kb" = "-1" ]; then
        R_KB=-1
    elif [ "$R_KB" != "-1" ]; then
        R_KB=$((R_KB + kb))
    fi
    R_ITEMS=$((R_ITEMS + items))
    if [ -n "$path" ]; then
        R_FOLDERS=$((R_FOLDERS + 1))
        R_PATHS="${R_PATHS}${path}"$'\n'
    fi
}

# add_dir_target <category> <label> <dir> <reason> [find predicates...]
# Plans removal of the direct children of <dir> (optionally narrowed by find predicates).
add_dir_target() {
    local category="$1" label="$2" dir="$3" reason="$4"
    shift 4
    local expanded real listing count size_kb=0
    LAST_COUNT=0
    expanded=$(expand_path "$dir")

    [ -e "$expanded" ] || { debug_log "$label: not present ($(tilde "$expanded"))"; return 0; }
    if [ "$VALIDATE_PATHS" = true ] && ! validate_path "$expanded"; then
        add_skip "$label: unsafe path refused ($expanded)"
        return 0
    fi
    if [ -L "$expanded" ] || [ ! -d "$expanded" ]; then
        add_skip "$label: $(tilde "$expanded") is not a regular folder"
        return 0
    fi
    real=$(normalize_path "$expanded" 2>/dev/null || printf '%s' "$expanded")
    if is_excluded_path "$real"; then
        debug_log "$label: $(tilde "$real") is excluded"
        return 0
    fi

    # "mtime<TAB>path" per direct child; names with newlines are dropped (never deleted).
    listing=$(find "$real" -mindepth 1 -maxdepth 1 "$@" -exec stat -f '%m%t%N' {} + 2>/dev/null \
        | awk -F'\t' -v d="$real/" 'NF == 2 && index($2, d) == 1 && substr($2, length(d) + 1) !~ /\//')
    listing=$(printf '%s\n' "$listing" | filter_excluded)
    if [ -z "$listing" ]; then
        debug_log "$label: nothing to clean in $(tilde "$real")"
        return 0
    fi
    count=$(printf '%s\n' "$listing" | wc -l)
    count=${count// /}
    LAST_COUNT=$count

    if [ "$COLLECT_SIZES" = true ]; then
        size_kb=$(printf '%s\n' "$listing" | cut -f2- | tr '\n' '\0' | du_total_kb)
    fi

    TARGET_SEQ=$((TARGET_SEQ + 1))
    ITEM_TOTAL=$((ITEM_TOTAL + count))
    printf 'T\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$TARGET_SEQ" "$category" "$label" "$real" "$size_kb" "$count" "$reason" >> "$PLAN_FILE"
    printf '%s\n' "$listing" | awk -v id="$TARGET_SEQ" '{print "I\t" id "\t" $0}' >> "$PLAN_FILE"

    report_add "$category" "$label" "$size_kb" "$count" "$real" "$reason"
}

# --- whitelisted cleanup commands (plans store only these ids) ---

cmd_available() {
    case "$1" in
        docker_prune) fc_has_cmd docker ;;
        npm_cache) fc_has_cmd npm ;;
        yarn_cache) fc_has_cmd yarn ;;
        pnpm_prune) fc_has_cmd pnpm ;;
        bun_cache) fc_has_cmd bun ;;
        brew_cleanup) fc_has_cmd brew ;;
        pip_cache) fc_has_cmd pip3 ;;
        uv_prune) fc_has_cmd uv ;;
        # xcrun ships with the Command Line Tools, but simctl only comes with Xcode.
        simctl_unavailable) fc_has_cmd xcrun && fc_run_timeout 10 xcrun --find simctl >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

docker_has_safe_volumes() {
    # `--volumes` only prunes anonymous volumes since API 1.42 (Docker 23). The API version in
    # effect is min(client, server), so both sides have to be new enough.
    local versions client server
    versions=$(docker version --format '{{.Client.APIVersion}} {{.Server.APIVersion}}' 2>/dev/null) || return 1
    client="${versions%% *}"
    server="${versions##* }"
    api_minor_at_least "$client" 42 && api_minor_at_least "$server" 42
}

# api_minor_at_least <1.NN[.x]> <NN>
api_minor_at_least() {
    local ver="$1" minor
    case "$ver" in
        1.*) minor="${ver#1.}"; minor="${minor%%.*}" ;;
        *) return 1 ;;
    esac
    [[ "$minor" =~ ^[0-9]+$ ]] && [ "$minor" -ge "${2:-0}" ]
}

# True when anything that pnpm installs into still links into <store>/links.
pnpm_links_in_use() {
    local store="$1" marker entry target hit roots=()
    # Links can be relative, so match the tail of the store path instead of its absolute form.
    marker="$(basename "$(dirname "$store")")/$(basename "$store")/links/"
    for entry in "$store"/projects/*; do
        [ -L "$entry" ] || continue
        target=$(cd -P "$entry" 2>/dev/null && pwd -P) || continue
        roots+=("$target")
    done
    for entry in "$HOME/Library/pnpm/global" "$HOME/.local/share/pnpm/global" \
        "$HOME/Library/Caches/pnpm" "$HOME/.cache/pnpm"; do
        [ -d "$entry" ] && roots+=("$entry")
    done
    [ "${#roots[@]}" -gt 0 ] || return 1
    hit=$(find "${roots[@]}" -name .git -prune -o -type l -exec stat -f '%Y' {} + 2>/dev/null \
        | grep -m1 -F -- "$marker")
    [ -n "$hit" ]
}

# pnpm before 12.25 never empties the global virtual store (<store>/links) once the last
# project stops using it: prune prints "No registered project uses the global virtual store"
# and removes nothing, while the folder keeps gigabytes. Remove it here, but only when pnpm
# said so itself and no project, global install or dlx cache links into it.
# A line starting with "NOTE: " is shown next to the target in the report.
pnpm_sweep_orphan_links() {
    case "$1" in
        *"No registered project uses the global virtual store"*) ;;
        *) return 0 ;;
    esac
    local store links real kb
    store=$(fc_run_timeout 15 pnpm store path 2>/dev/null | grep . | tail -1)
    [ -n "$store" ] || return 0
    links="$store/links"
    [ -d "$links" ] && [ ! -L "$links" ] || return 0
    [ -n "$(find "$links" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ] || return 0
    if [ "$VALIDATE_PATHS" = true ] && ! validate_path "$links"; then
        return 0
    fi
    real=$(normalize_path "$links" 2>/dev/null || printf '%s' "$links")
    is_excluded_path "$real" && return 0
    if pnpm_links_in_use "$store"; then
        echo "NOTE: global virtual store is still linked from a project — kept"
        return 0
    fi
    # This runs in the command's subshell: a reference file created here is ours to remove.
    local own_ref=false hot=""
    [ -z "$HOT_REF" ] && own_ref=true
    if hot_reference_ready; then
        hot=$(find "$real" -newer "$HOT_REF" -print -quit 2>/dev/null)
        [ "$own_ref" = true ] && rm -f "$HOT_REF"
    fi
    if [ -n "$hot" ]; then
        echo "NOTE: global virtual store was written in the last $RECENT_WRITE_GUARD_MIN min — kept"
        return 0
    fi
    kb=$(du_kb "$real")
    find "$real" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null
    echo "NOTE: removed the unused global virtual store, $(fmt_kb "$kb")"
    return 0
}

cmd_text() {
    case "$1" in
        docker_prune)
            if docker_has_safe_volumes; then
                echo "docker system prune -af --volumes; docker builder prune -af"
            else
                echo "docker system prune -af; docker builder prune -af"
            fi
            ;;
        npm_cache) echo "npm cache clean --force" ;;
        yarn_cache) echo "yarn cache clean" ;;
        pnpm_prune) echo "pnpm store prune (+ the global virtual store when no project uses it)" ;;
        bun_cache) echo "bun pm cache rm" ;;
        brew_cleanup) echo "brew cleanup -s --prune=all" ;;
        pip_cache) echo "pip3 cache purge" ;;
        uv_prune) echo "uv cache prune" ;;
        simctl_unavailable) echo "xcrun simctl delete unavailable" ;;
    esac
}

run_cmd_id() {
    case "$1" in
        docker_prune)
            # Named volumes are kept: Docker >= 23 --volumes prunes anonymous volumes only.
            # On older versions (< 23), omit --volumes to prevent deleting named data volumes.
            local vol_flag=""
            if docker_has_safe_volumes; then
                vol_flag="--volumes"
            fi
            docker system prune -af $vol_flag && docker builder prune -af ;;
        npm_cache) npm cache clean --force ;;
        yarn_cache) yarn cache clean ;;
        pnpm_prune)
            local pnpm_out pnpm_rc
            pnpm_out=$(pnpm store prune 2>&1)
            pnpm_rc=$?
            printf '%s\n' "$pnpm_out"
            [ "$pnpm_rc" -eq 0 ] || return "$pnpm_rc"
            pnpm_sweep_orphan_links "$pnpm_out"
            ;;
        bun_cache) bun pm cache rm ;;
        brew_cleanup) brew cleanup -s --prune=all ;;
        pip_cache)
            # pip exits 1 with "ERROR: No matching packages" when the cache is already empty.
            local pip_out pip_rc
            pip_out=$(pip3 cache purge 2>&1)
            pip_rc=$?
            if [ "$pip_rc" -ne 0 ]; then
                printf '%s\n' "$pip_out" | grep -qi "No matching packages" || {
                    printf '%s\n' "$pip_out"
                    return "$pip_rc"
                }
            fi
            ;;
        uv_prune) uv cache prune ;;
        simctl_unavailable) fc_run_timeout 60 xcrun simctl delete unavailable ;;
        *) return 99 ;;
    esac
}

# Sets EST_KB (-1 = unknown), EST_DIR (cache folder, for overlap detection), EST_NOTE.
#
# Slow lookups are not paid one after another: start_estimates() launches them in the
# background before the collection walk and estimate_cmd() only collects the result.
EST_TMP=""
EST_PIDS=""
PREWARMED=""

est_cache_file() {
    printf '%s/estimate-%s' "$FC_STATE_DIR" "$1"
}

# est_cache_get <id> <ttl> → EST_VAL on a hit
est_cache_get() {
    local file age
    [ "${2:-0}" -gt 0 ] 2>/dev/null || return 1
    file=$(est_cache_file "$1")
    [ -s "$file" ] || return 1
    age=$(( $(date +%s) - $(stat -f %m "$file" 2>/dev/null || echo 0) ))
    [ "$age" -lt "$2" ] || return 1
    EST_VAL=$(cat "$file")
    return 0
}

est_cache_put() {
    [ "${ESTIMATE_CACHE_TTL:-0}" -gt 0 ] 2>/dev/null || return 0
    mkdir -p "$FC_STATE_DIR" 2>/dev/null || return 0
    printf '%s' "$1" > "$(est_cache_file "$2")" 2>/dev/null || true
    return 0
}

# prewarm <id> <timeout-seconds> <command...>
prewarm() {
    local id="$1" secs="$2"
    shift 2
    [ -n "$EST_TMP" ] || return 0
    ( fc_run_timeout "$secs" "$@" > "$EST_TMP/$id" 2>/dev/null ) &
    EST_PIDS="${EST_PIDS}${id}:$! "
    return 0
}

# Wait (once) for a prewarmed command and put its output in PREWARMED.
prewarm_output() {
    local id="$1" entry pid
    PREWARMED=""
    [ -n "$EST_TMP" ] && [ -f "$EST_TMP/$id" ] || return 1
    for entry in $EST_PIDS; do
        [ "${entry%%:*}" = "$id" ] || continue
        pid="${entry#*:}"
        wait "$pid" 2>/dev/null || true
        EST_PIDS="${EST_PIDS/ $entry / }"
        break
    done
    PREWARMED=$(cat "$EST_TMP/$id" 2>/dev/null)
    return 0
}

start_estimates() {
    [ "$COLLECT_SIZES" = true ] || return 0
    mkdir -p "$FC_STATE_DIR" 2>/dev/null || return 0
    EST_TMP=$(mktemp -d "$FC_STATE_DIR/est.XXXXXX" 2>/dev/null) || { EST_TMP=""; return 0; }
    EST_PIDS=""

    # A cached estimate needs no tool call at all — do not even start it.
    if [ "$CLEAN_DOCKER" = true ] && fc_has_cmd docker \
        && ! est_cache_get docker_size "$ESTIMATE_CACHE_TTL"; then
        prewarm docker_df 20 docker system df --format '{{.Reclaimable}}'
    fi
    if [ "$CLEAN_PACKAGE_MANAGERS" = true ]; then
        if fc_has_cmd brew && ! est_cache_get brew_size "$ESTIMATE_CACHE_TTL"; then
            prewarm brew_cleanup 120 brew cleanup -n -s --prune=all
        fi
        if fc_has_cmd yarn && ! est_cache_get yarn_cache_dir "$ESTIMATE_CACHE_TTL"; then
            prewarm yarn_cache_dir 10 yarn cache dir
        fi
        if fc_has_cmd pnpm && ! est_cache_get pnpm_store "$ESTIMATE_CACHE_TTL"; then
            prewarm pnpm_store 15 pnpm store path
        fi
        if fc_has_cmd pip3 && ! est_cache_get pip_cache_dir "$ESTIMATE_CACHE_TTL"; then
            prewarm pip_cache_dir 15 pip3 cache dir
        fi
        if fc_has_cmd uv && ! est_cache_get uv_cache_dir "$ESTIMATE_CACHE_TTL"; then
            prewarm uv_cache_dir 15 uv cache dir
        fi
    fi
    return 0
}

stop_estimates() {
    local entry
    for entry in $EST_PIDS; do
        wait "${entry#*:}" 2>/dev/null || true
    done
    EST_PIDS=""
    [ -n "$EST_TMP" ] && rm -rf "$EST_TMP" 2>/dev/null
    EST_TMP=""
    return 0
}

# Size from a cached estimate or from the prewarmed output of `docker system df`.
est_docker_size() {
    if est_cache_get docker_size "$ESTIMATE_CACHE_TTL"; then
        EST_KB="$EST_VAL"
        return 0
    fi
    if prewarm_output docker_df; then
        EST_KB=$(printf '%s' "$PREWARMED" | sed 's/ *(.*//' | human_to_kb)
        [ "${EST_KB:-0}" -gt 0 ] && est_cache_put "$EST_KB" docker_size
    fi
    return 0
}

# Size from a cached estimate or from the prewarmed output of `brew cleanup -n`.
est_brew_size() {
    if est_cache_get brew_size "$ESTIMATE_CACHE_TTL"; then
        EST_KB="$EST_VAL"
        return 0
    fi
    if prewarm_output brew_cleanup; then
        local est
        est=$(printf '%s' "$PREWARMED" | sed -n 's/.*free approximately \(.*\) of disk space.*/\1/p' | human_to_kb)
        if [ "${est:-0}" -gt 0 ]; then
            EST_KB="$est"
            est_cache_put "$est" brew_size
        fi
    fi
    return 0
}

# Folder reported by a prewarmed `*-cache dir` style command (sets EST_DIR).
est_cache_dir() {
    if est_cache_get "$1" "$ESTIMATE_CACHE_TTL"; then
        EST_DIR="$EST_VAL"
        return 0
    fi
    EST_DIR=""
    if prewarm_output "$1"; then
        EST_DIR=$(printf '%s\n' "$PREWARMED" | grep . | tail -1)
        [ -n "$EST_DIR" ] && est_cache_put "$EST_DIR" "$1"
    fi
    return 0
}

estimate_cmd() {
    EST_KB=-1
    EST_DIR=""
    EST_NOTE=""
    case "$1" in
        docker_prune) est_docker_size ;;
        npm_cache) EST_DIR="$HOME/.npm/_cacache" ;;
        yarn_cache) est_cache_dir yarn_cache_dir ;;
        pnpm_prune) est_cache_dir pnpm_store; EST_NOTE="(at most)" ;;
        bun_cache) EST_DIR="$HOME/.bun/install/cache" ;;
        brew_cleanup)
            EST_DIR=$(brew --cache 2>/dev/null)
            est_brew_size
            ;;
        pip_cache) est_cache_dir pip_cache_dir ;;
        uv_prune) est_cache_dir uv_cache_dir; EST_NOTE="(at most)" ;;
    esac
    if [ "$EST_KB" = "-1" ] && [ -n "$EST_DIR" ]; then
        EST_KB=$(du_kb "$EST_DIR")
    fi
    [ -n "$EST_KB" ] || EST_KB=0
}

# add_cmd_target <category> <label> <cmd_id> <reason>
add_cmd_target() {
    local category="$1" label="$2" cmd_id="$3" reason="$4"
    cmd_available "$cmd_id" || return 0

    local kb=-1 excluded=false note=""
    EST_DIR=""
    if [ "$COLLECT_SIZES" = true ]; then
        estimate_cmd "$cmd_id"
        kb="$EST_KB"
        note="$EST_NOTE"
        # Caches living in ~/Library/Caches are already part of the "User caches" total.
        if [ "$CLEAN_SYSTEM_CACHES" = true ] && [[ "$EST_DIR" == "$HOME/Library/Caches/"* ]]; then
            excluded=true
            note="(counted in User caches)"
        fi
    fi

    TARGET_SEQ=$((TARGET_SEQ + 1))
    printf 'C\t%s\t%s\t%s\t%s\t%s\t%s\n' "$TARGET_SEQ" "$category" "$label" "$cmd_id" "$kb" "$reason" >> "$PLAN_FILE"
    local where
    where="runs: $(cmd_text "$cmd_id")"
    [ -n "${EST_DIR:-}" ] && [ "$COLLECT_SIZES" = true ] && where="$(tilde "$EST_DIR"), $where"
    report_add "$category" "$label" "$kb" 0 "" "$reason" "$note" "$excluded" "$where"
}

# /usr/bin/git is a stub that opens an "install developer tools" dialog without the CLT.
git_usable() {
    local git_bin
    git_bin=$(command -v git 2>/dev/null) || return 1
    [ "$git_bin" != /usr/bin/git ] || xcode-select -p >/dev/null 2>&1
}

# Read-only git query inside a project (fsmonitor could run a configured hook).
project_git() {
    local dir="$1"
    shift
    GIT_OPTIONAL_LOCKS=0 git -C "$dir" -c core.fsmonitor=false "$@" 2>/dev/null
}

# Build output inside git projects (.next, dist, coverage, ...). git decides what is safe:
# the folder must be ignored and hold no tracked file. See PROJECT_* in the configuration.
collect_project_artifacts() {
    local label="Build artifacts in projects"
    if ! git_usable; then
        add_skip "$label: git is not available (it decides what is safe to remove)"
        return 0
    fi

    local roots=() root real name names=()
    if [ "${#PROJECT_DIRS[@]}" -gt 0 ]; then
        roots=("${PROJECT_DIRS[@]}")
    else
        roots=("${PROJECT_DIRS_DEFAULT[@]}")
    fi
    if [ "${#PROJECT_ARTIFACT_NAMES[@]}" -gt 0 ]; then
        for name in "${PROJECT_ARTIFACT_NAMES[@]}"; do
            case "$name" in
                ""|.|..|.git|*/*) continue ;;
            esac
            [ "${#names[@]}" -gt 0 ] && names+=(-o)
            names+=(-name "$name")
        done
    fi
    [ "${#names[@]}" -gt 0 ] || return 0

    # Reference file whose mtime is "now - PROJECT_ARTIFACT_AGE_DAYS".
    local ref=""
    if [ "$PROJECT_ARTIFACT_AGE_DAYS" -gt 0 ]; then
        mkdir -p "$FC_STATE_DIR"
        ref=$(mktemp "$FC_STATE_DIR/ageref.XXXXXX" 2>/dev/null) || ref=""
        if [ -z "$ref" ] || ! touch -t "$(date -v-"${PROJECT_ARTIFACT_AGE_DAYS}"d '+%Y%m%d%H%M.%S')" "$ref" 2>/dev/null; then
            [ -n "$ref" ] && rm -f "$ref"
            add_skip "$label: cannot check how old the folders are"
            return 0
        fi
    fi

    # Matching folders are not descended into; dependency and VCS folders are never searched.
    local found=""
    for root in "${roots[@]}"; do
        root=$(expand_path "$root")
        [ -d "$root" ] || continue
        real=$(normalize_path "$root" 2>/dev/null) || continue
        found="${found}$(find "$real" -mindepth 1 -maxdepth "$PROJECT_SCAN_DEPTH" \
            \( -type d \( "${names[@]}" \) -prune -print \) -o \
            \( \( -name .git -o -name node_modules -o -name Library -o -name .Trash \) -prune \) 2>/dev/null)"$'\n'
    done

    local art parent base accepted="" n_recent=0 n_kept=0
    while IFS= read -r art; do
        [ -n "$art" ] || continue
        parent="${art%/*}"
        base="${art##*/}"
        is_excluded_path "$art" && continue
        if ! project_git "$parent" rev-parse --is-inside-work-tree >/dev/null; then
            debug_log "$label: $(tilde "$art") is not inside a git project — kept"
            n_kept=$((n_kept + 1))
            continue
        fi
        if ! project_git "$parent" check-ignore -q -- "$base" \
            || [ -n "$(project_git "$parent" ls-files -- "$base" | head -1)" ]; then
            debug_log "$label: $(tilde "$art") is not ignored by git or holds tracked files — kept"
            n_kept=$((n_kept + 1))
            continue
        fi
        if [ -n "$ref" ] && { [ "$art" -nt "$ref" ] || [ -n "$(find "$art" -newer "$ref" -print -quit 2>/dev/null)" ]; }; then
            debug_log "$label: $(tilde "$art") was written in the last $PROJECT_ARTIFACT_AGE_DAYS days — kept"
            n_recent=$((n_recent + 1))
            continue
        fi
        accepted="${accepted}${parent}"$'\t'"${base}"$'\n'
    done <<< "$(printf '%s' "$found" | sort -u)"
    [ -n "$ref" ] && rm -f "$ref"

    [ "$n_recent" -gt 0 ] && add_skip "$label: $(plural "$n_recent" folder) kept (written in the last $PROJECT_ARTIFACT_AGE_DAYS days)"
    [ "$n_kept" -gt 0 ] && add_skip "$label: $(plural "$n_kept" folder) kept (not ignored by git, tracked files inside, or no git project)"
    [ -n "$accepted" ] || return 0

    # One target per project folder: its direct children with the accepted names.
    local reason="ignored by git, recreated by the next build"
    [ "$PROJECT_ARTIFACT_AGE_DAYS" -gt 0 ] && reason="ignored by git and untouched for ${PROJECT_ARTIFACT_AGE_DAYS}+ days, recreated by the next build"
    local prev="" preds=()
    while IFS=$'\t' read -r parent base; do
        if [ "$parent" != "$prev" ]; then
            [ -n "$prev" ] && add_dir_target "$CAT_PROJECTS" "$label" "$prev" "$reason" -type d \( "${preds[@]}" \)
            prev="$parent"
            preds=()
        fi
        [ -n "$parent" ] || continue
        [ "${#preds[@]}" -gt 0 ] && preds+=(-o)
        preds+=(-name "$base")
    done <<< "$(printf '%s' "$accepted" | sort)"$'\n'
    [ -n "$prev" ] && [ "${#preds[@]}" -gt 0 ] && add_dir_target "$CAT_PROJECTS" "$label" "$prev" "$reason" -type d \( "${preds[@]}" \)
    return 0
}

ELECTRON_CACHE_DIRS=("Cache" "Code Cache" "GPUCache" "CachedData" "DawnCache" "DawnGraphiteCache" "DawnWebGPUCache")

collect_electron_app() {
    local name="$1" base="$2" sub
    [ -d "$base" ] || return 0
    for sub in "${ELECTRON_CACHE_DIRS[@]}"; do
        add_dir_target "$CAT_APPS" "$name cache" "$base/$sub" "app disk cache, rebuilt automatically"
    done
}

collect_chromium_browser() {
    local name="$1" base="$2" profile sub
    [ -d "$base" ] || return 0
    local reason="browser cache; cookies, history and passwords are kept"

    shopt -s nullglob
    for profile in "$base/Default" "$base/Profile "* "$base/Guest Profile"; do
        [ -d "$profile" ] || continue
        for sub in "Cache" "Code Cache" "GPUCache" "DawnCache" "DawnGraphiteCache" "DawnWebGPUCache"; do
            add_dir_target "$CAT_BROWSERS" "$name cache (all profiles)" "$profile/$sub" "$reason"
        done
    done
    shopt -u nullglob
    for sub in "GrShaderCache" "ShaderCache" "GraphiteDawnCache" "GPUPersistentCache"; do
        add_dir_target "$CAT_BROWSERS" "$name cache (all profiles)" "$base/$sub" "$reason"
    done
}

collect_docker() {
    if ! fc_has_cmd docker; then
        debug_log "Docker not installed"
        return 0
    fi
    if ! fc_run_timeout 5 docker info >/dev/null 2>&1; then
        add_skip "Docker: daemon is not running"
        return 0
    fi
    local reason="not used by any container; pulled/built again when needed."
    if docker_has_safe_volumes; then
        reason="$reason Named volumes are kept"
    else
        reason="$reason Preserving all volumes (Docker < 23)"
    fi
    add_cmd_target "$CAT_DOCKER" "Unused images, containers, build cache" docker_prune "$reason"
}

collect_package_managers() {
    local dl="download cache, fetched again when needed"
    if fc_has_cmd npm; then
        add_cmd_target "$CAT_DEV" "npm cache" npm_cache "$dl"
    else
        add_dir_target "$CAT_DEV" "npm cache" "$HOME/.npm/_cacache" "$dl"
    fi
    add_cmd_target "$CAT_DEV" "yarn cache" yarn_cache "$dl"
    add_cmd_target "$CAT_DEV" "pnpm store (unreferenced packages)" pnpm_prune "packages no project uses any more"
    if fc_has_cmd bun; then
        add_cmd_target "$CAT_DEV" "bun cache" bun_cache "$dl"
    else
        add_dir_target "$CAT_DEV" "bun cache" "$HOME/.bun/install/cache" "$dl"
    fi
    add_cmd_target "$CAT_DEV" "Homebrew cleanup" brew_cleanup "old package versions and downloads"
    add_cmd_target "$CAT_DEV" "pip cache" pip_cache "$dl"
    add_cmd_target "$CAT_DEV" "uv cache (unused entries)" uv_prune "$dl"
    add_dir_target "$CAT_DEV" "Cargo registry cache" "$HOME/.cargo/registry/cache" "downloaded crates, fetched again when needed"
    add_dir_target "$CAT_DEV" "XDG caches (~/.cache)" "$HOME/.cache" "tool caches (pip, pre-commit, playwright…), rebuilt on demand"
    add_dir_target "$CAT_DEV" "Gradle caches" "$HOME/.gradle/caches" "compiled dependencies, rebuilt on the next build"
    add_dir_target "$CAT_DEV" "Rust toolchain downloads" "$HOME/.rustup/downloads" "archives of toolchains that are already installed"
    add_dir_target "$CAT_DEV" "Rust toolchain temp files" "$HOME/.rustup/tmp" "leftover extraction temp files"
    add_dir_target "$CAT_DEV" "Yarn Berry cache" "$HOME/.yarn/berry/cache" "download cache, fetched again when needed"

    add_dir_target "$CAT_DEV" "Xcode DerivedData" "$HOME/Library/Developer/Xcode/DerivedData" "build products, rebuilt by Xcode"
    add_dir_target "$CAT_DEV" "Xcode SwiftUI previews" "$HOME/Library/Developer/Xcode/UserData/Previews" "preview builds, regenerated on demand"
    add_dir_target "$CAT_DEV" "Simulator caches" "$HOME/Library/Developer/CoreSimulator/Caches" "rebuilt by the simulator"
    local platform
    for platform in iOS watchOS tvOS; do
        add_dir_target "$CAT_DEV" "Xcode device support files" "$HOME/Library/Developer/Xcode/$platform DeviceSupport" \
            "debug symbols, copied again when a device connects"
        add_dir_target "$CAT_DEV" "Xcode device logs" "$HOME/Library/Developer/Xcode/$platform Device Logs" \
            "device console logs from earlier debugging sessions"
    done
    add_dir_target "$CAT_DEV" "Old iPhone/iPad firmware" "$HOME/Library/iTunes/iPhone Software Updates" ".ipsw files, downloaded again when needed"
    add_dir_target "$CAT_DEV" "Old iPhone/iPad firmware" "$HOME/Library/iTunes/iPad Software Updates" ".ipsw files, downloaded again when needed"
    if [ -d "$HOME/Library/Developer/CoreSimulator/Devices" ]; then
        if cmd_available simctl_unavailable; then
            add_cmd_target "$CAT_DEV" "Unavailable simulators" simctl_unavailable "simulators whose runtime is no longer installed"
        else
            add_skip "Unavailable simulators: simctl needs Xcode (the Command Line Tools alone do not provide it)"
        fi
    fi
}

collect_app_caches() {
    local skip_library_caches="$1"
    local app_support="$HOME/Library/Application Support"

    collect_electron_app "Cursor" "$app_support/Cursor"
    collect_electron_app "VS Code" "$app_support/Code"
    collect_electron_app "Windsurf" "$app_support/Windsurf"
    collect_electron_app "Antigravity" "$app_support/Antigravity"
    collect_electron_app "Slack" "$app_support/Slack"
    collect_electron_app "Notion" "$app_support/Notion"
    collect_electron_app "Discord" "$app_support/discord"
    collect_electron_app "Figma" "$app_support/Figma"
    collect_electron_app "Obsidian" "$app_support/obsidian"
    collect_electron_app "Postman" "$app_support/Postman"
    add_dir_target "$CAT_APPS" "Slack cache" "$app_support/Slack/Service Worker/CacheStorage" "app disk cache, rebuilt automatically"
    add_dir_target "$CAT_APPS" "Zed cache" "$app_support/Zed/Cache" "app disk cache, rebuilt automatically"
    add_dir_target "$CAT_APPS" "Spotify cache" "$app_support/Spotify/PersistentCache" "streaming cache, downloaded again when played"

    # Telegram media: <group container>/{stable,appstore,beta}/account-*/postbox/media
    local media
    shopt -s nullglob
    for media in "$HOME/Library/Group Containers/"*.ru.keepcoder.Telegram/*/account-*/postbox/media \
                 "$HOME/Library/Group Containers/"*.ru.keepcoder.Telegram/account-*/postbox/media; do
        add_dir_target "$CAT_APPS" "Telegram media cache" "$media" "downloaded media, fetched from Telegram cloud when opened"
    done
    shopt -u nullglob

    if [ "$skip_library_caches" = false ]; then
        add_dir_target "$CAT_APPS" "Spotify cache" "$HOME/Library/Caches/com.spotify.client" "streaming cache, downloaded again when played"
        add_dir_target "$CAT_APPS" "JetBrains caches" "$HOME/Library/Caches/JetBrains" "IDE indexes and caches, rebuilt on start"
    fi
}

collect_browser_caches() {
    local skip_library_caches="$1"
    local app_support="$HOME/Library/Application Support"

    collect_chromium_browser "Chrome" "$app_support/Google/Chrome"
    collect_chromium_browser "Arc" "$app_support/Arc/User Data"
    collect_chromium_browser "Brave" "$app_support/BraveSoftware/Brave-Browser"
    collect_chromium_browser "Edge" "$app_support/Microsoft Edge"

    if [ "$skip_library_caches" = false ]; then
        local reason="browser cache; cookies, history and passwords are kept"
        add_dir_target "$CAT_BROWSERS" "Chrome HTTP cache" "$HOME/Library/Caches/Google/Chrome" "$reason"
        add_dir_target "$CAT_BROWSERS" "Brave HTTP cache" "$HOME/Library/Caches/BraveSoftware" "$reason"
        add_dir_target "$CAT_BROWSERS" "Edge HTTP cache" "$HOME/Library/Caches/Microsoft Edge" "$reason"
        add_dir_target "$CAT_BROWSERS" "Firefox cache" "$HOME/Library/Caches/Firefox" "$reason"
    fi
}

# Temp dirs are shared with running processes (ssh-agent/launchd sockets, tmux, IDE helpers):
# only our own entries untouched for TEMP_FILE_AGE_DAYS are planned.
collect_temp_dir() {
    local dir="$1" label="$2"
    [ -d "$dir" ] || return 0
    local total
    total=$(find "$dir" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')

    add_dir_target "$CAT_SYSTEM" "$label" "$dir" \
        "your temp files untouched for ${TEMP_FILE_AGE_DAYS}+ days" \
        -user "$(id -un)" -mtime +"$TEMP_FILE_AGE_DAYS" ! -type s \
        ! -name 'com.apple.*' ! -name 'tmux-*' ! -name '.X*' ! -name 'claude-*'

    local kept=$((total - LAST_COUNT))
    if [ "$kept" -gt 0 ]; then
        add_skip "$label: $(plural "$kept" entry | sed 's/entrys/entries/') kept (newer than ${TEMP_FILE_AGE_DAYS} days, sockets, system or other users' files)"
    fi
}

collect_system() {
    if [ "$CLEAN_SYSTEM_CACHES" = true ]; then
        add_dir_target "$CAT_SYSTEM" "User caches" "$HOME/Library/Caches" "app caches, rebuilt automatically"
        add_dir_target "$CAT_SYSTEM" "User logs" "$HOME/Library/Logs" "old app logs and crash reports"
    fi
    if [ "$CLEAN_TRASH" = true ]; then
        add_dir_target "$CAT_SYSTEM" "Trash" "$HOME/.Trash" "files you already deleted"
    fi
    if [ "$CLEAN_TEMP_FILES" = true ]; then
        collect_temp_dir /private/tmp "Temporary files (/tmp)"
        collect_temp_dir /private/var/tmp "Temporary files (/var/tmp)"
    fi
}

# Build a plan into $1.
collect_plan() {
    PLAN_FILE="$1"
    mkdir -p "$(dirname "$PLAN_FILE")"
    : > "$PLAN_FILE" || { log_fail "Cannot write plan file $PLAN_FILE"; return 1; }
    chmod 600 "$PLAN_FILE"
    {
        echo "$PLAN_HEADER"
        echo "# created=$(date +%s) date=$START_DATE uid=$(id -u) home=$HOME"
        echo "# Apply with: cleaner.sh --apply $PLAN_FILE — changed or missing items are kept."
        echo "# Lines: T=folder target, I=item (mtime, path) of the preceding target, C=cleanup command id"
    } >> "$PLAN_FILE"

    start_estimates

    local skip_library_caches=false
    [ "$CLEAN_SYSTEM_CACHES" = true ] && skip_library_caches=true

    local name flag
    for name in DOCKER PACKAGE_MANAGERS PROJECT_ARTIFACTS APP_CACHES BROWSER_CACHES; do
        flag="CLEAN_$name"
        [ "${!flag}" = true ] || add_skip "$(printf '%s' "$name" | tr '_' ' ' | tr '[:upper:]' '[:lower:]'): disabled in cleaner.conf ($flag=false)"
    done
    for name in SYSTEM_CACHES TRASH TEMP_FILES; do
        flag="CLEAN_$name"
        [ "${!flag}" = true ] || add_skip "$(printf '%s' "$name" | tr '_' ' ' | tr '[:upper:]' '[:lower:]'): disabled in cleaner.conf ($flag=false)"
    done

    [ "$CLEAN_DOCKER" = true ] && collect_docker
    [ "$CLEAN_PACKAGE_MANAGERS" = true ] && collect_package_managers
    [ "$CLEAN_PROJECT_ARTIFACTS" = true ] && collect_project_artifacts
    [ "$CLEAN_APP_CACHES" = true ] && collect_app_caches "$skip_library_caches"
    [ "$CLEAN_BROWSER_CACHES" = true ] && collect_browser_caches "$skip_library_caches"
    collect_system
    report_flush_category
    stop_estimates
    return 0
}

print_scan_summary() {
    if [ -n "$SKIPS" ]; then
        log ""
        log "⏭  Skipped"
        log "${SKIPS%$'\n'}"
    fi
    log ""
    log "$LOG_SEP"
    log "📊 Reclaimable: ~$(fmt_kb "$TOTAL_KB") in $TARGET_SEQ targets ($ITEM_TOTAL files/folders)"
    log "   Estimates: files in use or protected by macOS are only found while cleaning."
}

# Local APFS snapshots keep freed blocks allocated; the user has to purge them with sudo.
report_local_snapshots() {
    fc_has_cmd tmutil || return 0
    local snap_out snap_count snap_date
    snap_out=$(fc_run_timeout 10 tmutil listlocalsnapshots / 2>/dev/null || true)
    snap_count=$(printf '%s\n' "$snap_out" | grep -c "com.apple.TimeMachine" || true)
    [ "$snap_count" -gt 0 ] || return 0

    # `tmutil deletelocalsnapshots` takes a snapshot date, not a mount point.
    snap_date=$(printf '%s\n' "$snap_out" | sed -n 's/.*com\.apple\.TimeMachine\.\([0-9-]*\)\.local.*/\1/p' | head -1)
    log ""
    log "💡 Note: $snap_count local Time Machine APFS snapshot(s) detected — freed space may stay"
    log "   inside them until they are purged."
    log "   One: sudo tmutil deletelocalsnapshots ${snap_date:-<date>}"
    log "   All: sudo tmutil thinlocalsnapshots / 999999999999 4"
    return 0
}

# ============================================================================
# EXECUTOR — applies a plan
# ============================================================================

A_CAT=""
A_LABEL=""
A_REMOVED=0
A_CHANGED=0
A_LOCKED=0
A_ERR=""
A_KEPT_KB=0
A_REMOVED_KB=0
HOT_REF=""

# Reference file whose mtime is "now - RECENT_WRITE_GUARD_MIN"; created once per apply run.
hot_reference_ready() {
    [ "${RECENT_WRITE_GUARD_MIN:-0}" -gt 0 ] 2>/dev/null || return 1
    if [ -n "$HOT_REF" ] && [ -e "$HOT_REF" ]; then
        return 0
    fi
    HOT_REF=""
    local stamp
    stamp=$(date -r $(( $(date +%s) - RECENT_WRITE_GUARD_MIN * 60 )) '+%Y%m%d%H%M.%S' 2>/dev/null) || return 1
    HOT_REF=$(mktemp "$FC_STATE_DIR/hotref.XXXXXX" 2>/dev/null) || { HOT_REF=""; return 1; }
    if ! touch -t "$stamp" "$HOT_REF" 2>/dev/null; then
        rm -f "$HOT_REF"; HOT_REF=""; return 1
    fi
    return 0
}

# Direct children of <dir> that contain anything written after <ref>.
hot_children() {
    local dir="$1" ref="$2"
    find "$dir" -mindepth 2 -newer "$ref" -print 2>/dev/null \
        | awk -v d="$dir/" 'index($0, d) == 1 { p = substr($0, length(d) + 1); sub(/\/.*/, "", p); print d p }' \
        | sort -u
}

apply_flush() {
    [ -z "$A_LABEL" ] && return 0
    if [ -n "$A_ERR" ]; then
        log_fail "$A_LABEL: $A_ERR"
    elif [ "$A_LOCKED" -gt 0 ]; then
        log_warn "$A_LABEL: removed $A_REMOVED, $A_LOCKED locked or protected by macOS"
    elif [ "$A_REMOVED" -gt 0 ]; then
        local extra=""
        [ "$A_CHANGED" -gt 0 ] && extra=", $A_CHANGED changed or in use — kept"
        log_ok "$A_LABEL: removed $(plural "$A_REMOVED" item)$extra"
    elif [ "$A_CHANGED" -gt 0 ]; then
        log_warn "$A_LABEL: $A_CHANGED changed or in use since the scan — kept"
    else
        debug_log "$A_LABEL: nothing left to clean"
    fi
    A_LABEL=""; A_REMOVED=0; A_CHANGED=0; A_LOCKED=0; A_ERR=""
}

apply_begin() {
    local category="$1" label="$2"
    if [ "$label" != "$A_LABEL" ]; then
        apply_flush
        A_LABEL="$label"
    fi
    if [ "$category" != "$A_CAT" ]; then
        log ""
        log "$category"
        A_CAT="$category"
    fi
}

# Paths from a newline list → how many still exist
count_existing() {
    [ -z "$1" ] && { printf '0'; return; }
    printf '%s\n' "$1" | tr '\n' '\0' | xargs -0 stat -f x 2>/dev/null | wc -l | tr -d ' '
}

apply_dir_target() {
    local id="$1" category="$2" label="$3" dir="$4" planned="$5"
    apply_begin "$category" "$label"

    if [ "$VALIDATE_PATHS" = true ] && ! validate_path "$dir"; then
        A_ERR="path refused by safety checks ($dir)"
        return
    fi
    if [ -L "$dir" ] || [ ! -d "$dir" ]; then
        debug_log "$A_LABEL: $(tilde "$dir") no longer exists"
        return
    fi
    local real
    real=$(normalize_path "$dir" 2>/dev/null || printf '%s' "$dir")
    if [ "$real" != "$dir" ]; then
        A_ERR="$(tilde "$dir") now resolves elsewhere — skipped"
        return
    fi

    # The plan may predate the current cleaner.conf: honor exclusions here too.
    planned=$(printf '%s\n' "$planned" | filter_excluded)
    [ -z "$planned" ] && return

    local current unchanged n_outside n_present n_unchanged left hot kept_here
    current=$(printf '%s\n' "$planned" | cut -f2- | tr '\n' '\0' | xargs -0 stat -f '%m%t%N' 2>/dev/null)
    # Only direct children of the folder whose mtime still matches the plan.
    unchanged=$(awk -F'\t' -v d="$dir/" '
        NR == FNR { now[$2] = $1; next }
        index($2, d) == 1 && substr($2, length(d) + 1) !~ /\// && ($2 in now) && now[$2] == $1 { print $2 }
    ' <(printf '%s\n' "$current") <(printf '%s\n' "$planned"))

    n_outside=$(printf '%s\n' "$planned" | awk -F'\t' -v d="$dir/" \
        'NF && !(index($2, d) == 1 && substr($2, length(d) + 1) !~ /\//)' | grep -c . || true)
    if [ "$n_outside" -gt 0 ]; then
        A_ERR="$n_outside planned entries are outside $(tilde "$dir") — refused"
    fi
    n_present=$(printf '%s\n' "$current" | awk -F'\t' -v d="$dir/" \
        'NF >= 2 && index($2, d) == 1 && substr($2, length(d) + 1) !~ /\//' | grep -c . || true)
    n_unchanged=$(printf '%s' "$unchanged" | grep -c . || true)
    A_CHANGED=$((A_CHANGED + n_present - n_unchanged))

    # A child folder whose mtime did not move can still be in use: writing into an existing
    # file inside it leaves the folder's own mtime untouched. Keep recently written folders.
    if [ "$n_unchanged" -gt 0 ] && hot_reference_ready; then
        hot=$(hot_children "$dir" "$HOT_REF")
        if [ -n "$hot" ]; then
            local n_hot
            n_hot=$(printf '%s\n' "$hot" | grep -c . || true)
            unchanged=$(printf '%s\n' "$unchanged" | grep -vxF -f <(printf '%s\n' "$hot") || true)
            A_CHANGED=$((A_CHANGED + n_hot))
            n_unchanged=$(printf '%s' "$unchanged" | grep -c . || true)
        fi
    fi
    [ "$n_unchanged" -eq 0 ] && return

    # A plan made with --plan carries sizes; a plain run does not, so measure what is about
    # to be removed (metadata only, same paths rm walks next).
    local removed_kb=0
    if [ "${APPLY_PLAN_KB:-0}" -le 0 ] && [ "$n_unchanged" -gt 0 ]; then
        removed_kb=$(printf '%s\n' "$unchanged" | tr '\n' '\0' | du_total_kb)
    fi

    # xargs keeps huge lists (e.g. Telegram media) below ARG_MAX
    printf '%s\n' "$unchanged" | tr '\n' '\0' | xargs -0 rm -rf 2>/dev/null
    left=$(count_existing "$unchanged")
    A_REMOVED=$((A_REMOVED + n_unchanged - left))
    A_LOCKED=$((A_LOCKED + left))

    # Size of everything that survived (changed, in use, outside or locked) for an honest summary.
    kept_here=$(( n_present - n_unchanged + left + n_outside ))
    if [ "$kept_here" -gt 0 ] && [ "${APPLY_PLAN_KB:-0}" -gt 0 ]; then
        A_KEPT_KB=$(( A_KEPT_KB + $(printf '%s\n' "$planned" | cut -f2- | tr '\n' '\0' | du_total_kb) ))
    fi
    if [ "$removed_kb" -gt 0 ]; then
        # Anything macOS refused to delete is still there; do not count it as freed.
        if [ "$left" -gt 0 ]; then
            removed_kb=$(( removed_kb - $(printf '%s\n' "$unchanged" | tr '\n' '\0' | du_total_kb) ))
            [ "$removed_kb" -lt 0 ] && removed_kb=0
        fi
        A_REMOVED_KB=$((A_REMOVED_KB + removed_kb))
    fi
}

apply_cmd_target() {
    local category="$1" cmd_id="$2" label="$3"
    apply_begin "$category" "$label"

    case "$cmd_id" in
        docker_prune|npm_cache|yarn_cache|pnpm_prune|bun_cache|brew_cleanup|pip_cache|uv_prune|simctl_unavailable) ;;
        *)
            A_ERR="unknown command '$cmd_id' in plan — refused"
            return
            ;;
    esac
    if ! cmd_available "$cmd_id"; then
        # Not an error: the tool was uninstalled (or never fully installed) since the plan.
        log "ℹ️  $A_LABEL: its tool is not available — skipped"
        A_LABEL=""
        return
    fi
    if [ "$cmd_id" = docker_prune ] && ! fc_run_timeout 5 docker info >/dev/null 2>&1; then
        log "ℹ️  $A_LABEL: Docker is not running — skipped"
        A_LABEL=""
        return
    fi
    local out rc
    out=$(run_cmd_id "$cmd_id" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ]; then
        local note
        note=$(printf '%s\n' "$out" | sed -n 's/^NOTE: //p' | tail -1)
        log_ok "$A_LABEL: done${note:+ — $note}"
        A_LABEL=""
    else
        A_ERR="failed (exit $rc): $(printf '%s' "$out" | grep . | tail -1)"
    fi
}

# Refuse plans that are not ours: wrong header, other owner, writable by others.
check_plan_file() {
    local plan="$1"
    if [ ! -f "$plan" ] || [ -L "$plan" ]; then
        log_fail "Plan not found: $plan (create one with cleaner.sh --plan)"
        return 1
    fi
    if [ "$(stat -f %u "$plan")" != "$(id -u)" ]; then
        log_fail "Plan $plan is not owned by you — refused"
        return 1
    fi
    local perm
    perm=$(stat -f %Lp "$plan")
    if [ $(( 8#$perm & 8#022 )) -ne 0 ]; then
        log_fail "Plan $plan is writable by others (mode $perm) — refused"
        return 1
    fi
    if [ "$(head -1 "$plan")" != "$PLAN_HEADER" ]; then
        log_fail "$plan is not a fuck-cleanmymac plan (or an incompatible version)"
        return 1
    fi
    local created age_h
    created=$(sed -n '2s/.*created=\([0-9]*\).*/\1/p' "$plan")
    if [[ "$created" =~ ^[0-9]+$ ]]; then
        age_h=$(( ($(date +%s) - created) / 3600 ))
        if [ "$age_h" -ge "$PLAN_MAX_AGE_HOURS" ]; then
            log "⚠️  Plan is ${age_h} h old; everything changed since then is kept anyway."
        fi
    fi
    return 0
}

APPLY_PLAN_KB=0

apply_plan() {
    local plan="$1"
    local kind id f3 f4 f5 f6 rest
    local p_id="" p_dir="" p_cat="" p_label="" p_items=""
    local orphans=0
    APPLY_PLAN_KB=0
    A_KEPT_KB=0
    A_REMOVED_KB=0

    # One pass over the plan: items are buffered for the target they belong to, so no
    # target has to re-read (and re-scan) the whole plan file.
    flush_dir_target() {
        [ -n "$p_id" ] || return 0
        apply_dir_target "$p_id" "$p_cat" "$p_label" "$p_dir" "$p_items"
        p_id=""; p_dir=""; p_cat=""; p_label=""; p_items=""
        return 0
    }

    while IFS=$'\t' read -r kind id f3 f4 f5 f6 rest <&3; do
        case "$kind" in
            T)
                flush_dir_target
                p_id="$id"; p_cat="$f3"; p_label="$f4"; p_dir="$f5"; p_items=""
                # f6 in T lines is size_kb
                if [[ "$f6" =~ ^[0-9]+$ ]] && [ "$f6" -gt 0 ]; then
                    APPLY_PLAN_KB=$((APPLY_PLAN_KB + f6))
                fi
                ;;
            I)
                if [ -n "$p_id" ] && [ "$id" = "$p_id" ]; then
                    p_items="${p_items}${f3}"$'\t'"${f4}"$'\n'
                else
                    # An item that belongs to no target is either a corrupted or a crafted plan.
                    orphans=$((orphans + 1))
                    [ "$VERBOSE_MODE" = true ] && log "⚠️  Ignored plan item for unknown target (id '$id'): $f4"
                fi
                ;;
            C)
                flush_dir_target
                apply_cmd_target "$f3" "$f5" "$f4"
                # f6 in C lines is kb (-1 or size)
                if [[ "$f6" =~ ^[0-9]+$ ]] && [ "$f6" -gt 0 ]; then
                    APPLY_PLAN_KB=$((APPLY_PLAN_KB + f6))
                fi
                ;;
        esac
    done 3< "$plan"
    flush_dir_target
    apply_flush
    [ "$orphans" -gt 0 ] && log_warn "Ignored $orphans plan item line(s) that belong to no target"
    [ -n "$HOT_REF" ] && rm -f "$HOT_REF" 2>/dev/null
    HOT_REF=""
    return 0
}

rotate_logs() {
    [ -d "$LOG_DIR" ] || return 0
    local old_logs count
    old_logs=$(find "$LOG_DIR" -type f \( -name "*.log" -o -name "*.log.1" \) -mtime +"$LOG_RETENTION_DAYS" 2>/dev/null)
    [ -z "$old_logs" ] && return 0
    count=$(fc_count_lines "$old_logs")
    if find "$LOG_DIR" -type f \( -name "*.log" -o -name "*.log.1" \) -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null; then
        log_ok "Removed $count logs older than $LOG_RETENTION_DAYS days"
    else
        log_fail "Failed to rotate old logs"
    fi
}

# ============================================================================
# MAIN
# ============================================================================

finish_clean() {
    local before="$1" after diff runtime msg actual
    after=$(fc_disk_free_mb)
    diff=$(( ${after:-0} - before ))
    [ "$diff" -lt 0 ] && diff=0
    runtime=$(( $(date +%s) - START_SEC ))
    actual=$(( APPLY_PLAN_KB - A_KEPT_KB ))
    [ "$actual" -lt 0 ] && actual=0

    log ""
    log "$LOG_SEP"
    log "📊 SUMMARY:"
    if [ "$APPLY_PLAN_KB" -gt 0 ]; then
        log "✅ Removed (plan estimate): ~$(fmt_kb "$actual")"
        [ "$A_KEPT_KB" -gt 0 ] && log "ℹ️  Kept (changed, in use or locked): ~$(fmt_kb "$A_KEPT_KB")"
        log "ℹ️  APFS free space delta (df):   +${diff} MB (may differ due to APFS snapshots/purgeable space)"
    elif [ "$A_REMOVED_KB" -gt 0 ]; then
        log "✅ Removed: ~$(fmt_kb "$A_REMOVED_KB")"
        log "ℹ️  APFS free space delta (df):   +${diff} MB (may differ due to APFS snapshots/purgeable space)"
    else
        log "✅ Freed: ${diff} MB (via df)"
    fi
    log "🧾 Cleaned: $CLEANED_COUNT | Partial: $WARN_COUNT | Failed: $FAIL_COUNT"
    log "⏱️  Runtime: $runtime seconds"
    log "=== COMPLETED [$(date "+%H:%M:%S")] ==="
    log "$LOG_SEP"

    if [ "$SHOW_NOTIFICATION" = true ]; then
        if [ "$APPLY_PLAN_KB" -gt 0 ]; then
            msg="Reclaimed ~$(fmt_kb "$actual") in $runtime seconds"
        elif [ "$A_REMOVED_KB" -gt 0 ]; then
            msg="Freed ~$(fmt_kb "$A_REMOVED_KB") in $runtime seconds"
        elif [ "$diff" -gt 0 ]; then
            msg="Freed $diff MB in $runtime seconds"
        else
            msg="System already clean! (Took $runtime seconds)"
        fi
        [ "$FAIL_COUNT" -gt 0 ] && msg="$msg, $FAIL_COUNT failed (see log)"
        fc_notify "fuck cleanmymac" "$msg" "Cleanup completed" "$LOG_FILE"
    fi
}

main() {
    parse_arguments "$@"
    load_config
    # Command-line flags win over the config file
    [ -n "$CLI_VERBOSE" ] && VERBOSE_MODE="$CLI_VERBOSE"
    [ -n "$CLI_NOTIFY" ] && SHOW_NOTIFICATION="$CLI_NOTIFY"
    [[ "$TEMP_FILE_AGE_DAYS" =~ ^[0-9]+$ ]] || TEMP_FILE_AGE_DAYS=2
    [[ "$LOG_RETENTION_DAYS" =~ ^[0-9]+$ ]] || LOG_RETENTION_DAYS=90
    [[ "$RECENT_WRITE_GUARD_MIN" =~ ^[0-9]+$ ]] || RECENT_WRITE_GUARD_MIN=15
    [[ "$PROJECT_ARTIFACT_AGE_DAYS" =~ ^[0-9]+$ ]] || PROJECT_ARTIFACT_AGE_DAYS=7
    [[ "$PROJECT_SCAN_DEPTH" =~ ^[1-9][0-9]*$ ]] || PROJECT_SCAN_DEPTH=6

    fc_acquire_lock cleaner || { [ $? -eq 2 ] && exit 1; exit 0; }
    build_excludes
    init_logging

    log "$LOG_SEP"
    case "$MODE" in
        scan) log "🔎 CLEANUP SCAN [$START_DATE] — nothing will be deleted" ;;
        plan) log "📝 CLEANUP PLAN [$START_DATE] — nothing will be deleted" ;;
        apply) log "▶️  APPLYING CLEANUP PLAN [$START_DATE]" ;;
        *) log "=== CLEANUP REPORT [$START_DATE] ===" ;;
    esac
    log "Config: ${CONFIG_SOURCE:-defaults (no cleaner.conf found)}"
    log "$LOG_SEP"

    local before
    case "$MODE" in
        scan)
            COLLECT_SIZES=true
            local tmp_plan
            tmp_plan=$(mktemp "$FC_STATE_DIR/scan.XXXXXX") || exit 1
            collect_plan "$tmp_plan"
            rm -f "$tmp_plan"
            print_scan_summary
            log "   To review exactly what will go: cleaner.sh --plan"
            report_local_snapshots
            ;;
        plan)
            COLLECT_SIZES=true
            local plan="${PLAN_ARG:-$DEFAULT_PLAN_FILE}"
            collect_plan "$plan" || exit 1
            print_scan_summary
            log ""
            log "📝 Plan saved: $plan"
            log "   Review it:  open -t \"$plan\""
            log "   Apply it:   cleaner.sh --apply${PLAN_ARG:+ \"$plan\"}"
            ;;
        apply)
            local plan="${PLAN_ARG:-$DEFAULT_PLAN_FILE}"
            check_plan_file "$plan" || exit 1
            before=$(fc_disk_free_mb)
            apply_plan "$plan"
            rotate_logs
            mv -f "$plan" "$plan.applied" 2>/dev/null || true
            finish_clean "${before:-0}"
            ;;
        *)
            local run_plan
            run_plan=$(mktemp "$FC_STATE_DIR/run.XXXXXX") || exit 1
            before=$(fc_disk_free_mb)
            collect_plan "$run_plan"
            if [ -n "$SKIPS" ] && [ "$VERBOSE_MODE" = true ]; then
                log "⏭  Skipped"
                log "${SKIPS%$'\n'}"
            fi
            apply_plan "$run_plan"
            rm -f "$run_plan"
            rotate_logs
            finish_clean "${before:-0}"
            ;;
    esac
    return 0
}

main "$@"
