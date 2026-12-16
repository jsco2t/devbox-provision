# AI Coding Agents Guidance

This file provides guidance to AI Agents (Claude, Codex, Pi.dev, OpenCode...etc) when working with code in this repository.

## What this is

An Ansible project that provisions a development machine (ephemeral VM or real
box) idempotently. It installs **tools only**; user **config** is owned by the
peer `jsco2t/dotfiles` bare-repo workflow, which the final role reproduces.
Re-running any entry point is an **upgrade**, not just a no-op converge —
several tasks are intentionally always-changed (see Idempotency below).

There is no application code here: the "code" is Ansible YAML plus
`bootstrap.sh`. Linux (Debian + RedHat families) and macOS, arm64 + x86_64.

## Commands

```bash
# Steady-state dev loop: converge against the local checkout (fast; installs
# only what's missing). This is the primary command.
./update-env.sh

# Bump every tool to its latest version (slow path).
./update-env.sh --upgrade

# Dry run.
./update-env.sh --check        # == ansible-playbook ... --check --diff

# Run the playbook directly (what update-env.sh ends up invoking):
ansible-playbook -i 'localhost,' -c local local.yml -e upgrade=false

# Run a single task onward (no tags defined; use --start-at-task):
ansible-playbook -i 'localhost,' -c local local.yml -e upgrade=false \
  --start-at-task="Install Go tools (skip if already built; --upgrade re-fetches @latest)"

# Fresh-machine remote path: ensures git, clones the repo (prompts for location,
# default <cwd>/devbox-provision), then runs update-env.sh.
curl -fsSL https://raw.githubusercontent.com/jsco2t/devbox-provision/main/bootstrap.sh | bash
```

There is no unit-test framework. **CI (`.github/workflows/ci.yml`) is the test**:
in a `debian:trixie` container (unprivileged `dev` user, passwordless sudo) it
runs `update-env.sh` three times — **setup** (default converge), **`--upgrade`**
(bump path), then **default again asserting `changed=0`** (idempotency). Validate
non-trivial changes by reasoning about that flow or replicating it in a Debian
container. Each step passes `GITHUB_TOKEN` to the `dev` user with
`sudo --preserve-env=GITHUB_TOKEN`, so the `git_credential_manager` role's
`--upgrade` API call is not rate-limited.

The one role-level test is `roles/git_credential_manager/tests/verify.sh`
(`bash roles/git_credential_manager/tests/verify.sh`). CI does not run it. It
converges only that role twice in default mode and asserts the install layout,
`changed=0` with no HTTP(S) request on the second run, and an unchanged
`~/.gitconfig`. It **modifies the host**: it first deletes the
`~/.local/bin/git-credential-manager` symlink and `~/.local/share/gcm-core`, and
on Linux it needs sudo for the ICU install.

**CI gap to be aware of:** CI runs `update-env.sh` directly against the checkout,
so it does **not** cover `bootstrap.sh` itself — the git-install, the
clone-location prompt, and the `curl | bash` stdin/`BASH_SOURCE` handling are
exercised only on a real fresh box. Test those by piping the raw script to `bash`.
Note the deployment coupling: the remote one-liner fetches `bootstrap.sh` from
`main`, which then execs `update-env.sh` **from the clone** — so changes to the
converge flow must be committed/pushed to `main` before a remote test reflects
them.

**Platforms CI does not test:** CI is Debian-only. EL9, EL10 and macOS paths
(dnf packages, `libicu`, the macOS `tar` extract in `git_credential_manager`)
are written for and reasoned against those platforms but never run in CI.
Verify changes to them on a real host.

## Architecture

`bootstrap.sh` (git + clone) → `update-env.sh` (installs Ansible + collection,
detects sudo, writes the `~/update-env.sh` wrapper) → `ansible-playbook` runs
`local.yml` against `localhost` with `connection: local`. `local.yml` runs nine
roles **in a fixed order that encodes a dependency chain**:

1. **common** — env summary; ensure git (apt/dnf) / Xcode CLT (macOS)
2. **native_packages** — low-level utils from apt/dnf (no-op on macOS)
3. **homebrew** — install brew (Linux + macOS), then fast-moving tools **and the
   `node`/`uv` toolchains**
4. **golang** — Go via Homebrew
5. **rust** — Rust via rustup + the `rust-analyzer` component
6. **oom_edit** — clone the source, run `make build-release`, and link the
   release binary from `~/.local/bin`
7. **lang_tools** — Helix LSPs/formatters/linters via `go`/`cargo`/`npm`/`uv`
8. **git_credential_manager** — install Git Credential Manager (GCM) from its
   GitHub release tarball into user space; never configures it
