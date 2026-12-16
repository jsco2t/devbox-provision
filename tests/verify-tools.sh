#!/usr/bin/env bash
# No downloads, sudo, or host installs: Cargo/rustup are temporary test doubles.
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export TOOLS_TEST_HOME="$test_dir/home"
export ANSIBLE_LOCAL_TEMP="$test_dir/ansible-local"
export ANSIBLE_REMOTE_TEMP="$test_dir/ansible-remote"
export ANSIBLE_ROLES_PATH="$repo_dir/roles"
export ANSIBLE_NOCOLOR=1
export TOOLS_TEST_LOG="$test_dir/cargo.log"
export TOOLS_TEST_RUSTUP_LOG="$test_dir/rustup.log"
mkdir -p "$TOOLS_TEST_HOME/.cargo/bin"

cat >"$TOOLS_TEST_HOME/.cargo/bin/cargo" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >> "$TOOLS_TEST_LOG"
if [ "${TOOLS_TEST_EXIT:-0}" -ne 0 ]; then
    exit "$TOOLS_TEST_EXIT"
fi
printf '#!/bin/sh\nexit 0\n' > "$TOOLS_TEST_HOME/.cargo/bin/zellij"
chmod +x "$TOOLS_TEST_HOME/.cargo/bin/zellij"
SH
cat >"$TOOLS_TEST_HOME/.cargo/bin/rustup" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >> "$TOOLS_TEST_RUSTUP_LOG"
SH
chmod +x "$TOOLS_TEST_HOME/.cargo/bin/cargo" "$TOOLS_TEST_HOME/.cargo/bin/rustup"

converge() {
    ansible-playbook -i 'localhost,' "$repo_dir/tests/tools.yml" \
        -e "upgrade=$1" >"$test_dir/converge.log" 2>&1 || {
            cat "$test_dir/converge.log"
            return 1
        }
}

expected_install=$(printf '%s\n' install --locked \
    --git https://github.com/jsco2t/zellij.git --tag jsco2t/v0.47.0-4 zellij \
    --no-default-features --features plugins_from_target,vendored_curl)
expected_upgrade=$(printf '%s\n' install --locked --force \
    --git https://github.com/jsco2t/zellij.git --tag jsco2t/v0.47.0-4 zellij \
    --no-default-features --features plugins_from_target,vendored_curl)
expected_helper=$(printf '%s\n' install --locked --force \
    --git https://github.com/jsco2t/zellij.git --tag jsco2t/v0.47.0-4 \
    --no-default-features \
    --features plugins_from_target,vendored_curl zellij)

# Fresh install: required flags, Rust refreshed, executable helper deployed.
converge false
test "$(cat "$TOOLS_TEST_LOG")" = "$expected_install"
test "$(cat "$TOOLS_TEST_RUSTUP_LOG")" = "$(printf '%s\n' update stable)"
test -x "$TOOLS_TEST_HOME/.cargo/bin/zellij"
test -x "$TOOLS_TEST_HOME/.local/bin/update-zellij"

# Steady state: no Cargo/rustup invocation and no Ansible changes.
: >"$TOOLS_TEST_LOG"
: >"$TOOLS_TEST_RUSTUP_LOG"
converge false
test ! -s "$TOOLS_TEST_LOG"
test ! -s "$TOOLS_TEST_RUSTUP_LOG"
grep -Eq 'changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' "$test_dir/converge.log"

# Upgrade: rebuild even though the Zellij binary already exists.
converge true
test "$(cat "$TOOLS_TEST_LOG")" = "$expected_upgrade"
: >"$TOOLS_TEST_LOG"
converge false
test ! -s "$TOOLS_TEST_LOG"
grep -Eq 'changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' "$test_dir/converge.log"

# The standalone helper finds Cargo without shell PATH setup, uses the exact
# requested command, and preserves Cargo's failure status.
helper_home="$test_dir/home with spaces"
mkdir -p "$helper_home/.cargo/bin"
cp "$TOOLS_TEST_HOME/.cargo/bin/cargo" "$helper_home/.cargo/bin/cargo"
HOME="$helper_home" PATH=/usr/bin:/bin "$TOOLS_TEST_HOME/.local/bin/update-zellij"
test "$(cat "$TOOLS_TEST_LOG")" = "$expected_helper"
status=0
HOME="$helper_home" PATH=/usr/bin:/bin TOOLS_TEST_EXIT=42 \
    "$TOOLS_TEST_HOME/.local/bin/update-zellij" || status=$?
test "$status" -eq 42

echo 'Tool checks passed: install flags, idempotency, upgrade, and update-zellij.'
