#!/bin/bash
# dotvault end-to-end test harness.
#
# Drives the real `dotvault` binary through real flows in disposable
# sandboxes and asserts on observable outcomes (files, permissions, git
# commits, exit codes, messages). Not unit tests - scenario drills. Each
# one answers a "does this actually work, and not corrupt anything"
# question about the tool.
#
# Usage:
#   tests/e2e.sh              # run everything
#   tests/e2e.sh 2 4 7         # run only scenarios 2, 4, 7
#   KEEP_SANDBOX=1 tests/e2e.sh 7   # leave the sandbox on disk for inspection
#   RUN_NETWORK_TESTS=1 tests/e2e.sh 8   # also run the opt-in live-network check
#
# Safety: every scenario runs in its own mktemp -d sandbox with HOME,
# DOTVAULT_DIR, GIT_CONFIG_GLOBAL, and GIT_CONFIG_SYSTEM all pointed inside
# it. Your real $HOME, vault, git config, Keychain, launchd, and crontab
# are never touched. Remotes are local `git init --bare` repos standing in
# for GitHub; the harness never talks to the network unless you opt in.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DOTVAULT="$HERE/../dotvault"
SANDBOXES=()
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

cleanup_all() {
  [ "${KEEP_SANDBOX:-0}" = "1" ] && return 0
  local s
  for s in "${SANDBOXES[@]:-}"; do
    [ -n "$s" ] && [ -d "$s" ] && rm -rf "$s"
  done
}
trap cleanup_all EXIT

# ---------------------------------------------------------------------------
# harness primitives
# ---------------------------------------------------------------------------

new_sandbox() {
  local sbox
  sbox="$(mktemp -d "${TMPDIR:-/tmp}/dotvault-e2e.XXXXXX")"
  SANDBOXES+=("$sbox")
  mkdir -p "$sbox/home"
  cat > "$sbox/gitconfig" <<'EOF'
[user]
  name = Test User
  email = test@example.com
[init]
  defaultBranch = main
EOF
  printf '%s\n' "$sbox"
}

# run dotvault with sandbox env wired up. Usage: dv "$sbox" <args...>
dv() {
  local sbox="$1"; shift
  HOME="$sbox/home" \
  DOTVAULT_DIR="$sbox/vault" \
  DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
  GIT_CONFIG_GLOBAL="$sbox/gitconfig" \
  GIT_CONFIG_SYSTEM=/dev/null \
  /bin/bash "$DOTVAULT" "$@"
}

sandbox_bare() {
  local sbox="$1"
  git init --bare -q "$sbox/bare.git"
  printf '%s\n' "$sbox/bare.git"
}

# lower PBKDF2 iterations in a vault's config for test speed (one scenario
# deliberately keeps the 600k default - see scenario_2).
lower_iter() {
  local vault="$1" iter="${2:-10000}"
  awk -v v="$iter" -F= '$1=="PBKDF2_ITER"{print "PBKDF2_ITER="v; next} {print}' \
    "$vault/config" > "$vault/config.tmp" && mv "$vault/config.tmp" "$vault/config"
}

# ENCRYPTION_BACKEND=auto silently picks gpg over openssl whenever gpg
# happens to be installed on the machine running the suite - scenarios that
# assert on openssl-specific mechanics (PBKDF2_ITER, the HMAC "integrity
# check failed" message, byte-offset tampering in an openssl ciphertext)
# must pin the backend explicitly so they don't become flaky depending on
# what's installed locally or in CI.
force_openssl_backend() {
  local vault="$1"
  awk -F= '$1=="ENCRYPTION_BACKEND"{print "ENCRYPTION_BACKEND=openssl"; next} {print}' \
    "$vault/config" > "$vault/config.tmp" && mv "$vault/config.tmp" "$vault/config"
}

# insert an entry under the right manifest section (appending to the file
# blindly lands it after [exclude], which silently misfiles it).
manifest_add() {
  local vault="$1" section="$2" entry="$3"
  awk -v sec="[$section]" -v e="$entry" '
    { print }
    $0 == sec && !done { print e; done=1 }
  ' "$vault/manifest" > "$vault/manifest.tmp" && mv "$vault/manifest.tmp" "$vault/manifest"
}

seed_basic_home() {
  local home="$1"
  cat > "$home/.zshrc" <<'EOF'
export PATH=$PATH:/usr/local/bin
alias ll='ls -la'
EOF
  cat > "$home/.gitconfig" <<'EOF'
[user]
  name = Sandbox User
EOF
  mkdir -p "$home/.config/kitty"
  echo "font_size 12" > "$home/.config/kitty/kitty.conf"
  mkdir -p "$home/.ssh"
  ssh-keygen -t ed25519 -N "" -f "$home/.ssh/id_ed25519" -q -C "sandbox@example.com" >/dev/null
  chmod 700 "$home/.ssh"
}

file_perm() {
  # GNU coreutils: -c. BSD/macOS: -f. Do not try BSD -f first on Linux —
  # there `stat -f` means --file-system, still prints to stdout, and exits
  # non-zero when the format string is treated as a path, so `||` would
  # concatenate both outputs.
  if stat --version >/dev/null 2>&1; then
    stat -c "%a" "$1"
  else
    stat -f "%Lp" "$1"
  fi
}