9. **dotfiles** — reproduce the bare-repo `dot` workflow

The order matters: `oom_edit` needs cargo/rustup (from `rust`), while
`lang_tools` needs go/node/uv (from `homebrew`) and cargo/rustup (from `rust`)
to exist first. `git_credential_manager` needs nothing from `homebrew`,
`golang`, `rust`, or `lang_tools`; on Debian it relies only on the apt cache
that `common` and `native_packages` refresh, because it looks up the ICU package
name with `apt-cache`. It runs before `dotfiles` so the GCM binary exists when
dotfiles applies the credential-helper config. The dotfiles role stays last
because it owns user configuration, including Yazi's opener rules and the git
credential helpers. Do not reorder roles without accounting for these
dependencies.

### Two things every contributor must internalize

**1. The privilege split.** `local.yml` sets `become: false` at the play level
on purpose. Native package roles opt into `become: true` **per task**; Homebrew,
language installers, and dotfiles must run as the **invoking user** (Homebrew
refuses to run as root; go/cargo/npm/uv install into `$HOME`). In
`git_credential_manager`, only the two ICU package tasks escalate; download,
extract, link, and prune run as the invoking user. When adding tasks,
add `become: true` only to things that genuinely need root, never a blanket
escalation.

Because those tasks escalate via sudo, `update-env.sh` must satisfy sudo before
invoking Ansible. `detect_become_args()` probes this and passes
`--ask-become-pass` to ansible-playbook when sudo needs a password
(both passwordless-NOPASSWD and password-prompt hosts are supported; the latter
needs a TTY, which `curl | bash` has over SSH). The probe runs `sudo -k` first
so it reads the sudo *policy*, not a cached credential left by an earlier sudo in
the script. Override with `PROVISION_ASK_BECOME_PASS=1|0`. On a password-prompt
host the pull path prompts twice — once for `ensure_git`'s apt/dnf install, once
for Ansible — because the two use independent sudo sessions.

**2. PATH is hand-composed, not inherited.** A freshly installed brew/rustup/etc.
is **not on the Ansible session's PATH**. So:

- `homebrew` computes `brew_prefix` from facts (`/opt/homebrew` on Apple
  Silicon, `/usr/local` on Intel mac, `/home/linuxbrew/.linuxbrew` on Linux) and
  uses `{{ brew_bin_dir }}/brew` explicitly in all command tasks (the
  `community.general.homebrew` module is not used — its text-scraping
  installed-detection is broken against Homebrew 6+).
- `lang_tools` builds `lang_tools_path` (`~/.cargo/bin:~/go/bin:~/.local/bin:<brew>/bin:$PATH`)
  and passes it via `environment:` to every install task. New language tooling
  must run under this PATH or it won't find its toolchain.
- `oom_edit` prepends `~/.cargo/bin` to its build PATH independently. It must not
  depend on `lang_tools_path`, which is created by the later `lang_tools` role.

### Environment dispatch via facts

Detection uses Ansible facts, never hand-rolled OS sniffing:
`ansible_facts['system']` (Linux/Darwin), `ansible_facts['os_family']`
(Debian/RedHat), and `ansible_facts['architecture']`. Fact injection is disabled
in `ansible.cfg`; do not use deprecated top-level aliases such as
`ansible_system`. `local.yml`'s `pre_tasks` assert a supported OS/family and fail
fast otherwise. Follow this pattern for any platform branching.

### Where each tool comes from (and why)

The split is deliberate — match it when adding tools:

- **native (apt/dnf), `state: latest`** — stable low-level utils (`jq`, `fzf`,
  `ripgrep`, `vim`, `tmux`, build tooling). Lists in `roles/native_packages/vars/main.yml`.
  Note the `fdfind`→`fd` symlink shim on Debian/EL.
- **Homebrew (Linux + macOS)** — fast-moving tools + the brew-only LSPs +
  node/uv toolchains. Lists in `roles/homebrew/vars/main.yml`. Only
  homebrew-core for formulae. LazyWorktree is the approved third-party tap
  exception: `chmouel/lazyworktree` uses the explicit remote
  `https://github.com/chmouel/lazyworktree` (not `homebrew-lazyworktree`). The
  role runs `brew trust --tap` before adding the tap, then installs its
  cross-platform cask from `homebrew_casks` on Linux and macOS. Desktop casks
  remain in `homebrew_casks_darwin`. All other taps must remain official.
  On **Linux** the
  role pre-creates the `/home/linuxbrew/.linuxbrew` prefix as root and chowns it
  to the invoking user *before* running the installer — the installer's own sudo
  can't authenticate under Ansible (no TTY, no become password passed to the
  shell), but a pre-owned, writable prefix makes it skip sudo entirely (see the
  `! [[ -w "${HOMEBREW_PREFIX}" ]] && ... && ! have_sudo_access` gate in
  install.sh). The install task is guarded (`brew_check.rc != 0` **and** prefix
  binary absent), so it doesn't re-run once brew exists.
