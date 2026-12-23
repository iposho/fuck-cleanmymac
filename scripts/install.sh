#!/bin/bash
set -euo pipefail

# ============================================================================
# fuck-cleanmymac Auto-Installation Script
# ============================================================================
# This script automates the installation of fuck-cleanmymac on macOS
#
# Features:
# - Clones or updates the repository
# - Creates necessary directories
# - Sets up configuration
# - Creates symlinks for easy access
# - Sets up cron jobs (optional)
# - Installs SwiftBar plugin (optional)
# - Installs optional dependencies
#
# Usage:
#   curl -sL https://raw.githubusercontent.com/iposho/fuck-cleanmymac/main/scripts/install.sh | bash
#   # OR
#   ./scripts/install.sh [OPTIONS]
#
# Options:
#   --skip-deps     Skip dependency installation
#   --skip-cron     Skip cron job setup
#   --skip-swiftbar Skip SwiftBar plugin installation
#   --no-pull       Do not update the repository (used by deploy.sh)
#   --uninstall     Remove installation
#   --help          Show this help message
# ============================================================================

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
REPO_URL="${FC_REPO_URL:-https://github.com/iposho/fuck-cleanmymac.git}"
INSTALL_DIR="$HOME/.scripts/fuck-cleanmymac"
CONFIG_DIR="$HOME/.config/fuck-cleanmymac"
LOG_DIR="$HOME/.scripts/logs"
BIN_DIR="$HOME/.scripts"
SWIFTBAR_PLUGIN="system-monitor.5s.py"
BACKUP_DIR="$BIN_DIR/backups/$(date +%Y%m%d_%H%M%S)"

# ============================================================================
# Helper Functions
# ============================================================================

print_header() {
    echo ""
    echo "════════════════════════════════════════════════════════════════"
    echo -e "  ${BLUE}$1${NC}"
    echo "════════════════════════════════════════════════════════════════"
}

print_success() {
    echo -e "  ${GREEN}✓${NC} $1"
}

print_warning() {
    echo -e "  ${YELLOW}⚠${NC} $1"
}

print_error() {
    echo -e "  ${RED}✗${NC} $1"
}

print_info() {
    echo -e "  ${BLUE}ℹ${NC} $1"
}