fail_scenario() {
  echo "    FAIL: $*"
  exit 1
}

assert_eq() {
  [ "$1" = "$2" ] || fail_scenario "expected [$1] got [$2]${3:+ - $3}"
}
assert_ne() {
  [ "$1" != "$2" ] || fail_scenario "expected values to differ but both are [$1]${3:+ - $3}"
}
assert_file() {
  [ -f "$1" ] || fail_scenario "missing file: $1${2:+ - $2}"
}
assert_not_file() {
  [ -f "$1" ] && fail_scenario "file should not exist: $1${2:+ - $2}"
  return 0
}
assert_dir() {
  [ -d "$1" ] || fail_scenario "missing dir: $1${2:+ - $2}"
}
assert_perm() {
  local actual; actual="$(file_perm "$1")"
  [ "$actual" = "$2" ] || fail_scenario "perm mismatch on $1: expected $2 got $actual"
}
assert_exit() {
  [ "$2" -eq "$1" ] || fail_scenario "exit code: expected $1 got $2${3:+ - $3}"
}
assert_contains() {
  case "$2" in *"$1"*) return 0 ;; esac
  fail_scenario "expected output to contain [$1]${3:+ - $3}"
}
assert_not_contains() {
  case "$2" in *"$1"*) fail_scenario "expected output to NOT contain [$1]${3:+ - $3}" ;; esac
  return 0
}

run_scenario() {
  local num="$1" name="$2" fn="$3"
  printf '[%2s] %s ... ' "$num" "$name"
  local out rc
  out="$( ( "$fn" ) 2>&1 )"
  rc=$?
  if [ "$rc" -eq 77 ]; then
    echo "SKIP"
    [ -n "$out" ] && printf '    %s\n' "${out//$'\n'/$'\n    '}"
    SKIP_COUNT=$((SKIP_COUNT + 1))
  elif [ "$rc" -eq 0 ]; then
    echo "ok"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "FAIL"
    printf '    %s\n' "${out//$'\n'/$'\n    '}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

skip_scenario() {
  echo "    $*"
  exit 77
}

# flip one byte at a fixed offset in a binary file - portable (od + dd),
# no python3 dependency for a tool that otherwise needs nothing but bash.
flip_byte() {
  local file="$1" offset="${2:-20}"
  command -v dd >/dev/null 2>&1 || skip_scenario "dd not installed"
  command -v od >/dev/null 2>&1 || skip_scenario "od not installed"
  local orig new
  orig="$(od -An -tu1 -j "$offset" -N 1 "$file" | tr -d ' ')"
  if [ "$orig" = "255" ]; then new=0; else new=255; fi
  printf '%b' "\\$(printf '%03o' "$new")" | dd of="$file" bs=1 seek="$offset" count=1 conv=notrunc 2>/dev/null
}

# ---------------------------------------------------------------------------
# 0: script parses under bash 3.2; shellcheck advisory if present
# ---------------------------------------------------------------------------
scenario_0() {
  /bin/bash -n "$DOTVAULT" || fail_scenario "bash -n failed"
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -s bash "$DOTVAULT" || echo "    (shellcheck warnings above are advisory, not a failure)"
  fi
}

# ---------------------------------------------------------------------------
# 1: init creates vault + git repo + config defaults; manifest picks up
#    seeded dotfiles as active and common-but-missing as commented
# ---------------------------------------------------------------------------
scenario_1() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"

  dv "$sbox" init --yes --remote "$bare" >/dev/null || fail_scenario "init failed"

  assert_dir "$sbox/vault"
  assert_dir "$sbox/vault/vault/plain"
  assert_file "$sbox/vault/config"
  assert_file "$sbox/vault/manifest"
  assert_dir "$sbox/vault/.git"

  grep -q '^\.zshrc$' "$sbox/vault/manifest" || fail_scenario "manifest missing active .zshrc"
  grep -q '^\.ssh/$' "$sbox/vault/manifest" || fail_scenario "manifest missing active .ssh/"
  grep -q '^#\.bashrc$' "$sbox/vault/manifest" || fail_scenario "manifest missing commented .bashrc candidate"

  grep -q '^REMOTE=' "$sbox/vault/config" || fail_scenario "config missing REMOTE"
  grep -q '^PBKDF2_ITER=600000$' "$sbox/vault/config" || fail_scenario "config default PBKDF2_ITER changed unexpectedly"
}

# ---------------------------------------------------------------------------
# 2: backup of a seeded home (real ssh-keygen key + canary string) reaches
#    the bare remote; git grep across ALL history of a fresh clone finds
#    zero plaintext key material or canary. Keeps the 600k PBKDF2 default.
# ---------------------------------------------------------------------------
scenario_2() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  echo "canary-do-not-leak-8f3a1c" > "$sbox/home/.ssh/canary_marker"
  local bare; bare="$(sandbox_bare "$sbox")"

  dv "$sbox" init --yes --remote "$bare" >/dev/null || fail_scenario "init failed"
  local out; out="$(dv "$sbox" backup 2>&1)"; local rc=$?
  assert_exit 0 "$rc" "backup: $out"
  assert_contains "backup complete" "$out"

  local clone="$sbox/verify-clone"
  git clone -q "$bare" "$clone" || fail_scenario "clone of bare remote failed"
  ( cd "$clone" && git log --all -p -- vault/plain 2>/dev/null | grep -q "PRIVATE KEY" ) \
    && fail_scenario "plaintext PRIVATE KEY found in pushed history"
  ( cd "$clone" && git log --all -p 2>/dev/null | grep -q "canary-do-not-leak" ) \
    && fail_scenario "canary string found in pushed history"
  return 0
}