- **lang_tools** — the Helix tooling, by ecosystem, in `roles/lang_tools/vars/main.yml`:
  `lang_tools_go` (`go install ...@latest`), `lang_tools_cargo` /
  `lang_tools_cargo_git` (`cargo install --locked`), `lang_tools_npm`
  (`npm i -g`), `lang_tools_python` (`uv tool install`). These lists mirror
  `jsco2t/dotfiles`'s `.config/helix/deps.sh` — keep them in sync. Notable:
  `terraform-ls` is built from source (`go install`) rather than HashiCorp's brew
  tap, specifically to avoid that tap's trust gate. Each install task is guarded
  on the resulting binary so a default converge skips already-installed tools
  (see Idempotency contract). **When you add a tool here, you must also give its
  guard target**: go derives the binary as `item | basename` (no extra data
  needed); cargo/npm/uv need a `bin:` field (or, for npm, the package dir under
  `npm root -g`) — a wrong/missing guard only costs a needless rebuild, never
  breakage.
- **oom_edit** — a dedicated source-build role because the required persistent
  checkout and Make target do not fit `cargo install`. It clones `main` into
  `~/.local/bin/oom-edit-src`, builds `target/release/oom-edit`, and maintains
  `~/.local/bin/oom-edit` as a symlink. Default mode sets `update: false` and
  guards the build on the release binary; upgrade mode updates the checkout and
  invokes `make build-release` again. All tasks run as the invoking user. The
  matching Yazi opener belongs in `jsco2t/dotfiles`, not this role. Dotfiles
  route Markdown through `~/.local/bin/md_router.sh`, which prefers the adjacent
  `oom-edit` executable and falls back to `hx` when oom-edit is unavailable.
- **git_credential_manager** — GCM comes from the upstream GitHub release
  tarball (`gcm-{linux,osx}-{x64,arm64}-<version>.tar.gz`) on every OS,
  **not** the Homebrew cask. The cask installs a `.pkg` that needs sudo, and the
  `.pkg` postinstall runs `git-credential-manager configure`, which rewrites
  `~/.gitconfig` (`roles/git_credential_manager/tasks/main.yml:7-10`). Key
  behaviors:
  - `gcm_arch_map` maps `ansible_facts['architecture']` (`x86_64`, `aarch64`,
    `arm64`) to the asset's `x64`/`arm64`; any other architecture fails an
    assert (`roles/git_credential_manager/vars/main.yml:4-7`).
  - Each release extracts into `~/.local/share/gcm-core/<version>/` (`gcm_home`),
    keeping the binary beside its `.so` files, and
    `~/.local/bin/git-credential-manager` (`gcm_link_path`) symlinks to the
    binary (`roles/git_credential_manager/defaults/main.yml:21-24`). The role
    fails rather than replace a non-symlink at that path, and prunes every
    version directory except the one the symlink targets.
  - GCM is a self-contained .NET app that aborts without ICU, so on Linux the
    role installs it with `become: true`: `libicu` via dnf on EL, and on Debian
    the newest `libicuNN` that `apt-cache search --names-only '^libicu[0-9]+$'`
    finds (never `libicu-dev`). macOS ships ICU.
  - Linux extracts with `unarchive`; macOS extracts with the system `tar`,
    because `unarchive` rejects bsdtar.
  - The tarball's sha256 is the only integrity check: GCM has published no
    checksum file or signature since v2.7.0, so `get_url` verifies against a
    pinned digest (default mode) or the GitHub API's per-asset `digest`
    (`--upgrade`).
  - The role never configures GCM. The credential helpers, credential store,
    and per-host precedence (gh keeps `https://github.com` and
    `https://gist.github.com`) live in `jsco2t/dotfiles`'s
    `.config/git/config`.

  **Pinned release.** `gcm_version` and `gcm_sha256` (keys `linux-x64`,
  `linux-arm64`, `osx-x64`, `osx-arm64`) pin 2.9.1
  (`roles/git_credential_manager/defaults/main.yml:11-16`). To bump them, take
  `tag_name` and each tarball's `digest` (`sha256:...`) from `gcm_release_api_url`
  (`https://api.github.com/repos/git-ecosystem/git-credential-manager/releases/latest`),
  and update the `2.9.1` default of `GCM_EXPECTED_VERSION` in
  `roles/git_credential_manager/tests/verify.sh:34` to match. A bumped pin
  reaches only hosts with no installed GCM: a default converge installs only
  when the symlink target is missing
  (`roles/git_credential_manager/tasks/main.yml:97-99`), so existing hosts move
  only on `--upgrade`, which ignores the pin.

