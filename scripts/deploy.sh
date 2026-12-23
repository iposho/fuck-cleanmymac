#!/bin/bash
# Deploy the local repository to the installed copy at ~/.scripts/fuck-cleanmymac
# Usage: ./deploy.sh [--push] [--force]
#   (default) deploy the local `main` branch as committed — no network needed
#   --push    push to GitHub first, then deploy
#   --force   deploy even when the installed copy has local changes or commits (they are lost)
#
# Uncommitted changes are NOT deployed: commit them first.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_DIR="$HOME/.scripts/fuck-cleanmymac"
BRANCH="main"

PUSH=false
FORCE=false
for arg in "$@"; do
    case "$arg" in
        --push) PUSH=true ;;
        --force) FORCE=true ;;
        -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "❌ Unknown option: $arg (see --help)"; exit 1 ;;
    esac
done

if [ ! -d "$INSTALL_DIR/.git" ]; then
    echo "❌ Installed repo not found at $INSTALL_DIR — run scripts/install.sh first"
    exit 1
fi

if [ "$(cd -P "$REPO_DIR" && pwd -P)" = "$(cd -P "$INSTALL_DIR" && pwd -P)" ]; then
    echo "❌ This is the installed copy itself — run deploy.sh from your working checkout"
    exit 1
fi

if [ -n "$(git -C "$REPO_DIR" status --porcelain --untracked-files=no)" ]; then
    echo "⚠️  $REPO_DIR has uncommitted changes; they will not be deployed."
fi

if [ "$PUSH" = true ]; then
    echo "📤 Pushing to GitHub..."
    git -C "$REPO_DIR" push origin "$BRANCH"
fi

echo "📥 Updating installed copy from $REPO_DIR ($BRANCH)..."
git -C "$INSTALL_DIR" fetch --quiet "$REPO_DIR" "$BRANCH"
# reset --hard throws away whatever the installed copy has on top of the deployed commit.
if [ "$FORCE" != true ]; then
    if [ -n "$(git -C "$INSTALL_DIR" status --porcelain --untracked-files=no)" ]; then
        echo "❌ $INSTALL_DIR has uncommitted changes that a deploy would discard:"
        git -C "$INSTALL_DIR" status --short --untracked-files=no | sed 's/^/     /'
        echo "   Commit or revert them there, or re-run with --force"
        exit 1
    fi
    if ! git -C "$INSTALL_DIR" merge-base --is-ancestor HEAD FETCH_HEAD; then
        echo "❌ $INSTALL_DIR has commits that $BRANCH here does not contain; a deploy would drop them."
        echo "   Bring them over first, or re-run with --force"
        exit 1
    fi
fi
git -C "$INSTALL_DIR" reset --hard --quiet FETCH_HEAD
echo "   Installed: $(git -C "$INSTALL_DIR" log --oneline -1)"

# Re-create symlinks and the SwiftBar plugin link without touching the repo again.
"$INSTALL_DIR/scripts/install.sh" --no-pull --skip-deps --skip-cron

echo ""
echo "🎉 Done!"