# ---------------------------------------------------------------------------
# 3: immediate second backup -> no changes, no commit, ciphertext bytes
#    identical (change detection isn't defeated by gzip timestamp churn)
# ---------------------------------------------------------------------------
scenario_3() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "first backup failed"

  local before_head before_hash
  before_head="$(git -C "$sbox/vault" rev-parse HEAD)"
  before_hash="$(openssl dgst -sha256 -r "$sbox/vault/vault/secrets.tar.gz.enc" | awk '{print $1}')"

  sleep 1
  local out; out="$(dv "$sbox" backup 2>&1)"
  assert_contains "no changes to commit" "$out"

  local after_head after_hash
  after_head="$(git -C "$sbox/vault" rev-parse HEAD)"
  after_hash="$(openssl dgst -sha256 -r "$sbox/vault/vault/secrets.tar.gz.enc" | awk '{print $1}')"

  assert_eq "$before_head" "$after_head" "commit should not change"
  assert_eq "$before_hash" "$after_hash" "ciphertext should not churn on unchanged backup"
}

# ---------------------------------------------------------------------------
# 4: restore --from into an empty second home -> byte-identical round trip,
#    correct perms
# ---------------------------------------------------------------------------
scenario_4() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  mkdir -p "$sbox/home2"
  DOTVAULT_DIR="$sbox/vault2" bash -c '
    HOME="'"$sbox"'/home2" DOTVAULT_DIR="'"$sbox"'/vault2" DOTVAULT_PASSPHRASE="'"${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}"'" \
    GIT_CONFIG_GLOBAL="'"$sbox"'/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "'"$DOTVAULT"'" restore --from "'"$bare"'" --force
  ' >/dev/null || fail_scenario "restore --from failed"

  diff -q "$sbox/home/.zshrc" "$sbox/home2/.zshrc" >/dev/null || fail_scenario ".zshrc mismatch"
  diff -q "$sbox/home/.gitconfig" "$sbox/home2/.gitconfig" >/dev/null || fail_scenario ".gitconfig mismatch"
  diff -qr "$sbox/home/.config/kitty" "$sbox/home2/.config/kitty" >/dev/null || fail_scenario "kitty config mismatch"
  diff -q "$sbox/home/.ssh/id_ed25519" "$sbox/home2/.ssh/id_ed25519" >/dev/null || fail_scenario "private key mismatch"
  diff -q "$sbox/home/.ssh/id_ed25519.pub" "$sbox/home2/.ssh/id_ed25519.pub" >/dev/null || fail_scenario "public key mismatch"

  assert_perm "$sbox/home2/.ssh" "700"
  assert_perm "$sbox/home2/.ssh/id_ed25519" "600"
  assert_perm "$sbox/home2/.ssh/id_ed25519.pub" "644"
}

# ---------------------------------------------------------------------------
# 5: flip 1 byte mid-blob -> verify/restore abort with integrity error
#    BEFORE writing anything (home snapshot hash unchanged)
# ---------------------------------------------------------------------------
scenario_5() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  force_openssl_backend "$sbox/vault"
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  flip_byte "$sbox/vault/vault/secrets.tar.gz.enc" 20

  local out; out="$(dv "$sbox" verify 2>&1)"; local rc=$?
  assert_exit 1 "$rc" "verify should fail on tampered blob"
  assert_contains "integrity check failed" "$out"

  local before_snap after_snap
  before_snap="$(find "$sbox/home" -type f -exec cksum {} \; | sort)"
  out="$(dv "$sbox" restore --force 2>&1)"; rc=$?
  assert_exit 1 "$rc" "restore should fail on tampered blob"
  assert_contains "integrity check failed" "$out"
  after_snap="$(find "$sbox/home" -type f -exec cksum {} \; | sort)"
  assert_eq "$before_snap" "$after_snap" "home should be untouched after a failed integrity check"
}

# ---------------------------------------------------------------------------
# 6: wrong passphrase -> clean abort, home unchanged, no plaintext left in
#    .state/tmp (proves the trap-based cleanup from fix J)
# ---------------------------------------------------------------------------
scenario_6() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  force_openssl_backend "$sbox/vault"
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  local out rc
  out="$(DOTVAULT_PASSPHRASE="totally-wrong" dv "$sbox" verify 2>&1)"; rc=$?
  assert_exit 1 "$rc" "verify with wrong passphrase should fail"
  assert_contains "integrity check failed" "$out"

  find "$sbox/vault/.state/tmp" -type f 2>/dev/null | grep -q . \
    && fail_scenario "plaintext tmp files left behind in .state/tmp after a failed verify"
  return 0
}