# Ask a y/N question. Reads from the terminal so it also works with `curl ... | bash`
# (stdin is the script itself there). Without a terminal the answer is "no".
ask_yes_no() {
    local prompt="$1"
    local reply=""
    if [[ "${FC_NONINTERACTIVE:-false}" == true ]]; then
        return 1
    fi
    if [[ -r /dev/tty ]] && { : < /dev/tty; } 2>/dev/null; then
        read -r -p "  $prompt (y/N): " reply < /dev/tty || reply=""
    else
        print_info "No terminal available — assuming 'no' for: $prompt"
    fi
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ----------------------------------------------------------------------------
# Ownership: never delete what we did not create
# ----------------------------------------------------------------------------

# A symlink created by a fuck-cleanmymac install (points into a fuck-cleanmymac checkout).
is_our_symlink() {
    local target
    [[ -L "$1" ]] || return 1
    target=$(readlink "$1")
    [[ "$target" == "$INSTALL_DIR/"* || "$target" == */fuck-cleanmymac/* ]]
}

# Move an existing file/folder out of the way instead of deleting it.
backup_path() {
    local path="$1"
    mkdir -p "$BACKUP_DIR"
    local dest="$BACKUP_DIR/$(basename "$path")"
    [[ -e "$dest" || -L "$dest" ]] && dest="$dest.$$"
    mv "$path" "$dest"
    print_warning "Existing $path moved to $dest"
}

# Our old symlink → replaced; anything else (regular file, folder, foreign link) → backed up.
place_symlink() {
    local src="$1" dst="$2"
    if is_our_symlink "$dst"; then
        rm -f "$dst"
    elif [[ -e "$dst" || -L "$dst" ]]; then
        backup_path "$dst"
    fi
    ln -s "$src" "$dst"
}

# Check if running on macOS
check_macos() {
    if [[ "$(uname)" != "Darwin" ]]; then
        print_error "This script is designed for macOS only"
        exit 1
    fi
    print_success "Running on macOS $(sw_vers -productVersion)"
}

# Check for required commands
check_dependencies() {
    print_header "Checking Dependencies"

    local missing_deps=()

    # Check for required commands
    for cmd in git bash curl; do
        if command -v "$cmd" &> /dev/null; then
            print_success "$cmd installed"
        else
            missing_deps+=("$cmd")
            print_error "$cmd not found"
        fi
    done

    if [[ ${#missing_deps[@]} -gt 0 ]]; then
        print_warning "Missing dependencies: ${missing_deps[*]}"
        print_info "Installing missing dependencies with Homebrew..."
        if command -v brew &> /dev/null; then
            brew install "${missing_deps[@]}" 2>/dev/null || true
        else
            print_error "Homebrew not found. Please install Homebrew first:"
            print_info "/bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
            exit 1
        fi
    fi
}

# ============================================================================
# Installation Functions
# ============================================================================

# Create necessary directories
create_directories() {
    print_header "Creating Directories"

    mkdir -p "$LOG_DIR"
    print_success "Created log directory: $LOG_DIR"

    mkdir -p "$CONFIG_DIR"
    print_success "Created config directory: $CONFIG_DIR"

    mkdir -p "$BIN_DIR"
    print_success "Created bin directory: $BIN_DIR"
}

# Clone or update repository
install_repository() {
    print_header "Installing Repository"

    if [[ -d "$INSTALL_DIR/.git" ]]; then
        # chmod +x by older installers must not count as a local change that blocks updates.
        git -C "$INSTALL_DIR" config core.fileMode false
        if [[ "$NO_PULL" == true ]]; then
            print_info "Skipping repository update (--no-pull)"
        else
            print_info "Repository already exists. Updating..."
            local before after
            before=$(git -C "$INSTALL_DIR" rev-parse --short HEAD 2>/dev/null || echo "?")
            if git -C "$INSTALL_DIR" pull --ff-only origin main; then
                after=$(git -C "$INSTALL_DIR" rev-parse --short HEAD 2>/dev/null || echo "?")
                if [[ "$before" == "$after" ]]; then
                    print_success "Already up to date ($after)"
                else
                    print_success "Repository updated ($before → $after)"
                fi
            else
                print_warning "Could not update $INSTALL_DIR (local changes or no network). Keeping $before."
                print_info "To reset it: git -C \"$INSTALL_DIR\" reset --hard origin/main"
            fi
        fi
    else
        print_info "Cloning repository to $INSTALL_DIR..."
        git clone "$REPO_URL" "$INSTALL_DIR"
        git -C "$INSTALL_DIR" config core.fileMode false
        print_success "Repository cloned"
    fi

    # Git already stores the executable bit; this only repairs copies that lost it.
    local f
    for f in "$INSTALL_DIR"/{cleaner,health,update,doctor,lib}.sh "$INSTALL_DIR"/scripts/*.sh "$INSTALL_DIR"/swiftbar/*.py; do
        [[ -f "$f" ]] && chmod +x "$f"
    done
    print_success "Scripts are executable"
}

# Create symlinks
create_symlinks() {
    print_header "Creating Symlinks"

    # Create symlinks in BIN_DIR
    for script in cleaner health update doctor; do
        local src="$INSTALL_DIR/${script}.sh"
        local dst="$BIN_DIR/${script}.sh"

        if [[ -f "$src" ]]; then
            place_symlink "$src" "$dst"
            print_success "Created symlink: $dst"
        fi
    done

    # Add BIN_DIR to PATH in shell config
    add_to_path
}

# Add BIN_DIR to PATH
add_to_path() {
    print_info "Adding scripts to PATH..."

    local shell_configs=("$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile")
    local path_line='export PATH="$HOME/.scripts:$PATH"'

    # A fresh Mac has no shell config at all: zsh is the default shell, so start its file.
    if [[ ! -f "$HOME/.zshrc" && ! -f "$HOME/.bashrc" && ! -f "$HOME/.bash_profile" ]]; then
        : > "$HOME/.zshrc"
    fi

    for config in "${shell_configs[@]}"; do
        if [[ -f "$config" ]]; then
            if grep -qF "$BIN_DIR" "$config" 2>/dev/null || grep -qF '$HOME/.scripts' "$config" 2>/dev/null; then
                print_info "PATH already configured in $config"
            else
                echo "" >> "$config"
                echo "# fuck-cleanmymac" >> "$config"
                echo "$path_line" >> "$config"
                print_success "Added to $config"
            fi
        fi
    done
}

# Copy configuration file
setup_config() {
    print_header "Setting Up Configuration"

    local config_src="$INSTALL_DIR/cleaner.conf"
    local config_dst="$CONFIG_DIR/cleaner.conf"

    if [[ -f "$config_src" ]]; then
        if [[ ! -f "$config_dst" ]]; then
            cp "$config_src" "$config_dst"
            print_success "Configuration file created at $config_dst"
            print_info "You can customize it to fit your needs"
        else
            print_info "Configuration already exists at $config_dst"
        fi
    fi
}

# Install optional dependencies
install_optional_deps() {
    print_header "Installing Optional Dependencies"

    if ! command -v brew &> /dev/null; then
        print_warning "Homebrew not found. Skipping optional dependencies."
        return
    fi

    print_info "Checking for optional tools..."

    # smartmontools for SSD health monitoring
    if ! command -v smartctl &> /dev/null; then
        print_info "Installing smartmontools (SSD monitoring)..."
        brew install smartmontools 2>/dev/null || print_warning "Failed to install smartmontools"
    else
        print_success "smartmontools already installed"
    fi

    # osx-cpu-temp for temperature monitoring
    if ! command -v osx-cpu-temp &> /dev/null; then
        print_info "Installing osx-cpu-temp (temperature monitoring)..."
        brew install osx-cpu-temp 2>/dev/null || print_warning "Failed to install osx-cpu-temp"
    else
        print_success "osx-cpu-temp already installed"
    fi

    # mas for App Store updates
    if ! command -v mas &> /dev/null; then
        print_info "Installing mas (App Store CLI)..."
        brew install mas 2>/dev/null || print_warning "Failed to install mas"
    else
        print_success "mas already installed"
    fi

    print_success "Optional dependencies checked"
}

# SwiftBar plugin folder: respect a folder the user already configured.
swiftbar_plugin_dir() {
    local dir="${SWIFTBAR_PLUGIN_DIR:-}"
    [[ -z "$dir" ]] && dir=$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)
    dir="${dir/#\~/$HOME}"
    if [[ -z "$dir" ]]; then
        dir="$HOME/Library/Application Support/SwiftBar/Plugins"
    fi
    printf '%s' "$dir"
}

# True when SwiftBar is pointed straight at a checkout's swiftbar/ folder (development setup,
# see swiftbar/README.md): the plugin files there are the real ones, not copies to clean up.
plugin_dir_is_checkout() {
    local dir
    dir=$(cd -P "$1" 2>/dev/null && pwd -P) || return 1
    [[ -f "$dir/.swiftbarignore" ]] || [[ -f "$dir/../cleaner.sh" && -f "$dir/../lib.sh" ]]
}

# Remove copies left by older installers (plain files, per-plugin folders, the helper script
# that SwiftBar would otherwise run as a separate plugin).
remove_legacy_swiftbar_files() {
    local swiftbar_dir="$1"
    local name
    plugin_dir_is_checkout "$swiftbar_dir" && return 0
    for name in "$SWIFTBAR_PLUGIN" "keyboard-lock.py"; do
        if is_our_symlink "$swiftbar_dir/$name"; then
            rm -f "$swiftbar_dir/$name"
        elif [[ -e "$swiftbar_dir/$name" || -L "$swiftbar_dir/$name" ]]; then
            # Old copies (files or per-plugin folders) leave the plugin folder so SwiftBar stops running them.
            backup_path "$swiftbar_dir/$name"
        fi
    done
    # Our README copied by old versions (SwiftBar tried to run it); leave any other README alone.
    if [[ -f "$swiftbar_dir/README.md" ]] && head -1 "$swiftbar_dir/README.md" | grep -q "SwiftBar Plugin"; then
        rm -f "$swiftbar_dir/README.md"
    fi
}

# The plugin runs with `/usr/bin/env python3` and needs Python 3.9+ with ctypes.
check_swiftbar_python() {
    local plugin_src="$1" py version
    py=$(command -v python3 || true)
    if [[ -z "$py" ]]; then
        print_error "python3 not found — the SwiftBar plugin needs Python 3.9+"
        print_info "Install it with: xcode-select --install  (or: brew install python)"
        return 1
    fi
    if ! version=$("$py" -c 'import sys, ctypes; assert sys.version_info >= (3, 9); print("%d.%d" % sys.version_info[:2])' 2>/dev/null); then
        print_error "$py is not a usable Python 3.9+ — SwiftBar plugin skipped"
        print_info "Install Python with: xcode-select --install  (or: brew install python)"
        return 1
    fi
    print_success "Python $version ($py)"

    chmod +x "$plugin_src" "$INSTALL_DIR/swiftbar/keyboard-lock.py" 2>/dev/null || true
    # Smoke test: the plugin must print its menu bar line without errors.
    local out
    if ! out=$("$py" "$plugin_src" 2>&1) || [[ -z "$out" ]]; then
        print_error "SwiftBar plugin failed its test run:"
        printf '%s\n' "$out" | tail -5 | sed 's/^/      /'
        return 1
    fi
    print_success "Plugin test run OK: $(printf '%s' "$out" | head -1 | sed 's/ |.*//')"
}

# Install SwiftBar plugin (symlink → updates with the repository)
install_swiftbar() {
    print_header "Setting Up SwiftBar Plugin"

    local plugin_src="$INSTALL_DIR/swiftbar/$SWIFTBAR_PLUGIN"

    if [[ ! -d "/Applications/SwiftBar.app" && ! -d "$HOME/Applications/SwiftBar.app" ]] && ! command -v swiftbar &> /dev/null; then
        print_warning "SwiftBar not found. Skipping plugin installation."
        print_info "Install SwiftBar: brew install --cask swiftbar (or https://swiftbar.app)"
        return
    fi
    if [[ ! -f "$plugin_src" ]]; then
        print_error "Plugin source not found: $plugin_src"
        return
    fi

    # Not fatal: the rest of the install (cron, summary) still has to run.
    check_swiftbar_python "$plugin_src" || return 0

    local swiftbar_dir
    swiftbar_dir=$(swiftbar_plugin_dir)
    mkdir -p "$swiftbar_dir"
    if plugin_dir_is_checkout "$swiftbar_dir"; then
        print_info "SwiftBar runs the plugin straight from $swiftbar_dir — nothing to link"
        return 0
    fi
    remove_legacy_swiftbar_files "$swiftbar_dir"
    ln -s "$plugin_src" "$swiftbar_dir/$SWIFTBAR_PLUGIN"

    if [[ -z "${SWIFTBAR_PLUGIN_DIR:-}" && -z "$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)" ]]; then
        defaults write com.ameba.SwiftBar PluginDirectory "$swiftbar_dir" 2>/dev/null || true
    fi

    # Ask a running SwiftBar to pick up the change
    open -g "swiftbar://refreshallplugins" 2>/dev/null || true

    print_success "SwiftBar plugin linked: $swiftbar_dir/$SWIFTBAR_PLUGIN → $plugin_src"
    print_info "Keyboard Cleaning Mode needs SwiftBar in System Settings → Privacy & Security → Accessibility"
}

# Setup cron job
setup_cron() {
    print_header "Setting Up Cron Job (Optional)"

    echo ""
    if ask_yes_no "Do you want to set up automatic weekly cleanup?"; then
        local cron_entry="0 2 * * 0 $BIN_DIR/cleaner.sh --no-notify >> $LOG_DIR/cron.log 2>&1"

        # Check if cron entry already exists
        # Only an active line that runs our cleaner counts (not db-cleaner.sh or a comment).
        if crontab -l 2>/dev/null | grep -vE '^[[:space:]]*#' \
            | grep -qE '(\.scripts|fuck-cleanmymac)/[^[:space:]]*cleaner\.sh'; then
            print_warning "Cron job already exists"
        else
            (crontab -l 2>/dev/null || true; echo "$cron_entry") | crontab -
            print_success "Cron job created (weekly at 2:00 AM)"
            print_info "Edit with: crontab -e"
        fi
    else
        print_info "Cron job skipped"
    fi
}

# ============================================================================
# Uninstallation
# ============================================================================

uninstall() {
    print_header "Uninstalling fuck-cleanmymac"

    # Remove symlinks
    for script in cleaner health update doctor; do
        if is_our_symlink "$BIN_DIR/${script}.sh"; then
            rm -f "$BIN_DIR/${script}.sh"
            print_info "Removed symlink: $BIN_DIR/${script}.sh"
        elif [[ -e "$BIN_DIR/${script}.sh" ]]; then
            print_warning "Kept $BIN_DIR/${script}.sh — not a symlink created by the installer"
        fi
    done

    # Remove the PATH lines the installer added (the marker comment and the export below it)
    local config tmp
    for config in "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"; do
        [[ -f "$config" ]] && grep -qxF '# fuck-cleanmymac' "$config" || continue
        tmp=$(mktemp "${TMPDIR:-/tmp}/fcm-rc.XXXXXX") || continue
        if awk 'marker && $0 == "export PATH=\"$HOME/.scripts:$PATH\"" { marker = 0; next }
                marker { print "# fuck-cleanmymac"; marker = 0 }
                $0 == "# fuck-cleanmymac" { marker = 1; next }
                { print }
                END { if (marker) print "# fuck-cleanmymac" }' "$config" > "$tmp" && cat "$tmp" > "$config"; then
            print_info "Removed the PATH line from $config"
        fi
        rm -f "$tmp"
    done

    # Remove cron jobs that call our scripts (cleaner/update/health)
    local current_cron
    current_cron=$(crontab -l 2>/dev/null || true)
    if printf '%s\n' "$current_cron" | grep -qE '(cleaner|update|health)\.sh'; then
        # Lines may spell the folder as an absolute path, ~/.scripts or \$HOME/.scripts.
        printf '%s\n' "$current_cron" \
            | grep -vE "($BIN_DIR|~/\.scripts|\\\$HOME/\.scripts|\\\$\{HOME\}/\.scripts)/(cleaner|update|health)\.sh|fuck-cleanmymac/(cleaner|update|health)\.sh" \
            | crontab - 2>/dev/null || true
        print_info "Removed cron jobs"
    fi

    # Stop keyboard cleaning mode if it is active, then remove the SwiftBar plugin
    if [[ -x "$INSTALL_DIR/swiftbar/keyboard-lock.py" ]]; then
        "$INSTALL_DIR/swiftbar/keyboard-lock.py" unlock >/dev/null 2>&1 || true
    fi
    remove_legacy_swiftbar_files "$(swiftbar_plugin_dir)"
    print_info "Removed SwiftBar plugin"

    # Ask about removing data
    echo ""
    if ask_yes_no "Do you want to remove logs, configuration and the installed copy?"; then
        # ~/.scripts/logs may hold logs of your other scripts: remove only ours.
        rm -f "$LOG_DIR"/cleaner_*.log* "$LOG_DIR"/update.log* "$LOG_DIR"/health.log* "$LOG_DIR"/cron.log* 2>/dev/null || true
        rmdir "$LOG_DIR" 2>/dev/null || true
        rm -rf "$CONFIG_DIR" "$INSTALL_DIR" "$HOME/.cache/fuck-cleanmymac"
        print_success "Removed all data"
    else
        print_info "Kept logs and configuration"
    fi

    print_success "Uninstallation complete!"
}

# ============================================================================
# Main
# ============================================================================

show_help() {
    cat << EOF
fuck-cleanmymac Auto-Installation Script
=========================================

Usage: $0 [OPTIONS]

Options:
  --skip-deps      Skip dependency installation
  --skip-cron      Skip cron job setup
  --skip-swiftbar  Skip SwiftBar plugin installation
  --no-pull        Do not update the installed repository
  --uninstall      Remove installation
  --help           Show this help message

Examples:
  # Interactive installation (recommended)
  $0

  # Non-interactive with defaults
  $0 --skip-deps --skip-cron --skip-swiftbar

  # Uninstall
  $0 --uninstall

Quick Install:
  curl -sL https://raw.githubusercontent.com/iposho/fuck-cleanmymac/main/scripts/install.sh | bash

EOF
}

NO_PULL=false

main() {
    # Parse arguments
    local skip_deps=false
    local skip_cron=false
    local skip_swiftbar=false
    local do_uninstall=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --skip-deps)
                skip_deps=true
                shift
                ;;
            --skip-cron)
                skip_cron=true
                shift
                ;;
            --skip-swiftbar)
                skip_swiftbar=true
                shift
                ;;
            --no-pull)
                NO_PULL=true
                shift
                ;;
            --uninstall)
                do_uninstall=true
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                print_error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    # Handle uninstall
    if [[ "$do_uninstall" == true ]]; then
        uninstall
        exit 0
    fi

    local version="unknown"
    local version_file=""
    # Prefer VERSION next to this script's repo root, then installed copy
    local script_root
    script_root="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." 2>/dev/null && pwd || true)"
    if [[ -n "$script_root" && -f "$script_root/VERSION" ]]; then
        version_file="$script_root/VERSION"
    elif [[ -f "$INSTALL_DIR/VERSION" ]]; then
        version_file="$INSTALL_DIR/VERSION"
    fi
    if [[ -n "$version_file" ]]; then
        version=$(tr -d '[:space:]' < "$version_file")
    fi

    # Print welcome
    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║           fuck-cleanmymac Installation Script               ║"
    printf "║                  Version %-6s                             ║\n" "$version"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""

    # Run installation steps
    check_macos
    check_dependencies
    create_directories
    install_repository
    create_symlinks
    setup_config

    if [[ "$skip_deps" == false ]]; then
        install_optional_deps
    fi

    if [[ "$skip_swiftbar" == false ]]; then
        install_swiftbar
    fi

    if [[ "$skip_cron" == false ]]; then
        setup_cron
    fi

    # Print summary
    print_header "Installation Complete!"

    echo ""
    echo "  Usage:"
    echo "    ~/.scripts/cleaner.sh        # Run cleanup"
    echo "    ~/.scripts/cleaner.sh --scan # Preview: sizes, paths, reasons"
    echo "    ~/.scripts/health.sh         # System health"
    echo "    ~/.scripts/update.sh         # Check updates"
    echo "    ~/.scripts/doctor.sh         # Check the setup"
    echo ""
    echo "  Or add to PATH and run from anywhere:"
    echo "    cleaner.sh --help  (--scan, --plan, --apply)"
    echo "    health.sh"
    echo "    update.sh"
    echo ""
    echo "  Configuration:"
    echo "    $CONFIG_DIR/cleaner.conf"
    echo ""
    echo "  Logs:"
    echo "    $LOG_DIR/"
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
}

# Run main function
main "$@"