### dotfiles role — the subtle one

Reproduces `jsco2t/dotfiles`'s `.dotsetup.sh` bare-repo (`dot`) workflow
idempotently, but **omits the original destructive `rm -fr` preamble**. Key
behaviors to preserve:

- Skips the bare clone if `~/.dotfiles/HEAD` already exists.
- Writes `user.name`/`user.email` with `git config --local` to the **bare repo
  only** (never global git config), and only when those vars are non-empty.
- Applies tracked files with `reset --hard FETCH_HEAD` — **not** `origin/main`:
  `git clone --bare` creates no remote-tracking refs, so `origin/main` doesn't
  exist. Untracked files in `$HOME` are left alone.
- Owns the Yazi Markdown router and opener. Keep the router in dotfiles so Yazi
  can fall back to Helix even before the `oom_edit` source build is available.

## Idempotency contract

There are **two converge modes**, switched by the `upgrade` var (default
`false`; `group_vars/all.yml`, also reads `PROVISION_UPGRADE`; `update-env.sh
--upgrade` sets `-e upgrade=true`):

- **Default (`upgrade=false`) — fast & idempotent.** Install only what's
  missing; skip everything present. A steady-state converge must report
  **`changed=0`** (CI's third run asserts this). Mechanism: the homebrew and
  golang roles use `brew list --formula` to detect what's installed and only
  run `brew install` on missing formulae; apt/dnf use `state: present`; the
  language-tool tasks use `creates:` guards on the resulting binary so
  already-built tools are skipped; the `oom_edit` role neither updates its
  checkout nor rebuilds when its release binary exists; `rustup update stable`
  runs only when a cargo-installed lang tool is missing and about to be built
  (its newest release may need a newer rustc than the installed stable);
  `git_credential_manager` makes no network request when its symlink
  resolves to a binary (no GitHub API call, no download) and installs ICU with
  `state: present`. The one task that needs care to stay at `changed=0` is the
  dotfiles `reset --hard` — it keys `changed_when` on HEAD-vs-fetched-tip, not
  on the always-present "HEAD is now at" output.
- **Upgrade (`upgrade=true`) — slow.** `brew update` + `brew outdated` to find
  what needs upgrading, then `brew upgrade` on outdated wanted formulae;
  go/cargo/npm re-fetch `@latest` (cargo adds `--force`, `creates` omitted),
  `rustup update`; `oom_edit` updates its checkout and invokes the release build;
  `git_credential_manager` re-resolves the latest release from the GitHub API
  (sending `Authorization: Bearer $GITHUB_TOKEN` only when `GITHUB_TOKEN` is set,
  under `no_log`), re-downloads and re-extracts it even when the version is
  unchanged, points the symlink at it, prunes other versions, and installs ICU with
  `state: latest`. Intentionally re-does work; **not** a zero-change run.

When adding a Homebrew formula, add it to the list in
`roles/homebrew/vars/main.yml` — the role handles both modes automatically via
`brew list`/`brew outdated` detection. For language tools, wire into **both**
modes with a `creates:` guard of the form
`{{ omit if (upgrade | bool) else <binary path> }}`. Do **not** reintroduce
unconditional `changed_when: true` / `--force` on the default path — it breaks
the idempotency assertion.

## Configuration

Git identity for the dotfiles repo is read at runtime from env vars (no repo edit
needed), with fallbacks in `group_vars/all.yml`:
`DOTFILES_USER_NAME`, `DOTFILES_USER_EMAIL`, `DOTFILES_REPO_URL`. Empty values
are safe — the dotfiles role skips the `config --local` steps when they're empty.
Script env vars: `bootstrap.sh` honors `PROVISION_REPO_URL`,
`PROVISION_REPO_BRANCH`, and `PROVISION_DEST` (clone location, skips the prompt);
`update-env.sh` honors `PROVISION_ASK_BECOME_PASS=1|0` (sudo prompt) and
`PROVISION_UPGRADE` (upgrade mode). `bootstrap.sh` forwards extra args
(`--upgrade`, `--check`) through to `update-env.sh`. The `git_credential_manager`
role reads `GITHUB_TOKEN` in upgrade mode only, to authenticate its GitHub API
call; leaving it unset uses the unauthenticated API rate limit.