# ---------------------------------------------------------------------------
# 7: leak-scan catches a private key AND a token planted in the plain tier
#    (this is the drill that caught bug A - the regex used to miss
#    "BEGIN OPENSSH/RSA/EC PRIVATE KEY" entirely)
# ---------------------------------------------------------------------------
scenario_7() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "initial backup failed"

  cat "$sbox/home/.ssh/id_ed25519" >> "$sbox/home/.zshrc"
  local out rc
  out="$(dv "$sbox" backup 2>&1)"; rc=$?
  assert_exit 1 "$rc" "backup with a raw private key in plain tier must be refused"
  assert_contains "leak-scan found likely secrets" "$out"
  # restore .zshrc (no need to re-seed ssh keys), plant a token instead
  cat > "$sbox/home/.zshrc" <<'EOF'
export PATH=$PATH:/usr/local/bin
alias ll='ls -la'
EOF
  echo "export GITHUB_TOKEN=ghp_$(printf 'a%.0s' $(seq 1 36))" >> "$sbox/home/.zshrc"
  out="$(dv "$sbox" backup 2>&1)"; rc=$?
  assert_exit 1 "$rc" "backup with a ghp_ token in plain tier must be refused"
  assert_contains "leak-scan found likely secrets" "$out"

  # Paddle keys, assembled at runtime so no key-shaped string lives in this repo
  local a26 a22 a32 token
  a26="$(printf 'a%.0s' $(seq 1 26))"
  a22="$(printf 'B%.0s' $(seq 1 22))"
  a32="$(printf 'c%.0s' $(seq 1 32))"
  for token in "pdl_live_apikey_${a26}_${a22}_x1Y" "pdl_sdbx_apikey_${a26}_${a22}_x1Y" "pdl_ntfset_${a26}_${a32}"; do
    echo "export PADDLE_KEY='$token'" > "$sbox/home/.zshrc"
    out="$(dv "$sbox" backup 2>&1)"; rc=$?
    assert_exit 1 "$rc" "backup with a ${token%%_a*} key in plain tier must be refused"
    assert_contains "leak-scan found likely secrets" "$out"
  done

  # mentioning a prefix or variable name is not a leak
  # shellcheck disable=SC2016 # literal $ is the point
  echo '[ -n "$PADDLE_API_KEY" ] || echo "expected a pdl_live_apikey_... key"' > "$sbox/home/.zshrc"
  out="$(dv "$sbox" backup 2>&1)"; rc=$?
  assert_exit 0 "$rc" "a bare Paddle key prefix must not trip the leak-scan"
}

# ---------------------------------------------------------------------------
# 8: public-remote guard correctness. A PATH-shim `curl` records the probed
#    info/refs URL so we can assert it's always anonymous https - never
#    authenticated SSH - for ssh-alias and ssh:// URLs. Non-forge URLs must
#    not trigger a probe (fail-open). Also asserts HTTP 401≠public, 200=public.
# ---------------------------------------------------------------------------
scenario_8() {
  local sbox; sbox="$(new_sandbox)"
  local logfile="$sbox/probe.log"
  local bindir="$sbox/bin"
  mkdir -p "$bindir"
  # remote_is_public prefers curl against info/refs - mock it and record the URL.
  cat > "$bindir/curl" <<EOF
#!/bin/bash
echo "\$@" >> "$logfile"
# Pretend every repo is private (HTTP 401) unless the URL path contains Hello-World.
code=401
for a in "\$@"; do
  case "\$a" in
    *Hello-World*) code=200 ;;
  esac
done
printf '%s' "\$code"
exit 0
EOF
  chmod +x "$bindir/curl"

  local fn_src
  fn_src="$(sed -n '/^anon_https_readable()/,/^die_public_remote()/p' "$DOTVAULT" | sed '$d')"
  cat > "$sbox/probe.sh" <<EOF
