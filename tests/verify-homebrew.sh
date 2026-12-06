#!/usr/bin/env bash
# Run the real Homebrew role against a stub: no host installs or downloads.
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export ANSIBLE_LOCAL_TEMP="$test_dir/local"
export ANSIBLE_REMOTE_TEMP="$test_dir/remote"
export ANSIBLE_ROLES_PATH="$repo_dir/roles"
export ANSIBLE_NOCOLOR=1
export BREW_TEST_PREFIX="$test_dir/brew"
export BREW_TEST_STATE="$test_dir/state"
mkdir -p "$BREW_TEST_PREFIX/bin" "$BREW_TEST_STATE"
cat > "$BREW_TEST_PREFIX/bin/brew" <<'SH'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$BREW_TEST_STATE/commands"
case "$*" in
    --version) echo 'Homebrew 7.0.19' ;;
    'list --formula') printf '%s\n' "$BREW_TEST_FORMULAE" ;;
    'trust --tap https://github.com/chmouel/lazyworktree')
        if [ -f "$BREW_TEST_STATE/trusted" ]; then
            echo 'Already trusted tap: https://github.com/chmouel/lazyworktree'
        else
            touch "$BREW_TEST_STATE/trusted"
            echo 'Trusted tap: https://github.com/chmouel/lazyworktree'
        fi ;;
    'tap chmouel/lazyworktree https://github.com/chmouel/lazyworktree')
        test -f "$BREW_TEST_STATE/trusted"
        if [ ! -f "$BREW_TEST_STATE/tapped" ]; then
            touch "$BREW_TEST_STATE/tapped"
            echo 'Tapped 1 cask.' >&2
        fi ;;
    'list --cask') cat "$BREW_TEST_STATE/casks" ;;
    'install --cask '* | 'upgrade --cask '*)
        if [ "$3" = lazyworktree ]; then
            test -f "$BREW_TEST_STATE/trusted"
            test -f "$BREW_TEST_STATE/tapped"
        fi
        if ! grep -qxF "$3" "$BREW_TEST_STATE/casks"; then
            printf '%s\n' "$3" >> "$BREW_TEST_STATE/casks"
        fi ;;
    update | 'outdated --formula') : ;;
    'outdated --cask') printf '%s\n' lazyworktree unrelated-app ;;
    *) echo "Unexpected brew command: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$BREW_TEST_PREFIX/bin/brew"

converge() {
    ansible-playbook -i 'localhost,' "$repo_dir/tests/homebrew.yml" \
        -e "brew_prefix=$BREW_TEST_PREFIX" -e "test_system=$1" \
        -e "upgrade=$2" > "$test_dir/result.log" 2>&1 || {
        cat "$test_dir/result.log"
        return 1
    }
}

for system in Linux Darwin; do
    # Fresh installation must trust/tap before installing the upstream cask.
    rm -f "$BREW_TEST_STATE/trusted" "$BREW_TEST_STATE/tapped"
    : > "$BREW_TEST_STATE/casks"
    : > "$BREW_TEST_STATE/commands"
    converge "$system" false
    grep -qxF lazyworktree "$BREW_TEST_STATE/casks" || {
        echo "LazyWorktree was not installed on $system" >&2
        exit 1
    }
    test -f "$BREW_TEST_STATE/tapped"
    if [ "$system" = Linux ]; then
        test "$(cat "$BREW_TEST_STATE/casks")" = lazyworktree
    else
        grep -qxF kitty "$BREW_TEST_STATE/casks"
        grep -qxF font-jetbrains-mono-nerd-font "$BREW_TEST_STATE/casks"
    fi

    # Existing casks are skipped, and tap/trust setup reports no changes.
    : > "$BREW_TEST_STATE/commands"
    converge "$system" false
    grep -Eq 'changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' "$test_dir/result.log"
    if grep -Eq '^(install|upgrade|update|outdated)( |$)' "$BREW_TEST_STATE/commands"; then
        echo 'Default converge attempted install/upgrade work' >&2
        exit 1
    fi

    # Upgrade only the requested outdated cask; ignore unrelated casks.
    : > "$BREW_TEST_STATE/commands"
    converge "$system" true
    grep -qxF 'upgrade --cask lazyworktree' "$BREW_TEST_STATE/commands"
    if grep -qxF 'upgrade --cask unrelated-app' "$BREW_TEST_STATE/commands"; then
        exit 1
    fi

    # Upgrade also installs a missing cask.
    : > "$BREW_TEST_STATE/casks"
    converge "$system" true
    grep -qxF lazyworktree "$BREW_TEST_STATE/casks"
done
echo 'Homebrew checks passed on Linux and macOS: tap, trust, install, idempotency, upgrade.'
