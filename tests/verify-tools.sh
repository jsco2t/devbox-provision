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
printf '#!/bin/sh\nexit 0\n' > "$TOOLS_TEST_HOME/.cargo/bin/tessera"
chmod +x "$TOOLS_TEST_HOME/.cargo/bin/tessera"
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
    --git https://github.com/jsco2t/tessera.git --tag v0.3.8 tessera)
expected_upgrade=$(printf '%s\n' install --locked --force \
    --git https://github.com/jsco2t/tessera.git --tag v0.3.8 tessera)

# A machine with Zellij installed still needs Tessera.
legacy_helper="$TOOLS_TEST_HOME/.local/bin/update-zellij"
mkdir -p "$TOOLS_TEST_HOME/.local/bin"
printf '#!/bin/sh\necho legacy-zellij\n' > "$TOOLS_TEST_HOME/.cargo/bin/zellij"
printf '#!/bin/sh\nexit 99\n' > "$legacy_helper"
chmod +x "$TOOLS_TEST_HOME/.cargo/bin/zellij" "$legacy_helper"
converge false
test "$(cat "$TOOLS_TEST_LOG")" = "$expected_install"
test "$(cat "$TOOLS_TEST_RUSTUP_LOG")" = "$(printf '%s\n' update stable)"
test -x "$TOOLS_TEST_HOME/.cargo/bin/tessera"
test -x "$TOOLS_TEST_HOME/.local/bin/update-tessera"
[[ ! -e "$legacy_helper" && ! -L "$legacy_helper" ]]
test "$("$TOOLS_TEST_HOME/.cargo/bin/zellij")" = legacy-zellij

# Steady state: no Cargo/rustup invocation and no Ansible changes.
: >"$TOOLS_TEST_LOG"
: >"$TOOLS_TEST_RUSTUP_LOG"
converge false
test ! -s "$TOOLS_TEST_LOG"
test ! -s "$TOOLS_TEST_RUSTUP_LOG"
grep -Eq 'changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' "$test_dir/converge.log"

# Upgrade: rebuild the installed Tessera binary.
converge true
test "$(cat "$TOOLS_TEST_LOG")" = "$expected_upgrade"
[[ ! -e "$legacy_helper" && ! -L "$legacy_helper" ]]
: >"$TOOLS_TEST_LOG"
converge false
test ! -s "$TOOLS_TEST_LOG"
grep -Eq 'changed=0[[:space:]]+unreachable=0[[:space:]]+failed=0' "$test_dir/converge.log"

# The standalone helper finds Cargo without shell PATH setup, uses the exact
# requested command, and preserves Cargo's failure status.
helper_home="$test_dir/home with spaces"
mkdir -p "$helper_home/.cargo/bin"
cp "$TOOLS_TEST_HOME/.cargo/bin/cargo" "$helper_home/.cargo/bin/cargo"
: >"$TOOLS_TEST_LOG"
HOME="$helper_home" PATH=/usr/bin:/bin "$TOOLS_TEST_HOME/.local/bin/update-tessera"
test "$(cat "$TOOLS_TEST_LOG")" = "$expected_upgrade"
status=0
HOME="$helper_home" PATH=/usr/bin:/bin TOOLS_TEST_EXIT=42 \
    "$TOOLS_TEST_HOME/.local/bin/update-tessera" || status=$?
test "$status" -eq 42

echo 'Tool checks passed: Tessera install, upgrade, idempotency, and update helper migration.'