warn() { :; }
$fn_src
remote_is_public "\$1"
EOF

  PATH="$bindir:$PATH" /bin/bash "$sbox/probe.sh" "git@github.com-work:israkir/dot-vault.git" >/dev/null 2>&1
  grep -q "https://github.com/israkir/dot-vault.git/info/refs" "$logfile" || fail_scenario "scp-style host-alias URL did not probe the anonymous https info/refs form"
  grep -q "@github.com-work" "$logfile" && fail_scenario "probe used the authenticated ssh-alias form instead of https"

  : > "$logfile"
  PATH="$bindir:$PATH" /bin/bash "$sbox/probe.sh" "ssh://git@github.com/israkir/dot-vault.git" >/dev/null 2>&1
  grep -q "https://github.com/israkir/dot-vault.git/info/refs" "$logfile" || fail_scenario "ssh:// URL did not probe the anonymous https info/refs form"

  : > "$logfile"
  PATH="$bindir:$PATH" /bin/bash "$sbox/probe.sh" "/some/local/bare.git" >/dev/null 2>&1
  [ -s "$logfile" ] && fail_scenario "non-forge local path should never trigger an anon probe"

  : > "$logfile"
  PATH="$bindir:$PATH" /bin/bash "$sbox/probe.sh" "git@example.com:owner/repo.git" >/dev/null 2>&1
  [ -s "$logfile" ] && fail_scenario "unrelated host should never trigger an anon probe"

  # Private (mocked 401) must not be treated as public
  if PATH="$bindir:$PATH" /bin/bash "$sbox/probe.sh" "git@github.com:israkir/my-dotvault.git"; then
    fail_scenario "HTTP 401 private repo was incorrectly treated as public"
  fi

  # Public (mocked 200 for Hello-World) must be detected
  if ! PATH="$bindir:$PATH" /bin/bash "$sbox/probe.sh" "https://github.com/octocat/Hello-World.git"; then
    fail_scenario "HTTP 200 public repo was not detected as public"
  fi

  if [ "${RUN_NETWORK_TESTS:-0}" = "1" ]; then
    # Real network: use system curl, not the mock
    if PATH="/usr/bin:/bin:/usr/local/bin:$PATH" /bin/bash "$sbox/probe.sh" "https://github.com/octocat/Hello-World.git"; then
      :
    else
      fail_scenario "known-public repo was not detected as public over real network"
    fi
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 9: interrupted encryption (bad PBKDF2_ITER) fails mid-backup -> previous
#    blob+meta untouched (tmp-then-mv atomicity), no commit, lock released
# ---------------------------------------------------------------------------
scenario_9() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  force_openssl_backend "$sbox/vault"
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "first backup failed"

  local before_hash before_head
  before_hash="$(openssl dgst -sha256 -r "$sbox/vault/vault/secrets.tar.gz.enc" | awk '{print $1}')"
  before_head="$(git -C "$sbox/vault" rev-parse HEAD)"

  echo "newer key material" >> "$sbox/home/.ssh/id_ed25519.pub"
  lower_iter "$sbox/vault" "bogus"
  local out rc
  out="$(dv "$sbox" backup 2>&1)"; rc=$?
  assert_ne "0" "$rc" "backup with a bogus PBKDF2_ITER should fail"

  local after_hash after_head
  after_hash="$(openssl dgst -sha256 -r "$sbox/vault/vault/secrets.tar.gz.enc" | awk '{print $1}')"
  after_head="$(git -C "$sbox/vault" rev-parse HEAD)"
  assert_eq "$before_hash" "$after_hash" "blob must be untouched after a failed encryption"
  assert_eq "$before_head" "$after_head" "no commit should happen after a failed encryption"

  [ -d "$sbox/vault/.state/lock" ] && fail_scenario "lock was not released after the failed run"
  return 0
}

# ---------------------------------------------------------------------------
# 10: concurrency - a pre-created lock blocks a second run; a normal run
#     releases its lock afterward
# ---------------------------------------------------------------------------
scenario_10() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"

  mkdir -p "$sbox/vault/.state/lock"
  local out rc
  out="$(dv "$sbox" backup 2>&1)"; rc=$?
  assert_ne "0" "$rc" "backup should refuse to run while locked"
  assert_contains "another dotvault operation" "$out"
  rmdir "$sbox/vault/.state/lock"

  dv "$sbox" backup >/dev/null || fail_scenario "normal backup after clearing stale lock failed"
  [ -d "$sbox/vault/.state/lock" ] && fail_scenario "lock left behind after a normal run"
  return 0
}

# ---------------------------------------------------------------------------
# 11: restore over a conflicting file preserves the old content in
#     .state/restore-backup-<ts>/
# ---------------------------------------------------------------------------
scenario_11() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  echo "LOCAL EDIT NOT YET BACKED UP" > "$sbox/home/.zshrc"
  dv "$sbox" restore --force >/dev/null || fail_scenario "restore failed"

  local backup_dir
  backup_dir="$(find "$sbox/vault/.state" -maxdepth 1 -type d -name 'restore-backup-*' | head -n1)"
  [ -n "$backup_dir" ] || fail_scenario "no restore-backup-<ts> directory created"
  grep -q "LOCAL EDIT NOT YET BACKED UP" "$backup_dir/.zshrc" || fail_scenario "old .zshrc content not preserved in restore backup"
}

# ---------------------------------------------------------------------------
# 12: restore --dry-run writes nothing (full home snapshot before/after is
#     identical) and lists the would-be files
# ---------------------------------------------------------------------------
scenario_12() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  echo "will not be written" > "$sbox/home/.zshrc"
  local before_snap after_snap out
  before_snap="$(find "$sbox/home" -type f -exec cksum {} \; | sort)"
  out="$(dv "$sbox" restore --dry-run 2>&1)"
  after_snap="$(find "$sbox/home" -type f -exec cksum {} \; | sort)"

  assert_eq "$before_snap" "$after_snap" "dry-run must not write any files"
  assert_contains ".zshrc" "$out" "dry-run output should list the would-be-overwritten file"
  assert_contains "dry run - no files written" "$out"
}

# ---------------------------------------------------------------------------
# 13: default excludes (shell history etc.) are honored - absent from the
#     plain tier and from the secret-tier blob listing
# ---------------------------------------------------------------------------
scenario_13() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  echo "history secrets here" > "$sbox/home/.zsh_history"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null

  # excludes apply to whatever's in the manifest; .zsh_history isn't a
  # candidate dotvault tracks by default, so assert the *pattern* works by
  # adding it to [plain] directly and confirming the exclude still wins.
  manifest_add "$sbox/vault" plain ".zsh_history"
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  assert_not_file "$sbox/vault/vault/plain/.zsh_history" "excluded file leaked into plain tier"
}

# ---------------------------------------------------------------------------
# 14: a manifest entry with a space in the path round-trips through backup
#     and restore (proves fix F - the IFS/glob word-splitting bug)
# ---------------------------------------------------------------------------
scenario_14() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  mkdir -p "$sbox/home/dir with space"
  echo "spaced content" > "$sbox/home/dir with space/file.conf"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  manifest_add "$sbox/vault" plain "dir with space/*.conf"
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  assert_file "$sbox/vault/vault/plain/dir with space/file.conf"

  rm -f "$sbox/home/dir with space/file.conf"
  dv "$sbox" restore --force >/dev/null || fail_scenario "restore failed"
  assert_file "$sbox/home/dir with space/file.conf"
  grep -q "spaced content" "$sbox/home/dir with space/file.conf" || fail_scenario "restored spaced-path file content wrong"
}

# ---------------------------------------------------------------------------
# 15: status reports drift correctly - changed when a tracked file changes,
#     unchanged on a clean tree
# ---------------------------------------------------------------------------
scenario_15() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  local out
  out="$(dv "$sbox" status 2>&1)"
  assert_contains "(none)" "$out" "status should report no drift right after a backup"
  assert_contains "secret tier: unchanged" "$out"

  echo "extra line" >> "$sbox/home/.zshrc"
  echo "more entropy $$" >> "$sbox/home/.ssh/id_ed25519.pub"
  out="$(dv "$sbox" status 2>&1)"
  assert_contains "changed: .zshrc" "$out" "status should detect a changed plain-tier file"
  assert_contains "secret tier: changed" "$out" "status should detect a changed secret-tier file"
}

# ---------------------------------------------------------------------------
# 16: schedule install --print shows the correct path/hour/minute and
#     installs nothing (no launchd/crontab touched)
# ---------------------------------------------------------------------------
scenario_16() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  awk -F= '$1=="SCHEDULE_HOUR"{print "SCHEDULE_HOUR=7"; next} $1=="SCHEDULE_MINUTE"{print "SCHEDULE_MINUTE=45"; next} {print}' \
    "$sbox/vault/config" > "$sbox/vault/config.tmp" && mv "$sbox/vault/config.tmp" "$sbox/vault/config"

  local out; out="$(dv "$sbox" schedule install --print 2>&1)"
  assert_contains "--print: nothing installed" "$out"
  if [ "$(uname -s)" = "Darwin" ]; then
    assert_contains "<integer>7</integer>" "$out"
    assert_contains "<integer>45</integer>" "$out"
    assert_not_file "$sbox/home/Library/LaunchAgents/com.dotvault.backup.plist"
  else
    assert_contains "45 7 * * *" "$out"
  fi
}

# ---------------------------------------------------------------------------
# 17: two-machine flow - A backs up, B restores --from and edits and backs
#     up, A backs up again -> clean fetch/rebase, linear history. A stale
#     clone gets a freshness warning on restore (fix D).
# ---------------------------------------------------------------------------
scenario_17() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"

  mkdir -p "$sbox/home_a"
  seed_basic_home "$sbox/home_a"
  HOME="$sbox/home_a" DOTVAULT_DIR="$sbox/vault_a" DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
    GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "$DOTVAULT" init --yes --remote "$bare" >/dev/null || fail_scenario "A init failed"
  lower_iter "$sbox/vault_a"
  HOME="$sbox/home_a" DOTVAULT_DIR="$sbox/vault_a" DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
    GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "$DOTVAULT" backup >/dev/null || fail_scenario "A backup 1 failed"

  mkdir -p "$sbox/home_b"
  HOME="$sbox/home_b" DOTVAULT_DIR="$sbox/vault_b" DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
    GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "$DOTVAULT" restore --from "$bare" --force >/dev/null || fail_scenario "B restore --from failed"

  echo "added on B" >> "$sbox/home_b/.zshrc"
  HOME="$sbox/home_b" DOTVAULT_DIR="$sbox/vault_b" DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
    GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "$DOTVAULT" backup >/dev/null || fail_scenario "B backup failed"

  echo "added on A too" >> "$sbox/home_a/.gitconfig"
  local out rc
  out="$(HOME="$sbox/home_a" DOTVAULT_DIR="$sbox/vault_a" DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
    GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "$DOTVAULT" backup 2>&1)"; rc=$?
  assert_exit 0 "$rc" "A's second backup (after fetch/rebase over B's push) failed: $out"

  local log_count
  log_count="$(git -C "$sbox/vault_a" log --oneline | wc -l | tr -d ' ')"
  [ "$log_count" -ge 1 ] || fail_scenario "unexpected history after rebase"
  git -C "$sbox/vault_a" log --graph --oneline | grep -q '|\\|/' \
    && fail_scenario "history is not linear after rebase-based sync"

  # freshness warning: B's clone is now behind after A's latest push
  out="$(HOME="$sbox/home_b" DOTVAULT_DIR="$sbox/vault_b" DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
    GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "$DOTVAULT" restore --force 2>&1)"
  assert_contains "behind origin" "$out" "B should get a staleness warning before restoring from a stale clone"
}

# ---------------------------------------------------------------------------
# 18: gpg backend round-trip - auto-skip when gpg isn't installed
# ---------------------------------------------------------------------------
scenario_18() {
  command -v gpg >/dev/null 2>&1 || skip_scenario "gpg not installed on this machine"

  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  awk -F= '$1=="ENCRYPTION_BACKEND"{print "ENCRYPTION_BACKEND=gpg"; next} {print}' \
    "$sbox/vault/config" > "$sbox/vault/config.tmp" && mv "$sbox/vault/config.tmp" "$sbox/vault/config"

  dv "$sbox" backup >/dev/null || fail_scenario "gpg-backend backup failed"
  grep -q '^backend=gpg$' "$sbox/vault/vault/secrets.meta" || fail_scenario "meta does not record gpg backend"

  local out; out="$(dv "$sbox" verify 2>&1)"
  assert_contains "blob OK" "$out" "gpg-backend verify failed"

  mkdir -p "$sbox/home2"
  DOTVAULT_DIR="$sbox/vault2" bash -c '
    HOME="'"$sbox"'/home2" DOTVAULT_DIR="'"$sbox"'/vault2" DOTVAULT_PASSPHRASE="'"${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}"'" \
    GIT_CONFIG_GLOBAL="'"$sbox"'/gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "'"$DOTVAULT"'" restore --from "'"$bare"'" --force
  ' >/dev/null || fail_scenario "gpg-backend restore failed"
  diff -q "$sbox/home/.ssh/id_ed25519" "$sbox/home2/.ssh/id_ed25519" >/dev/null || fail_scenario "gpg round-trip key mismatch"
}

# ---------------------------------------------------------------------------
# 19: backup must not revert the user's own manifest/config edits (P0-1) -
#     a manifest-added path survives not just the backup that adds it, but
#     the NEXT backup too (which re-reads the manifest from disk)
# ---------------------------------------------------------------------------
scenario_19() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "initial backup failed"

  mkdir -p "$sbox/home/notes"
  echo "note content" > "$sbox/home/notes/todo.txt"
  manifest_add "$sbox/vault" plain "notes/"
  awk -F= '$1=="AUTO_PUSH"{print "AUTO_PUSH=no"; next} {print}' \
    "$sbox/vault/config" > "$sbox/vault/config.tmp" && mv "$sbox/vault/config.tmp" "$sbox/vault/config"

  dv "$sbox" backup >/dev/null || fail_scenario "backup after manifest+config edit failed"
  grep -q '^notes/$' "$sbox/vault/manifest" || fail_scenario "manifest edit (notes/) was reverted by backup"
  grep -q '^AUTO_PUSH=no$' "$sbox/vault/config" || fail_scenario "config edit (AUTO_PUSH=no) was reverted by backup"
  assert_file "$sbox/vault/vault/plain/notes/todo.txt" "manifest-added path not in the vault after the backup that added it"

  # the actual data-loss bug: if that first backup silently reverted the
  # manifest edit on disk (while still using the in-memory copy to decide
  # what to back up), a SECOND backup re-reads the reverted manifest and
  # deletes notes/ from the vault.
  dv "$sbox" backup >/dev/null || fail_scenario "second backup failed"
  assert_file "$sbox/vault/vault/plain/notes/todo.txt" "notes/ was dropped from the vault by the second backup - manifest edit did not survive"
}

# ---------------------------------------------------------------------------
# 20: a manifest entry that matches nothing on disk warns instead of
#     failing silently (P0-2), in both backup and status
# ---------------------------------------------------------------------------
scenario_20() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  manifest_add "$sbox/vault" plain ".this_file_does_not_exist_anywhere"
  lower_iter "$sbox/vault"

  local out; out="$(dv "$sbox" backup 2>&1)"
  assert_contains "manifest entry matched nothing on disk: .this_file_does_not_exist_anywhere" "$out" \
    "backup should warn about a manifest entry that matches nothing"
  assert_contains "backup complete" "$out" "a nothing-matched entry should warn, not abort the whole backup"

  out="$(dv "$sbox" status 2>&1)"
  assert_contains "manifest entry matched nothing on disk: .this_file_does_not_exist_anywhere" "$out" \
    "status should also report the dangling manifest entry"
}

# ---------------------------------------------------------------------------
# 21: restore and verify take the lock too (P0-3) - both refuse to run
#     while a backup (or anything else) holds .state/lock
# ---------------------------------------------------------------------------
scenario_21() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  mkdir -p "$sbox/vault/.state/lock"
  local out rc
  out="$(dv "$sbox" restore --force 2>&1)"; rc=$?
  assert_ne "0" "$rc" "restore should refuse to run while locked"
  assert_contains "another dotvault operation" "$out"

  out="$(dv "$sbox" verify 2>&1)"; rc=$?
  assert_ne "0" "$rc" "verify should refuse to run while locked"
  assert_contains "another dotvault operation" "$out"

  rmdir "$sbox/vault/.state/lock"
  dv "$sbox" restore --force >/dev/null || fail_scenario "restore after clearing the stale lock failed"
  [ -d "$sbox/vault/.state/lock" ] && fail_scenario "lock left behind after a normal restore"
  return 0
}

# ---------------------------------------------------------------------------
# 22: init with no git commit identity configured fails loudly instead of
#     reporting success on a vault with zero commits (P1-4)
# ---------------------------------------------------------------------------
scenario_22() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  local blank_gitconfig="$sbox/blank_gitconfig"
  : > "$blank_gitconfig"

  local out rc
  out="$(HOME="$sbox/home" DOTVAULT_DIR="$sbox/vault" DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
    GIT_CONFIG_GLOBAL="$blank_gitconfig" GIT_CONFIG_SYSTEM=/dev/null \
    /bin/bash "$DOTVAULT" init --yes --remote "$bare" 2>&1)"; rc=$?
  assert_ne "0" "$rc" "init with no git identity configured must fail, not silently report success"
  assert_contains "git commit identity is not configured" "$out"
  assert_not_contains "init complete" "$out" "init must not report success when the initial commit could not be made"

  # fixing identity and re-running should now succeed normally
  rm -rf "$sbox/vault"
  dv "$sbox" init --yes --remote "$bare" >/dev/null || fail_scenario "init failed even with a real git identity configured"
  local commit_count
  commit_count="$(git -C "$sbox/vault" log --oneline | wc -l | tr -d ' ')"
  [ "$commit_count" -ge 1 ] || fail_scenario "init with a valid identity should produce at least one commit"
}

# ---------------------------------------------------------------------------
# 23: restore replaces a symlinked destination with a real file instead of
#     writing through it into whatever it points at (P1-6)
# ---------------------------------------------------------------------------
scenario_23() {
  local sbox; sbox="$(new_sandbox)"
  seed_basic_home "$sbox/home"
  local bare; bare="$(sandbox_bare "$sbox")"
  dv "$sbox" init --yes --remote "$bare" >/dev/null
  lower_iter "$sbox/vault"
  dv "$sbox" backup >/dev/null || fail_scenario "backup failed"

  # simulate a dotfiles-repo + symlink layout: ~/.zshrc -> ~/dotfiles/zshrc
  mkdir -p "$sbox/home/dotfiles"
  echo "SEPARATE REPO CONTENT - must not be touched" > "$sbox/home/dotfiles/zshrc"
  rm -f "$sbox/home/.zshrc"
  ln -s "$sbox/home/dotfiles/zshrc" "$sbox/home/.zshrc"

  local out; out="$(dv "$sbox" restore --dry-run 2>&1)"
  assert_contains ".zshrc (replaces symlink)" "$out" "dry-run plan should flag the symlink replacement"

  dv "$sbox" restore --force >/dev/null || fail_scenario "restore failed"

  [ -L "$sbox/home/.zshrc" ] && fail_scenario ".zshrc should be a regular file after restore, not still a symlink"
  grep -q "SEPARATE REPO CONTENT" "$sbox/home/.zshrc" \
    && fail_scenario "restore wrote through the symlink into .zshrc instead of replacing it"
  grep -q "SEPARATE REPO CONTENT" "$sbox/home/dotfiles/zshrc" \
    || fail_scenario "restore modified the symlink's target file in the separate dotfiles repo"
  diff -q "$sbox/vault/vault/plain/.zshrc" "$sbox/home/.zshrc" >/dev/null || fail_scenario "restored .zshrc content does not match the vault"
}

# ---------------------------------------------------------------------------
# runner
# ---------------------------------------------------------------------------

ALL_SCENARIOS="0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23"
declare -a NAMES
NAMES[0]="bash -n / shellcheck advisory"
NAMES[1]="init creates vault + manifest"
NAMES[2]="backup: no plaintext secrets ever pushed"
NAMES[3]="backup: idempotent, no ciphertext churn"
NAMES[4]="restore --from: byte-identical round trip + perms"
NAMES[5]="tampered blob: abort before any write"
NAMES[6]="wrong passphrase: clean abort, no tmp leftovers"
NAMES[7]="leak-scan catches keys and tokens"
NAMES[8]="public-remote guard probes anon https, never ssh"
NAMES[9]="interrupted encryption: atomicity"
NAMES[10]="lock: blocks concurrent runs, released after"
NAMES[11]="restore: conflicting file backed up first"
NAMES[12]="restore --dry-run: writes nothing"
NAMES[13]="default excludes honored"
NAMES[14]="paths with spaces round-trip"
NAMES[15]="status: drift detection"
NAMES[16]="schedule install --print: safe preview"
NAMES[17]="multi-machine sync + staleness warning"
NAMES[18]="gpg backend round-trip"
NAMES[19]="backup preserves manifest/config edits across two runs"
NAMES[20]="manifest entry matching nothing warns, doesn't fail silently"
NAMES[21]="restore and verify take the lock too"
NAMES[22]="init with no git identity fails loudly"
NAMES[23]="restore replaces a symlink instead of writing through it"

TO_RUN="${*:-$ALL_SCENARIOS}"

echo "dotvault e2e suite - $DOTVAULT"
echo "bash: $(/bin/bash --version | head -n1)"
echo

for n in $TO_RUN; do
  fn="scenario_$n"
  if ! declare -f "$fn" >/dev/null 2>&1; then
    echo "[$n] unknown scenario, skipping"
    continue
  fi
  run_scenario "$n" "${NAMES[$n]:-$fn}" "$fn"
done

echo
echo "passed: $PASS_COUNT  failed: $FAIL_COUNT  skipped: $SKIP_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
