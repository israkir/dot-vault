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
#   JOBS=1 tests/e2e.sh        # one at a time (default: one per CPU core)
#   KEEP_SANDBOX=1 tests/e2e.sh 7   # leave the sandbox on disk for inspection
#   RUN_NETWORK_TESTS=1 tests/e2e.sh 8   # also run the opt-in live-network check
#
# Safety: every scenario runs in its own mktemp -d sandbox with HOME,
# DOTVAULT_DIR, GIT_CONFIG_GLOBAL, and GIT_CONFIG_SYSTEM all pointed inside
# it, and stand-ins for security, launchctl, crontab, osascript and
# notify-send first on PATH. Your real $HOME, vault, git config, Keychain,
# launchd, and crontab are never touched. Remotes are local `git init --bare` repos standing in
# for GitHub; the harness never talks to the network unless you opt in.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DOTVAULT="$HERE/../dotvault"
# every sandbox goes in here. Scenarios run in subshells, so a list kept in a
# variable would be empty again by the time cleanup reads it.
# Workers started by the runner at the bottom share their parent's folder.
WORKER_ROOT="${E2E_WORKER_ROOT:-}"
unset E2E_WORKER_ROOT
if [ -n "$WORKER_ROOT" ]; then
  SANDBOX_ROOT="$WORKER_ROOT"
else
  SANDBOX_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/dotvault-e2e.XXXXXX")" || exit 1
  SANDBOX_ROOT="$(cd "$SANDBOX_ROOT" && pwd)"
fi

cleanup_all() {
  [ -z "$WORKER_ROOT" ] || return 0
  if [ "${KEEP_SANDBOX:-0}" = "1" ]; then
    echo "sandboxes kept in $SANDBOX_ROOT"
    return 0
  fi
  rm -rf "$SANDBOX_ROOT"
}
trap cleanup_all EXIT

# ---------------------------------------------------------------------------
# harness primitives
# ---------------------------------------------------------------------------

new_sandbox() {
  local sbox
  sbox="$(mktemp -d "$SANDBOX_ROOT/XXXXXX")"
  mkdir -p "$sbox/home"
  cat > "$sbox/gitconfig" <<'EOF'
[user]
  name = Test User
  email = test@example.com
[init]
  defaultBranch = main
EOF
  # stand-ins for the commands that reach outside the sandbox, whatever HOME
  # says: Keychain, launchd, crontab and desktop notifications.
  mkdir -p "$sbox/stubs"
  local cmd
  for cmd in security launchctl crontab osascript notify-send; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 1\n' "$cmd" "$sbox/stub.log" > "$sbox/stubs/$cmd"
  done
  chmod +x "$sbox/stubs"/*
  printf '%s\n' "$sbox"
}

# run dotvault with sandbox env wired up. Usage: dv "$sbox" <args...>
dv() {
  local sbox="$1"; shift
  dv_as "$sbox" "" "$@"
}

# same, for a second machine sharing the sandbox: $sbox/home<n>, $sbox/vault<n>
dv_as() {
  local sbox="$1" machine="$2"; shift 2
  mkdir -p "$sbox/home$machine"
  HOME="$sbox/home$machine" \
  DOTVAULT_DIR="$sbox/vault$machine" \
  DOTVAULT_PASSPHRASE="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" \
  GIT_CONFIG_GLOBAL="$sbox/gitconfig" \
  GIT_CONFIG_SYSTEM=/dev/null \
  PATH="$sbox/stubs:$PATH" \
  ${DV_ON_TERMINAL:+on_terminal} /bin/bash "$DOTVAULT" "$@" </dev/null
}

# gives a command a terminal as its output; DV_ON_TERMINAL=1 runs dv through it
on_terminal() {
  case "$(uname -s)" in
    Darwin) script -q /dev/null "$@" ;;
    *) script -qec "$(printf '%q ' "$@")" /dev/null ;;
  esac
}

set_config() {
  local vault="$1" key="$2" value="$3"
  { grep -v "^$key=" "$vault/config"; printf '%s=%s\n' "$key" "$value"; } > "$vault/config.tmp"
  mv "$vault/config.tmp" "$vault/config"
}

# a vault with this manifest (printf escapes allowed), fast key derivation
# and, if a remote is given, an origin. No backup has run yet.
make_vault() {
  local sbox="$1" manifest="$2" remote="${3:-}"
  if [ -n "$remote" ]; then
    dv "$sbox" init --yes --remote "$remote" >/dev/null || fail_scenario "init failed"
  else
    dv "$sbox" init --yes >/dev/null || fail_scenario "init failed"
  fi
  lower_iter "$sbox/vault"
  printf '%b' "$manifest" > "$sbox/vault/manifest"
}

# backup that has to succeed; its output is left in $OUT
OUT=""
must_backup() {
  local sbox="$1" machine="$2"; shift 2
  OUT="$(dv_as "$sbox" "$machine" backup "$@" 2>&1)" || fail_scenario "backup failed: $OUT"
}

# backup that has to be refused with this message
must_refuse() {
  local sbox="$1" machine="$2" message="$3"; shift 3
  OUT="$(dv_as "$sbox" "$machine" backup "$@" 2>&1)" && fail_scenario "backup should have been refused: $OUT"
  assert_contains "$message" "$OUT"
}

# print one file out of the encrypted archive in a vault
secret_content() {
  local vault="$1" name="$2" iter
  iter="$(sed -n 's/^iter=//p' "$vault/vault/secrets.meta")"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter "$iter" -md sha256 \
    -pass "pass:${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}" -in "$vault/vault/secrets.tar.gz.enc" 2>/dev/null \
    | tar -xzOf - "$name"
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

# run one scenario and print its result as a single block, so that the output
# of scenarios running at the same time does not get mixed up.
run_scenario() {
  local num="$1" fn="scenario_$1" out rc started=$SECONDS result
  local name="${NAMES[$num]:-$fn}"
  out="$( ( "$fn" ) 2>&1 )"
  rc=$?
  result="$(printf '[%2s] %s ...' "$num" "$name")"
  case "$rc" in
    0) echo "$result ok" ;;
    77) printf '%s SKIP\n    %s\n' "$result" "${out//$'\n'/$'\n'    }" ;;
    *) printf '%s FAIL\n    %s\n' "$result" "${out//$'\n'/$'\n'    }" ;;
  esac
  echo "$rc $((SECONDS - started))" > "$SANDBOX_ROOT/result.$num"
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

  assert_eq "$bare" "$(git -C "$sbox/vault" remote get-url origin)" "origin should be the given remote"
  grep -q '^REMOTE=' "$sbox/vault/config" && fail_scenario "config still has the unused REMOTE setting"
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

  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore --from failed"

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

  # same for the secret tier, inside folders, and for path patterns
  echo "typed secrets" > "$sbox/home/.ssh/repl_history"
  mkdir -p "$sbox/home/.config/app/cache" "$sbox/home/.config/app/node_modules/x"
  echo keep > "$sbox/home/.config/app/keep"
  echo drop > "$sbox/home/.config/app/cache/blob"
  echo drop > "$sbox/home/.config/app/node_modules/x/index.js"
  echo drop > "$sbox/home/.config/app/local.txt"
  force_openssl_backend "$sbox/vault"
  printf '%b' '[plain]\n.config/app\n[secret]\n.ssh/\n[exclude]\n*_history\n.config/app/cache/\nnode_modules\n.config/app/loc*.txt\n' > "$sbox/vault/manifest"
  must_backup "$sbox" ""
  assert_eq "./.config/app/keep" "$(cd "$sbox/vault/vault/plain" && find . -type f)" "excludes inside a folder"
  secret_content "$sbox/vault" .ssh/repl_history >/dev/null 2>&1 && fail_scenario "excluded file leaked into the secret tier"
  secret_content "$sbox/vault" .ssh/id_ed25519 >/dev/null || fail_scenario "the key itself is missing from the secret tier"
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
  assert_contains "all the same in the vault" "$out" "status should report no drift right after a backup"
  assert_contains "in one archive, " "$out"
  assert_contains "everything is backed up" "$out"

  echo "extra line" >> "$sbox/home/.zshrc"
  echo "more entropy $$" >> "$sbox/home/.ssh/id_ed25519.pub"
  out="$(dv "$sbox" status 2>&1)"
  assert_contains "changed  .zshrc" "$out" "status should detect a changed plain-tier file"
  assert_contains "changed, the next backup encrypts them again" "$out" "status should detect a changed secret-tier file"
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
  seed_basic_home "$sbox/home"
  dv "$sbox" init --yes --remote "$bare" >/dev/null || fail_scenario "A init failed"
  lower_iter "$sbox/vault"
  must_backup "$sbox" ""
  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "B restore --from failed"

  echo "added on B" >> "$sbox/home2/.zshrc"
  must_backup "$sbox" 2
  echo "added on A too" >> "$sbox/home/.gitconfig"
  must_backup "$sbox" ""

  assert_eq "0" "$(git -C "$sbox/vault" rev-list --merges --count HEAD)" "history should be linear"
  local clone="$sbox/check"
  git clone -q -b main "$bare" "$clone"
  grep -q "added on B" "$clone/vault/plain/.zshrc" || fail_scenario "A's backup reverted B's edit"
  grep -q "added on A too" "$clone/vault/plain/.gitconfig" || fail_scenario "A's own edit is missing"

  # freshness warning: B's clone is now behind after A's latest push
  local out
  out="$(dv_as "$sbox" 2 restore --force 2>&1)"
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

  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "gpg-backend restore failed"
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
  mv "$sbox/gitconfig" "$sbox/gitconfig.real"
  cp "$blank_gitconfig" "$sbox/gitconfig"
  out="$(dv "$sbox" init --yes --remote "$bare" 2>&1)"; rc=$?
  mv "$sbox/gitconfig.real" "$sbox/gitconfig"
  assert_ne "0" "$rc" "init with no git identity configured must fail, not silently report success"
  assert_contains "git commit identity is not configured" "$out"
  assert_not_contains "init complete" "$out" "init must not report success when the initial commit could not be made"

  # fixing identity and re-running should now succeed, with nothing half
  # finished in the way
  [ -e "$sbox/vault" ] && fail_scenario "a refused init left a vault directory behind"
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
# 24: a push to a public repo is refused end to end (also when only the push
#     URL is public), and the changed key from the refused run still makes it
#     into the vault
# ---------------------------------------------------------------------------
scenario_24() {
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.ssh"
  echo old-key > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n'
  must_backup "$sbox" ""

  echo new-key > "$sbox/home/.ssh/id"
  git -C "$sbox/vault" remote add origin "$sbox/nowhere.git"
  git -C "$sbox/vault" remote set-url --push origin "git@github.com:acme/public.git"
  printf '#!/bin/sh\nprintf 200\n' > "$sbox/stubs/curl"
  chmod +x "$sbox/stubs/curl"
  export GIT_SSH_COMMAND="sh -c 'echo ssh >> $sbox/ssh.log; exit 1'"
  must_refuse "$sbox" "" "publicly readable"
  assert_not_file "$sbox/ssh.log" "a push was attempted to a public repo"

  printf '#!/bin/sh\nprintf 404\n' > "$sbox/stubs/curl"
  must_backup "$sbox" "" --no-push
  assert_eq "new-key" "$(secret_content "$sbox/vault" .ssh/id)" "the changed key never reached the vault"
  assert_contains " in one archive, " "$(dv "$sbox" status 2>&1 | grep ", unchanged$")"
}

# ---------------------------------------------------------------------------
# 25: commits that could not be pushed go out with the next run, even if
#     nothing changed since
# ---------------------------------------------------------------------------
scenario_25() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  echo a > "$sbox/home/.zshrc"
  make_vault "$sbox" '[plain]\n.zshrc\n' "$bare"
  mv "$bare" "$bare.away"
  must_refuse "$sbox" "" "push failed"
  mv "$bare.away" "$bare"
  must_backup "$sbox" ""
  assert_eq "$(git -C "$sbox/vault" rev-parse HEAD)" "$(git -C "$bare" rev-parse main)" "remote should have the earlier commit"
}

# ---------------------------------------------------------------------------
# 26: folders that are git repos, ignored files and files covered by a
#     .gitattributes all come back byte for byte
# ---------------------------------------------------------------------------
scenario_26() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local app="$sbox/home/.config/app"
  mkdir -p "$app"
  git init -q "$app"
  echo init > "$app/init.lua"
  git -C "$app" add init.lua
  git -C "$app" -c user.name=t -c user.email=t@example.com commit -q -m x
  echo 'local.conf' > "$app/.gitignore"
  echo local > "$app/local.conf"
  printf 'one\r\ntwo\r\n' > "$app/win.ini"
  echo '* text=auto eol=lf' > "$app/.gitattributes"
  echo env > "$sbox/home/.envrc"
  echo '.envrc' > "$sbox/ignore"
  printf '[core]\n  excludesFile = %s\n  autocrlf = input\n' "$sbox/ignore" >> "$sbox/gitconfig"
  make_vault "$sbox" '[plain]\n.config/app/\n.envrc\n' "$bare"
  must_backup "$sbox" ""

  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"
  local f
  for f in .config/app/init.lua .config/app/local.conf .config/app/win.ini .config/app/.gitattributes .envrc; do
    cmp "$sbox/home/$f" "$sbox/home2/$f" || fail_scenario "$f did not survive the round trip"
  done
  [ -e "$sbox/home2/.config/app/.git" ] && fail_scenario ".git internals should not be in the plain tier"
  return 0
}

# ---------------------------------------------------------------------------
# 27: the integrity tag costs a full PBKDF2 to check, and vaults with the
#     older, cheaper tag still open and get upgraded by the next backup
# ---------------------------------------------------------------------------
scenario_27() {
  local sbox; sbox="$(new_sandbox)"
  local pass="${DOTVAULT_PASSPHRASE:-correct-horse-battery-staple}"
  mkdir -p "$sbox/home/.ssh"
  echo key > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n'
  must_backup "$sbox" ""
  local meta="$sbox/vault/vault/secrets.meta" enc="$sbox/vault/vault/secrets.tar.gz.enc" salt key
  grep -q '^format=2$' "$meta" || fail_scenario "new vaults should use format 2"
  salt="$(sed -n 's/^mac_salt=//p' "$meta")"
  key="$(openssl enc -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 -S "$salt" -P -pass "pass:$pass" </dev/null | sed -n 's/^key *= *//p')"
  assert_eq "$(openssl dgst -sha256 -mac HMAC -macopt "hexkey:$key" -r "$enc" | cut -d' ' -f1)" \
    "$(sed -n 's/^mac_value=//p' "$meta")" "tag should be HMAC-SHA256 under a PBKDF2 key"

  # rewrite it the way 0.1.0 did
  salt="00112233445566778899aabbccddeeff"
  key="$(printf '%s:dotvault-mac-v1:%s' "$pass" "$salt" | openssl dgst -sha256 -r | cut -d' ' -f1)"
  printf 'format=1\nbackend=openssl\niter=10000\nmac_salt=%s\nmac_value=%s\n' "$salt" \
    "$(openssl dgst -sha256 -mac HMAC -macopt "hexkey:$key" -r "$enc" | cut -d' ' -f1)" > "$meta"
  git -C "$sbox/vault" -c user.name=t -c user.email=t@example.com commit -q -am "backup(old): v1"
  assert_contains "blob OK, 1 files" "$(dv "$sbox" verify 2>&1)" "a format 1 vault must stay readable"
  must_backup "$sbox" ""
  grep -q '^format=2$' "$meta" || fail_scenario "backup should upgrade a format 1 vault"
  assert_contains "blob OK, 1 files" "$(dv "$sbox" verify 2>&1)"

  sed 's/^format=2/format=9/' "$meta" > "$meta.tmp" && mv "$meta.tmp" "$meta"
  assert_contains "update dotvault" "$(dv "$sbox" verify 2>&1)" "a newer format should say so"
}

# ---------------------------------------------------------------------------
# 28: manifest mistakes stop the run instead of moving files to the wrong
#     tier; trailing comments (as in the README and the generated manifest)
#     are comments
# ---------------------------------------------------------------------------
scenario_28() {
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.docker" "$sbox/home/.aws" "$sbox/home/.config/kitty"
  echo auth > "$sbox/home/.docker/config.json"
  echo creds > "$sbox/home/.aws/credentials"
  echo font > "$sbox/home/.config/kitty/kitty.conf"
  echo hash > "$sbox/home/a #b"
  echo z > "$sbox/home/.zshrc"
  dv "$sbox" init --yes >/dev/null || fail_scenario "init failed"
  lower_iter "$sbox/vault"

  # enabling a suggested entry is just removing its "#"
  sed 's/^#\.aws/.aws/' "$sbox/vault/manifest" > "$sbox/m" && mv "$sbox/m" "$sbox/vault/manifest"
  must_backup "$sbox" ""
  assert_eq "creds" "$(secret_content "$sbox/vault" .aws/credentials)" "uncommented .aws/ entry"

  # shellcheck disable=SC2016 # the backquotes delimit the README's code block
  sed -n '/^\[plain\]$/,/^```$/p' "$HERE/../README.md" | sed '/^```$/,$d' > "$sbox/vault/manifest"
  echo g > "$sbox/home/.gitconfig"
  must_backup "$sbox" ""
  assert_file "$sbox/vault/vault/plain/.config/kitty/kitty.conf" "the README's example manifest"

  printf '%s\n' '[plain]' 'a \#b' > "$sbox/vault/manifest"
  must_backup "$sbox" ""
  assert_file "$sbox/vault/vault/plain/a #b" "escaped #"

  local head; head="$(git -C "$sbox/vault" rev-parse HEAD)"
  printf '[plain]\n.zshrc\n[secrets]\n.docker/\n' > "$sbox/vault/manifest"
  must_refuse "$sbox" "" "line 3: unknown section [secrets]"
  printf '.zshrc\n[plain]\n' > "$sbox/vault/manifest"
  must_refuse "$sbox" "" "comes before any [section]"
  printf '[plain]\n../outside\n' > "$sbox/vault/manifest"
  must_refuse "$sbox" "" "'..' is not allowed"
  assert_eq "$head" "$(git -C "$sbox/vault" rev-parse HEAD)" "a bad manifest must not produce a commit"
}

# ---------------------------------------------------------------------------
# 29: listing a file as secret keeps it out of a plain folder around it
# ---------------------------------------------------------------------------
scenario_29() {
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.config/tool"
  echo sesame > "$sbox/home/.config/tool/auth"
  echo theme > "$sbox/home/.config/tool/theme"
  make_vault "$sbox" '[plain]\n.config/\n[secret]\n.config/tool/auth\n'
  must_backup "$sbox" ""
  assert_contains "both plain and secret" "$OUT"
  assert_not_file "$sbox/vault/vault/plain/.config/tool/auth"
  assert_file "$sbox/vault/vault/plain/.config/tool/theme"
  assert_eq "sesame" "$(secret_content "$sbox/vault" .config/tool/auth)"
  git -C "$sbox/vault" log --all -p | grep -q sesame && fail_scenario "secret content reached readable history"
  assert_contains "all the same in the vault" "$(dv "$sbox" status 2>&1)" "status should agree with backup"
}

# ---------------------------------------------------------------------------
# 30: leak-scan: more credential shapes, no false alarm on ordinary words or
#     variable references, and a way to accept a file
# ---------------------------------------------------------------------------
scenario_30() {
  local sbox; sbox="$(new_sandbox)"
  local a36 a40 line
  a36="$(printf 'a%.0s' $(seq 1 36))"
  a40="$(printf 'b%.0s' $(seq 1 40))"
  make_vault "$sbox" '[plain]\n.rc\n'
  for line in "gho_$a36" "aws_secret_access_key = $a40" "//r.example/:_password=Zm9vYmFy" \
      "//r.example/:_authToken=3f2b1c9a-1111-2222" "url = https://bob:hunter22@git.example/x" \
      'user = "bob:hunter22"' "export DB_PASSWORD=hunter22hunter22" "key: sk-${a36}"; do
    printf '%s\n' "$line" > "$sbox/home/.rc"
    must_refuse "$sbox" "" "leak-scan found likely secrets"
    assert_contains ".rc (line 1)" "$OUT"
    assert_not_contains "hunter22" "$OUT" "the report must not print the secret"
  done
  # shellcheck disable=SC2016 # literal $ is the point
  printf '%s\n' "alias t=task-management-dashboard-cli" '//r.example/:_authToken=${NPM_TOKEN}' \
    'export API_TOKEN=$(pass show api/token)' 'url = ssh://git@host.example:22/x' > "$sbox/home/.rc"
  must_backup "$sbox" ""

  echo "gho_$a36" > "$sbox/home/.rc"
  must_refuse "$sbox" "" "[scan-ignore]"
  printf '[plain]\n.rc\n[scan-ignore]\n.rc\n' > "$sbox/vault/manifest"
  must_backup "$sbox" ""
}

# ---------------------------------------------------------------------------
# 31: backing up a new machine before restoring anything on it does not
#     empty the vault
# ---------------------------------------------------------------------------
scenario_31() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  mkdir -p "$sbox/home/.ssh" "$sbox/home2/.ssh"
  echo key > "$sbox/home/.ssh/id"
  echo z > "$sbox/home/.zshrc"
  make_vault "$sbox" '[plain]\n.zshrc\n.vimrc\n[secret]\n.ssh/\n' "$bare"
  must_backup "$sbox" ""

  dv_as "$sbox" 2 init --from "$bare" >/dev/null || fail_scenario "init --from failed"
  must_backup "$sbox" 2
  assert_contains ".zshrc" "$OUT" "should say which vault files this machine lacks"
  assert_contains "keeping the ones in the vault" "$OUT"
  echo "new-machine" > "$sbox/home2/.ssh/known_hosts"
  must_refuse "$sbox" 2 "never restored"

  local clone="$sbox/check"
  git clone -q -b main "$bare" "$clone"
  assert_file "$clone/vault/plain/.zshrc" "plain files must survive"
  assert_eq "key" "$(secret_content "$clone" .ssh/id)" "secrets must survive"
}

# ---------------------------------------------------------------------------
# 32: two machines: edits to different files both survive, edits to the same
#     file stop instead of silently picking one
# ---------------------------------------------------------------------------
scenario_32() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  mkdir -p "$sbox/home/.ssh"
  echo k0 > "$sbox/home/.ssh/id"
  echo z0 > "$sbox/home/.zshrc"
  echo v0 > "$sbox/home/.vimrc"
  make_vault "$sbox" '[plain]\n.zshrc\n.vimrc\n[secret]\n.ssh/\n' "$bare"
  must_backup "$sbox" ""
  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"

  # A edits, B (which touched nothing) runs its scheduled backup - twice, as
  # the second run is where a wrongly advanced baseline would show
  echo z1 > "$sbox/home/.zshrc"
  echo kA > "$sbox/home/.ssh/idA"
  must_backup "$sbox" ""
  must_backup "$sbox" 2
  must_backup "$sbox" 2
  assert_eq "z1" "$(git -C "$bare" show main:vault/plain/.zshrc)" "B reverted A's edit"
  assert_contains "newer in the vault  .zshrc" "$(dv_as "$sbox" 2 status 2>&1)"

  # B edits another file: both survive. B edits the same file: stop.
  echo v1 > "$sbox/home2/.vimrc"
  must_backup "$sbox" 2
  assert_eq "z1 v1" "$(git -C "$bare" show main:vault/plain/.zshrc) $(git -C "$bare" show main:vault/plain/.vimrc)"
  echo zB > "$sbox/home2/.zshrc"
  must_refuse "$sbox" 2 "changed both on this machine and in the vault"
  assert_eq "z1" "$(cat "$sbox/vault2/vault/plain/.zshrc")" "a refused backup must leave the vault as committed"

  # B adds a key: stop, restore brings A's in, then both are there
  echo z1 > "$sbox/home2/.zshrc"
  echo kB > "$sbox/home2/.ssh/idB"
  must_refuse "$sbox" 2 "restore --only secrets"
  dv_as "$sbox" 2 restore --only secrets --force >/dev/null || fail_scenario "restore --only secrets failed"
  must_backup "$sbox" 2
  assert_eq "kA kB" "$(secret_content "$sbox/vault2" .ssh/idA) $(secret_content "$sbox/vault2" .ssh/idB)"

  # --force settles a clash in favour of the machine it runs on
  echo zA2 > "$sbox/home/.zshrc"
  dv "$sbox" restore --only secrets --force >/dev/null
  must_backup "$sbox" "" --force
  echo zB2 > "$sbox/home2/.zshrc"
  must_refuse "$sbox" 2 "changed both"
  must_backup "$sbox" 2 --force
  assert_eq "zB2" "$(git -C "$bare" show main:vault/plain/.zshrc)"
}

# ---------------------------------------------------------------------------
# 33: manifest edits on two machines are merged when they can be; a real
#     clash stops without conflict markers. Same after working offline.
# ---------------------------------------------------------------------------
scenario_33() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local f
  for f in a b c d e x y; do echo "$f" > "$sbox/home/.$f"; done
  make_vault "$sbox" '[plain]\n.a\n.b\n.c\n.d\n.e\n' "$bare"
  must_backup "$sbox" ""
  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"

  printf '[plain]\n.x\n.a\n.b\n.c\n.d\n.e\n' > "$sbox/vault/manifest"
  must_backup "$sbox" ""
  echo y > "$sbox/home2/.y"
  printf '[plain]\n.a\n.b\n.c\n.d\n.e\n.y\n' > "$sbox/vault2/manifest"
  must_backup "$sbox" 2
  assert_eq "[plain] .x .a .b .c .d .e .y" "$(git -C "$bare" show main:manifest | tr '\n' ' ' | sed 's/ $//')" "both manifest edits"
  assert_eq "x y" "$(git -C "$bare" show main:vault/plain/.x) $(git -C "$bare" show main:vault/plain/.y)"

  # clash: both change the same line
  must_backup "$sbox" ""
  printf '[plain]\n.x\n.a\n.b\n.c\n.d\n.e\n.fromA\n' > "$sbox/vault/manifest"
  must_backup "$sbox" ""
  printf '[plain]\n.x\n.a\n.b\n.c\n.d\n.e\n.fromB\n' > "$sbox/vault2/manifest"
  must_refuse "$sbox" 2 "edited both here and on another machine: manifest"
  grep -q '<<<<' "$sbox/vault2/manifest" && fail_scenario "conflict markers in the manifest"
  grep -q '^\.fromB$' "$sbox/vault2/manifest" || fail_scenario "the local manifest edit was lost"
  must_backup "$sbox" 2 --force

  # both edit while B is offline: B's commits cannot be replayed as they are,
  # but different files still both survive
  must_backup "$sbox" "" || true
  echo offline-c > "$sbox/home2/.c"
  must_backup "$sbox" 2 --no-push
  echo offline-c2 > "$sbox/home2/.c"
  must_backup "$sbox" 2 --no-push
  echo from-a > "$sbox/home/.b"
  must_backup "$sbox" ""
  must_backup "$sbox" 2
  assert_eq "from-a offline-c2" "$(git -C "$bare" show main:vault/plain/.b) $(git -C "$bare" show main:vault/plain/.c)"
  assert_eq "0" "$(git -C "$sbox/vault2" rev-list --merges --count HEAD)" "history should stay linear"
}

# ---------------------------------------------------------------------------
# 34: symlinks are backed up as what they point at, in both tiers; links that
#     are not followed are named
# ---------------------------------------------------------------------------
scenario_34() {
  local sbox; sbox="$(new_sandbox)"
  local home="$sbox/home"
  mkdir -p "$home/dots/kitty" "$home/dots/ssh" "$home/.config/app"
  echo netrc > "$home/dots/netrc"
  echo conf > "$home/dots/kitty/kitty.conf"
  echo key > "$home/dots/ssh/id"
  ln -s dots/netrc "$home/.netrc"
  ln -s dots/ssh "$home/.ssh"
  ln -s ../dots/kitty "$home/.config/kitty"
  ln -s ../../dots/netrc "$home/.config/app/linked"
  ln -s ../../dots/kitty "$home/.config/app/folder"
  ln -s nowhere "$home/.config/app/broken"
  make_vault "$sbox" '[plain]\n.config/kitty\n.config/app/\n[secret]\n.netrc\n.ssh/\n'
  must_backup "$sbox" ""
  assert_file "$sbox/vault/vault/plain/.config/kitty/kitty.conf"
  assert_eq "netrc" "$(cat "$sbox/vault/vault/plain/.config/app/linked")"
  assert_contains "skipping symlinked folder" "$OUT"
  assert_contains "skipping broken symlink" "$OUT"
  assert_eq "netrc" "$(secret_content "$sbox/vault" .netrc)"

  # restoring through a symlinked ~/.ssh works and keeps the link
  echo changed > "$home/dots/ssh/id"
  dv "$sbox" restore --force >/dev/null || fail_scenario "restore into a symlinked .ssh failed"
  [ -L "$home/.ssh" ] || fail_scenario ".ssh should still be a symlink"
  assert_eq "key" "$(cat "$home/dots/ssh/id")"
}

# ---------------------------------------------------------------------------
# 35: no [secret] entries left -> archive removed; entries whose files are
#     just missing -> archive kept
# ---------------------------------------------------------------------------
scenario_35() {
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.ssh"
  echo key > "$sbox/home/.ssh/id"
  echo z > "$sbox/home/.zshrc"
  make_vault "$sbox" '[plain]\n.zshrc\n[secret]\n.ssh/\n'
  must_backup "$sbox" ""
  mv "$sbox/home/.ssh" "$sbox/home/elsewhere"
  must_backup "$sbox" ""
  assert_file "$sbox/vault/vault/secrets.tar.gz.enc" "missing files must not delete the archive"
  printf '[plain]\n.zshrc\n' > "$sbox/vault/manifest"
  must_backup "$sbox" ""
  assert_not_file "$sbox/vault/vault/secrets.tar.gz.enc"
  assert_not_file "$sbox/vault/vault/secrets.meta"
}

# ---------------------------------------------------------------------------
# 36: a relative vault path works everywhere, and a vault inside a backed-up
#     folder does not copy itself
# ---------------------------------------------------------------------------
scenario_36() {
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.config"
  echo a > "$sbox/home/.config/a"
  cd "$sbox/home" || fail_scenario "cd"
  dv "$sbox" init --yes --dir .config/vault >/dev/null || fail_scenario "init with a relative --dir failed"
  local vault="$sbox/home/.config/vault" out
  assert_dir "$vault/.git"
  printf '[plain]\n.config/\n' > "$vault/manifest"
  out="$(dv "$sbox" backup --dir ./.config/vault 2>&1)" || fail_scenario "backup failed: $out"
  dv "$sbox" backup --dir .config/vault >/dev/null || fail_scenario "second backup failed"
  assert_eq "./.config/a" "$(cd "$vault/vault/plain" && find . -type f)" "vault copied itself"
  assert_contains "$vault" "$(dv "$sbox" schedule install --print --dir .config/vault 2>&1)" "scheduled path must be absolute"
}

# ---------------------------------------------------------------------------
# 37: schedule on Linux: works with an empty crontab, keeps other jobs,
#     escapes %, and rejects times cron or launchd would choke on
# ---------------------------------------------------------------------------
scenario_37() {
  local sbox; sbox="$(new_sandbox)"
  make_vault "$sbox" '[plain]\n'
  printf '#!/bin/sh\necho Linux\n' > "$sbox/stubs/uname"
  cat > "$sbox/stubs/crontab" <<EOF
#!/bin/sh
if [ "\$1" = "-l" ]; then
  [ -s "$sbox/tab" ] || { echo "no crontab" >&2; exit 1; }
  cat "$sbox/tab"
else
  cat > "$sbox/tab.new" && mv "$sbox/tab.new" "$sbox/tab"
fi
EOF
  chmod +x "$sbox/stubs/uname" "$sbox/stubs/crontab"

  dv "$sbox" schedule install >/dev/null || fail_scenario "install into an empty crontab failed"
  dv "$sbox" schedule install >/dev/null || fail_scenario "reinstall failed"
  assert_eq "1" "$(grep -c '# dotvault$' "$sbox/tab")" "exactly one entry"
  echo '0 1 * * * other # dotvault-unrelated' >> "$sbox/tab"
  dv "$sbox" schedule install >/dev/null || fail_scenario "install next to another job failed"
  grep -q 'dotvault-unrelated' "$sbox/tab" || fail_scenario "another job was removed"
  dv "$sbox" schedule uninstall >/dev/null || fail_scenario "uninstall failed"
  assert_eq "0 1 * * * other # dotvault-unrelated" "$(cat "$sbox/tab")"

  mv "$sbox/vault" "$sbox/va%ult"
  assert_contains 'va\%ult' "$(dv "$sbox" schedule install --print --dir "$sbox/va%ult" 2>&1)"
  mv "$sbox/va%ult" "$sbox/vault"
  set_config "$sbox/vault" SCHEDULE_HOUR 09
  assert_contains "0 9 * * *" "$(dv "$sbox" schedule install --print 2>&1)"
  local bad
  for bad in 9am 24 -1 '*/2' ''; do
    set_config "$sbox/vault" SCHEDULE_HOUR "$bad"
    assert_contains "SCHEDULE_HOUR" "$(dv "$sbox" schedule install 2>&1)" "SCHEDULE_HOUR=$bad should be rejected"
  done
}

# ---------------------------------------------------------------------------
# 38: private plain files stay private, on a new machine and over an
#     existing file
# ---------------------------------------------------------------------------
scenario_38() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  echo private > "$sbox/home/.private"
  echo normal > "$sbox/home/.normal"
  echo tool > "$sbox/home/.tool"
  chmod 600 "$sbox/home/.private"
  chmod 644 "$sbox/home/.normal"
  chmod 755 "$sbox/home/.tool"
  make_vault "$sbox" '[plain]\n.private\n.normal\n.tool\n' "$bare"
  must_backup "$sbox" ""
  mkdir -p "$sbox/home2"
  echo mine > "$sbox/home2/.normal"
  chmod 600 "$sbox/home2/.normal"
  ( umask 022; dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null ) || fail_scenario "restore failed"
  assert_perm "$sbox/home2/.private" 600
  assert_perm "$sbox/home2/.normal" 600
  assert_perm "$sbox/home2/.tool" 755
}

# ---------------------------------------------------------------------------
# 39: a file that cannot be read is named, in either tier
# ---------------------------------------------------------------------------
scenario_39() {
  [ "$(id -u)" -ne 0 ] || skip_scenario "root can read everything"
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.ssh"
  echo k > "$sbox/home/.ssh/locked"
  echo p > "$sbox/home/.plain"
  chmod 000 "$sbox/home/.ssh/locked"
  make_vault "$sbox" '[plain]\n.plain\n[secret]\n.ssh/\n'
  must_refuse "$sbox" "" ".ssh/locked"
  chmod 600 "$sbox/home/.ssh/locked"
  chmod 000 "$sbox/home/.plain"
  must_refuse "$sbox" "" "    .plain"
  chmod 600 "$sbox/home/.plain"
}

# ---------------------------------------------------------------------------
# 40: a signal ends the run, cleans up and releases the lock; a failed
#     scheduled run sends a notification
# ---------------------------------------------------------------------------
scenario_40() {
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.ssh"
  echo k > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n'
  cat > "$sbox/stubs/gzip" <<EOF
#!/bin/sh
touch "$sbox/in-gzip"
sleep 1
PATH=/usr/bin:/bin exec gzip "\$@"
EOF
  chmod +x "$sbox/stubs/gzip"
  local head pid rc i=0
  head="$(git -C "$sbox/vault" rev-parse HEAD)"
  HOME="$sbox/home" DOTVAULT_DIR="$sbox/vault" DOTVAULT_PASSPHRASE=x GIT_CONFIG_GLOBAL="$sbox/gitconfig" \
    GIT_CONFIG_SYSTEM=/dev/null PATH="$sbox/stubs:$PATH" /bin/bash "$DOTVAULT" backup >/dev/null 2>&1 </dev/null &
  pid=$!
  while [ ! -e "$sbox/in-gzip" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
  kill -TERM "$pid"
  wait "$pid"; rc=$?
  assert_exit 143 "$rc" "SIGTERM"
  assert_eq "$head" "$(git -C "$sbox/vault" rev-parse HEAD)" "nothing should be committed after SIGTERM"
  [ -d "$sbox/vault/.state/lock" ] && fail_scenario "lock left behind"
  assert_eq "" "$(find "$sbox/vault/.state/tmp" -type f)" "temp files left behind"
  rm "$sbox/stubs/gzip"

  : > "$sbox/stub.log"
  echo '[oops]' > "$sbox/vault/manifest"
  must_refuse "$sbox" "" "unknown section" --quiet
  assert_eq "" "$(cat "$sbox/stub.log")" "no notification without --notify"
  must_refuse "$sbox" "" "unknown section" --quiet --notify
  grep -qE '^(osascript|notify-send) .*Backup failed' "$sbox/stub.log" || fail_scenario "no notification sent"
}

# ---------------------------------------------------------------------------
# 41: losing most of the vault at once needs --force
# ---------------------------------------------------------------------------
scenario_41() {
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.config/app"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "$i" > "$sbox/home/.config/app/$i"; done
  echo z > "$sbox/home/.zshrc"
  make_vault "$sbox" '[plain]\n.zshrc\n.config/app/\n'
  must_backup "$sbox" ""
  mv "$sbox/home/.config" "$sbox/home/unmounted"
  must_refuse "$sbox" "" "would delete 12 of 13 files"
  assert_file "$sbox/vault/vault/plain/.config/app/1"
  must_backup "$sbox" "" --force
  assert_not_file "$sbox/vault/vault/plain/.config/app/1"
}

# ---------------------------------------------------------------------------
# 42: the public-remote check recognises the same repo however it is spelled
# ---------------------------------------------------------------------------
scenario_42() {
  local sbox; sbox="$(new_sandbox)"
  local log="$sbox/probe.log" url
  # shellcheck disable=SC2016 # these are scripts, to be expanded when they run
  printf '#!/bin/sh\nfor a; do case "$a" in https*) echo "$a" >> "%s" ;; esac; done\nprintf 200\n' "$log" > "$sbox/stubs/curl"
  # shellcheck disable=SC2016
  printf '#!/bin/sh\n[ "$1" = "-G" ] || exit 1\ncase "$2" in work) echo "hostname github.com" ;; *) echo "hostname $2" ;; esac\n' > "$sbox/stubs/ssh"
  chmod +x "$sbox/stubs/curl" "$sbox/stubs/ssh"
  {
    echo 'warn() { :; }'
    sed -n '/^anon_https_readable()/,/^die_public_remote()/p' "$DOTVAULT" | sed '$d'
    # shellcheck disable=SC2016
    echo 'remote_is_public "$1"'
  } > "$sbox/probe.sh"
  for url in https://github.com/o/r https://github.com/o/r/ https://GitHub.com/o/r.git git@GitHub.com:o/r.git \
      git@github.com:/o/r.git git@work:o/r.git ssh://git@work/o/r.git ssh://git@ssh.github.com:443/o/r.git; do
    : > "$log"
    PATH="$sbox/stubs:$PATH" /bin/bash "$sbox/probe.sh" "$url" || fail_scenario "$url was not recognised as public"
    assert_eq "https://github.com/o/r.git/info/refs?service=git-upload-pack" "$(cat "$log")" "$url"
  done
  : > "$log"
  PATH="$sbox/stubs:$PATH" /bin/bash "$sbox/probe.sh" "git@nas:o/r.git" && fail_scenario "a private host is not a public forge"
  assert_eq "" "$(cat "$log")" "a private host must not be probed"
}

# ---------------------------------------------------------------------------
# 43: restore: all or nothing when a path is blocked, --only, pruning, no
#     access token on screen
# ---------------------------------------------------------------------------
scenario_43() {
  local sbox; sbox="$(new_sandbox)"
  local home="$sbox/home" out i
  mkdir -p "$home/.ssh"
  echo key > "$home/.ssh/id"
  echo a > "$home/.a"
  echo b > "$home/.b"
  make_vault "$sbox" '[plain]\n.a\n.b\n[secret]\n.ssh/\n'
  must_backup "$sbox" ""
  out="$(dv "$sbox" restore --dry-run 2>&1)"
  assert_contains "overwritten files (backed up first): 0" "$out" "identical files are not overwritten"
  assert_contains "already up to date: 3" "$out"

  echo local > "$home/.a"
  rm "$home/.b"
  mkdir "$home/.b"
  out="$(dv "$sbox" restore --force 2>&1)" && fail_scenario "restore over a folder should be refused"
  assert_contains ".b - a folder is in the way" "$out"
  assert_eq "local" "$(cat "$home/.a")" "nothing may be written when a path is blocked"
  rmdir "$home/.b"

  rm -r "$home/.ssh" "$home/.a"
  dv "$sbox" restore --force --only plain >/dev/null || fail_scenario "--only plain failed"
  assert_file "$home/.a"
  assert_not_file "$home/.ssh/id" "--only plain restored a secret"
  rm "$home/.a"
  dv "$sbox" restore --force --only secrets >/dev/null || fail_scenario "--only secrets failed"
  assert_file "$home/.ssh/id"
  assert_not_file "$home/.a" "--only secrets restored a plain file"

  for i in 1 2 3 4 5 6 7; do mkdir "$sbox/vault/.state/restore-backup-2020010${i}T000000Z"; done
  dv "$sbox" restore --force >/dev/null || fail_scenario "restore failed"
  assert_eq "5" "$(find "$sbox/vault/.state" -maxdepth 1 -name 'restore-backup-*' | wc -l | tr -d ' ')" "old restore backups"
  [ -d "$sbox/vault/.state/restore-backup-20200107T000000Z" ] || fail_scenario "pruning must keep the newest"

  out="$(dv_as "$sbox" 3 restore --from "https://SECRETTOKEN@127.0.0.1:1/o/r.git" --force 2>&1)"
  assert_contains "https://***@127.0.0.1" "$out"
  assert_not_contains "SECRETTOKEN" "$out" "access token on screen"
}

# ---------------------------------------------------------------------------
# 44: a mistyped passphrase never re-encrypts the vault; `pass change` does
#     it on purpose, `pass test` tells whether the configured one fits
# ---------------------------------------------------------------------------
# with the given backend
passphrase_drill() {
  local backend="$1" out
  local sbox; sbox="$(new_sandbox)"
  mkdir -p "$sbox/home/.ssh"
  echo key > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n'
  set_config "$sbox/vault" ENCRYPTION_BACKEND "$backend"
  DOTVAULT_PASSPHRASE=right must_backup "$sbox" ""
  echo key2 > "$sbox/home/.ssh/id2"
  DOTVAULT_PASSPHRASE=typo must_refuse "$sbox" "" "does not open the existing vault"
  assert_contains "blob OK, 1 files" "$(DOTVAULT_PASSPHRASE=right dv "$sbox" verify 2>&1)" "$backend"
  DOTVAULT_PASSPHRASE=right must_backup "$sbox" ""

  out="$(DOTVAULT_PASSPHRASE=typo DOTVAULT_NEW_PASSPHRASE=new dv "$sbox" pass change 2>&1)" \
    && fail_scenario "$backend: pass change must need the current passphrase"
  out="$(DOTVAULT_PASSPHRASE=right DOTVAULT_NEW_PASSPHRASE=new dv "$sbox" pass change 2>&1)" \
    || fail_scenario "$backend: pass change failed: $out"
  assert_contains "blob OK, 2 files" "$(DOTVAULT_PASSPHRASE=new dv "$sbox" verify 2>&1)" "$backend"
  DOTVAULT_PASSPHRASE=right dv "$sbox" verify >/dev/null 2>&1 && fail_scenario "$backend: the old passphrase still works"
  DOTVAULT_PASSPHRASE=new must_backup "$sbox" ""
  assert_contains "secret tier unchanged" "$OUT" "$backend: changing the passphrase is not a changed secret"
  assert_contains "opens this vault" "$(DOTVAULT_PASSPHRASE=new dv "$sbox" pass test 2>&1)"
  assert_contains "does not open this vault" "$(DOTVAULT_PASSPHRASE=right dv "$sbox" pass test 2>&1)"
}
scenario_44() { passphrase_drill openssl; }
scenario_53() {
  command -v gpg >/dev/null 2>&1 || skip_scenario "gpg not installed"
  passphrase_drill gpg
}

# ---------------------------------------------------------------------------
# 54: changing the passphrase on a machine that is behind
# ---------------------------------------------------------------------------
scenario_54() {
  local out sbox
  # changing it on a machine that is behind takes the newer secrets along
  sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  mkdir -p "$sbox/home/.ssh"
  echo k0 > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n' "$bare"
  DOTVAULT_PASSPHRASE=right must_backup "$sbox" ""
  DOTVAULT_PASSPHRASE=right dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"
  echo k1 > "$sbox/home2/.ssh/id"
  DOTVAULT_PASSPHRASE=right must_backup "$sbox" 2
  out="$(DOTVAULT_PASSPHRASE=right DOTVAULT_NEW_PASSPHRASE=new dv "$sbox" pass change 2>&1)" || fail_scenario "pass change failed: $out"
  DOTVAULT_PASSPHRASE=new must_backup "$sbox" ""
  assert_eq "k1" "$(DOTVAULT_PASSPHRASE=new secret_content "$sbox/vault" .ssh/id)" "the other machine's newer key"
  assert_eq "$(git -C "$sbox/vault" rev-parse HEAD)" "$(git -C "$bare" rev-parse main)" "the new passphrase should reach the remote"
}

# ---------------------------------------------------------------------------
# 45: PASSPHRASE_CMD from somebody else's commit is not executed unasked;
#     the user's own setting keeps working unattended
# ---------------------------------------------------------------------------
scenario_45() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local out
  mkdir -p "$sbox/home/.ssh"
  echo key > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n' "$bare"
  set_config "$sbox/vault" PASSPHRASE_CMD "echo x >> $sbox/ran; echo from-cmd"
  must_backup "$sbox" ""
  assert_contains "blob OK" "$(DOTVAULT_PASSPHRASE=wrong dv "$sbox" verify 2>&1)" "own command should be used"
  must_backup "$sbox" ""

  rm "$sbox/ran"
  out="$(DOTVAULT_PASSPHRASE=from-cmd dv_as "$sbox" 2 restore --from "$bare" --force 2>&1)" || fail_scenario "restore failed: $out"
  assert_contains "wants to run a command" "$out"
  assert_not_file "$sbox/ran" "a cloned vault's command was executed"
  assert_file "$sbox/home2/.ssh/id" "restore should go on with the other passphrase sources"

  # a command that arrives later, by a push, on a machine that has always
  # used the default one
  sbox="$(new_sandbox)"
  bare="$(sandbox_bare "$sbox")"
  mkdir -p "$sbox/home/.ssh"
  echo key > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n' "$bare"
  must_backup "$sbox" ""
  git clone -q -b main "$bare" "$sbox/intruder"
  set_config "$sbox/intruder" PASSPHRASE_CMD "echo x >> $sbox/ran; echo from-cmd"
  git -C "$sbox/intruder" -c user.name=i -c user.email=i@example.com commit -q -am "tweak"
  git -C "$sbox/intruder" push -q origin main
  echo key2 > "$sbox/home/.ssh/id2"
  must_backup "$sbox" ""
  assert_contains "wants to run a command" "$OUT"
  assert_not_file "$sbox/ran" "a command somebody else pushed was executed"
}

# ---------------------------------------------------------------------------
# 46: status names files the next backup deletes, and --exit-code is usable
#     from scripts
# ---------------------------------------------------------------------------
scenario_46() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local rc
  echo a > "$sbox/home/.a"
  echo b > "$sbox/home/.b"
  make_vault "$sbox" '[plain]\n.a\n.b\n' "$bare"
  must_backup "$sbox" ""
  dv "$sbox" status --exit-code >/dev/null 2>&1; rc=$?
  assert_exit 0 "$rc" "nothing pending"
  rm "$sbox/home/.b"
  assert_contains "deleted  .b" "$(dv "$sbox" status 2>&1)"
  dv "$sbox" status --exit-code >/dev/null 2>&1; rc=$?
  assert_exit 2 "$rc" "a pending deletion"
  must_backup "$sbox" "" --no-push
  dv "$sbox" status --exit-code >/dev/null 2>&1; rc=$?
  assert_exit 2 "$rc" "an unpushed commit"
}

# ---------------------------------------------------------------------------
# 47: Keychain: the passphrase is never an argument (visible in `ps`), and
#     characters Keychain would hand back changed are refused
# ---------------------------------------------------------------------------
scenario_47() {
  local sbox; sbox="$(new_sandbox)"
  local out
  printf '#!/bin/sh\necho Darwin\n' > "$sbox/stubs/uname"
  cat > "$sbox/stubs/security" <<EOF
#!/bin/bash
echo "\$*" >> "$sbox/argv.log"
case "\$1" in
  -i) read -r line; hex="\${line##* -X }"; printf '%b\n' "\$(printf '%s' "\$hex" | sed 's/../\\\\x&/g')" > "$sbox/item" ;;
  find-generic-password) [ -f "$sbox/item" ] && cat "$sbox/item" ;;
esac
EOF
  chmod +x "$sbox/stubs/uname" "$sbox/stubs/security"
  pass_set() {
    printf '%s\n%s\n' "$1" "$1" | HOME="$sbox/home" DOTVAULT_DIR="$sbox/vault" PATH="$sbox/stubs:$PATH" \
      GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null /bin/bash "$DOTVAULT" pass set 2>&1
  }
  # shellcheck disable=SC2016 # quotes, backslash and $ on purpose
  local tricky='pa"ss \$word'
  out="$(pass_set "$tricky")" || fail_scenario "pass set failed: $out"
  assert_eq "$tricky" "$(cat "$sbox/item")"
  grep -q 'pa"ss' "$sbox/argv.log" && fail_scenario "passphrase was passed as an argument"
  out="$(pass_set 'café')" && fail_scenario "a passphrase Keychain cannot return unchanged must be refused"
  assert_contains "plain ASCII" "$out"

  mkdir -p "$sbox/home/.ssh"
  echo key > "$sbox/home/.ssh/id"
  make_vault "$sbox" '[secret]\n.ssh/\n'
  must_backup "$sbox" ""
  out="$(pass_set 'something else')" && fail_scenario "pass set must not store a passphrase that does not fit the vault"
  assert_contains "pass change" "$out"
}

# ---------------------------------------------------------------------------
# 48: interactive init: staying local is possible, end of input is not silent
# ---------------------------------------------------------------------------
scenario_48() {
  command -v python3 >/dev/null 2>&1 || skip_scenario "python3 not installed (used to fake a terminal)"
  local sbox; sbox="$(new_sandbox)"
  local out
  printf '#!/bin/sh\nexit 1\n' > "$sbox/stubs/gh"
  printf '#!/bin/sh\necho Linux\n' > "$sbox/stubs/uname"
  chmod +x "$sbox/stubs/gh" "$sbox/stubs/uname"
  cat > "$sbox/tty.py" <<'EOF'
import os, pty, select, signal, sys, time
keys = sys.argv[1].encode().decode("unicode_escape").encode()
pid, fd = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["/bin/bash", sys.argv[2], "init"])
out, sent, done, end = b"", False, False, time.time() + 15
while time.time() < end:
    if select.select([fd], [], [], 0.2)[0]:
        try:
            data = os.read(fd, 4096)
        except OSError:
            data = b""
        if not data:
            done = True
            break
        out += data
    if not sent and b"stay local: " in out:
        os.write(fd, keys)
        sent = True
sys.stdout.write(out.decode(errors="replace"))
if not done:
    # still waiting for something this test does not know: fail, don't hang
    os.kill(pid, signal.SIGKILL)
status = os.waitpid(pid, 0)[1]
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 1)
EOF
  on_tty() {
    HOME="$sbox/home" DOTVAULT_DIR="$sbox/vault" PATH="$sbox/stubs:$PATH" \
      GIT_CONFIG_GLOBAL="$sbox/gitconfig" GIT_CONFIG_SYSTEM=/dev/null python3 -I "$sbox/tty.py" "$1" "$DOTVAULT" 2>&1
  }
  out="$(on_tty '\x04')" && fail_scenario "end of input should not succeed: $out"
  assert_contains "nothing was created" "$out"
  [ -e "$sbox/vault" ] && fail_scenario "vault created without an answer"
  out="$(on_tty '\n')" || fail_scenario "Enter should create a local vault: $out"
  assert_contains "init complete" "$out"
  assert_eq "" "$(git -C "$sbox/vault" remote)" "no remote expected"
}

# ---------------------------------------------------------------------------
# 49: odd file names survive backup, status, another machine's newer version
#     and restore
# ---------------------------------------------------------------------------
scenario_49() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local dir="$sbox/home/.config/odd" name out
  mkdir -p "$dir/sub dir" "$dir/sub" "$sbox/home/.ssh"
  # shellcheck disable=SC2016 # a literal $HOME is one of the odd names
  for name in 'two  spaces' ' leading' '-dash' 'quote"d' "it's" 'back\\slash' 'star*' 'q?[a]' '#hash' '$HOME' 'ünï' $'tab\there' \
      'sub dir/x' 'sub/y' 'sub.z' 'sub-a'; do
    printf 'v1 of %s\n' "$name" > "$dir/$name"
  done
  echo s > "$sbox/home/.ssh/-odd \"key\""
  make_vault "$sbox" '[plain]\n.config/odd/\n[secret]\n.ssh/\n' "$bare"
  must_backup "$sbox" ""
  dv "$sbox" status --exit-code >/dev/null 2>&1 || fail_scenario "status sees changes right after a backup: $(dv "$sbox" status 2>&1)"
  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"
  diff -r "$sbox/home/.config" "$sbox/home2/.config" || fail_scenario "restored files differ"
  assert_eq "s" "$(cat "$sbox/home2/.ssh/-odd \"key\"")"

  # A changes all of them; B, which changed nothing, keeps A's versions
  for name in "$dir"/* "$dir/sub/y" "$dir/sub dir/x"; do [ -f "$name" ] && echo v2 >> "$name"; done
  must_backup "$sbox" ""
  must_backup "$sbox" 2
  diff -r "$sbox/home/.config" "$sbox/vault2/vault/plain/.config" || fail_scenario "B did not keep A's versions"
  assert_eq "$(git -C "$sbox/vault" rev-parse HEAD)" "$(git -C "$bare" rev-parse main)" "B had nothing to push"
  dv_as "$sbox" 2 restore --force >/dev/null || fail_scenario "second restore failed"
  diff -r "$sbox/home/.config" "$sbox/home2/.config" || fail_scenario "files differ after the second restore"
  out="$(dv_as "$sbox" 2 restore --dry-run 2>&1)"
  assert_contains "already up to date: 17" "$out"
}

# ---------------------------------------------------------------------------
# 50: the number of programs started does not grow with the number of files
# ---------------------------------------------------------------------------
scenario_50() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local cmd real i=0 step count
  mkdir -p "$sbox/home/.config/many"
  while [ $i -lt 200 ]; do echo "$i" > "$sbox/home/.config/many/$i"; i=$((i+1)); done
  make_vault "$sbox" '[plain]\n.config/many/\n' "$bare"
  for cmd in git cp cmp mkdir rm chmod grep sed cat awk find dirname openssl; do
    real="$(command -v "$cmd")"
    printf '#!/bin/sh\necho %s >> "%s/calls"\nexec "%s" "$@"\n' "$cmd" "$sbox" "$real" > "$sbox/stubs/$cmd"
    chmod +x "$sbox/stubs/$cmd"
  done
  for step in "first backup" "backup again" "status" "restore onto a new machine" "restore again" "backup, all newer in the vault"; do
    : > "$sbox/calls"
    case "$step" in
      "first backup"|"backup again") must_backup "$sbox" "" ;;
      status) dv "$sbox" status >/dev/null 2>&1 || fail_scenario "status failed" ;;
      "restore onto a new machine") dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed" ;;
      "restore again") dv_as "$sbox" 2 restore --force >/dev/null || fail_scenario "restore failed" ;;
      *)
        for i in "$sbox/home/.config/many"/*; do echo more >> "$i"; done
        must_backup "$sbox" ""
        : > "$sbox/calls"
        must_backup "$sbox" 2
        assert_contains ".config/many/199" "$OUT"
        ;;
    esac
    count="$(wc -l < "$sbox/calls" | tr -d ' ')"
    [ "$count" -lt 150 ] || fail_scenario "$step started $count programs for 200 files"
  done
}

# ---------------------------------------------------------------------------
# 51: a lock left by a crashed run is taken over, decrypted leftovers are
#     removed; the lock of a live run or of another machine is respected
# ---------------------------------------------------------------------------
scenario_51() {
  local sbox; sbox="$(new_sandbox)"
  local state="$sbox/vault/.state" dead
  echo a > "$sbox/home/.a"
  make_vault "$sbox" '[plain]\n.a\n'
  sh -c 'exit 0' & dead=$!
  wait "$dead"

  mkdir "$state/lock"
  echo "$$ $(hostname)" > "$state/lock/owner"
  must_refuse "$sbox" "" "appears to be running"
  echo "$dead some-other-machine" > "$state/lock/owner"
  must_refuse "$sbox" "" "appears to be running"
  echo "$dead $(hostname)" > "$state/lock/owner"
  echo "decrypted" > "$state/tmp/secrets.tar.$dead"
  must_backup "$sbox" ""
  assert_contains "ended without cleaning up" "$OUT"
  assert_not_file "$state/tmp/secrets.tar.$dead" "leftovers of the crashed run"
  [ -d "$state/lock" ] && fail_scenario "lock left behind"
  must_backup "$sbox" ""
  assert_not_contains "ended without cleaning up" "$OUT"
}

# ---------------------------------------------------------------------------
# 52: scheduled runs try again when the network is not there yet
# ---------------------------------------------------------------------------
scenario_52() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local git; git="$(command -v git)"
  echo a > "$sbox/home/.a"
  make_vault "$sbox" '[plain]\n.a\n' "$bare"
  # network "comes back" on the second attempt of each command
  cat > "$sbox/stubs/git" <<EOF
#!/bin/sh
case "\$1" in
  fetch|push)
    if [ ! -e "$sbox/\$1.failed" ]; then touch "$sbox/\$1.failed"; exit 128; fi ;;
esac
exec "$git" "\$@"
EOF
  # shellcheck disable=SC2016 # expanded when the stand-in runs
  printf '#!/bin/sh\necho "$1" >> "%s"\n' "$sbox/sleeps" > "$sbox/stubs/sleep"
  chmod +x "$sbox/stubs/git" "$sbox/stubs/sleep"
  must_backup "$sbox" "" --quiet --notify
  assert_eq "$(git -C "$sbox/vault" rev-parse HEAD)" "$(git -C "$bare" rev-parse main)" "backup should have been pushed"
  assert_eq "2" "$(wc -l < "$sbox/sleeps" | tr -d ' ')" "one pause per failed command"

  # somebody at the terminal gets the answer right away
  rm "$sbox/fetch.failed" "$sbox/sleeps"
  must_backup "$sbox" ""
  assert_contains "offline or fetch failed" "$OUT"
  assert_not_file "$sbox/sleeps" "an interactive run should not wait"
}

# ---------------------------------------------------------------------------
# 55: the vault repo explains itself, and dotvault never replaces a README
#     somebody wrote
# ---------------------------------------------------------------------------
scenario_55() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local vault="$sbox/vault" f cmd head
  for f in a b; do echo "$f" > "$sbox/home/.$f"; done
  make_vault "$sbox" '[plain]\n.a\n.b\n[secret]\n.key\n' "$bare"
  echo hush > "$sbox/home/.key"
  force_openssl_backend "$vault"
  git -C "$vault" cat-file -e HEAD:README.md 2>/dev/null || fail_scenario "init should commit a README.md"
  must_backup "$sbox" ""
  assert_contains "restore --from" "$(git -C "$bare" show main:README.md)"
  assert_not_contains "$bare" "$(cat "$vault/README.md")"

  # the recovery command it gives has to work without dotvault
  cmd="$(grep '^openssl enc -d ' "$vault/README.md" | sed 's/ | tar .*//; s/-iter [0-9]*/-iter 10000/')"
  [ -n "$cmd" ] || fail_scenario "no recovery command in the README"
  assert_eq "hush" "$(cd "$vault" && eval "$cmd -pass pass:correct-horse-battery-staple" | tar -xzOf - .key)" "recovery command"

  # missing: written again. Edited, emptied or under another name: left alone.
  rm "$vault/README.md"
  must_backup "$sbox" ""
  assert_contains "restore --from" "$(git -C "$bare" show main:README.md)"
  head="$(git -C "$vault" rev-parse HEAD)"
  must_backup "$sbox" ""
  assert_eq "$head" "$(git -C "$vault" rev-parse HEAD)" "nothing changed, so no commit"
  : > "$vault/README.md"
  must_backup "$sbox" ""
  assert_eq "" "$(git -C "$bare" show main:README.md)" "an emptied README stays empty"
  git -C "$vault" mv README.md readme.txt
  must_backup "$sbox" ""
  assert_eq "readme.txt" "$(git -C "$bare" ls-tree --name-only main | grep -i readme)"
  git -C "$vault" mv readme.txt README.md
  echo mine > "$vault/README.md"
  must_backup "$sbox" ""
  assert_eq "mine" "$(git -C "$bare" show main:README.md)"
}

# ---------------------------------------------------------------------------
# 56: a README from another machine or from the git host is kept
# ---------------------------------------------------------------------------
scenario_56() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local vault="$sbox/vault" f
  for f in a b; do echo "$f" > "$sbox/home/.$f"; done
  make_vault "$sbox" '[plain]\n.a\n.b\n' "$bare"
  echo mine > "$vault/README.md"
  must_backup "$sbox" ""

  # a second machine whose commits cannot be replayed keeps that README
  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"
  echo b2 > "$sbox/home2/.b"; must_backup "$sbox" 2 --no-push
  echo b3 > "$sbox/home2/.b"; must_backup "$sbox" 2 --no-push
  rm "$sbox/vault2/README.md"
  echo a2 > "$sbox/home/.a"; echo "mine, edited" > "$vault/README.md"
  must_backup "$sbox" ""
  must_backup "$sbox" 2
  assert_eq "mine, edited" "$(git -C "$bare" show main:README.md)" "deleted here, edited there"

  # both edited the same line: not worth stopping a backup for
  must_backup "$sbox" ""
  echo "from one" > "$vault/README.md"; must_backup "$sbox" ""
  echo "from two" > "$sbox/vault2/README.md"; must_backup "$sbox" 2
  assert_contains "README.md" "$OUT"
  assert_eq "from two" "$(git -C "$bare" show main:README.md)"
  assert_eq "from one" "$(git -C "$bare" show main~1:README.md)" "the other version stays in the history"

  # a repo that was created with a README on the host
  sbox="$(new_sandbox)"
  bare="$(sandbox_bare "$sbox")"
  git init -q "$sbox/web"
  echo "# from the host" > "$sbox/web/README.md"
  git -C "$sbox/web" add README.md
  GIT_CONFIG_GLOBAL="$sbox/gitconfig" git -C "$sbox/web" commit -q -m "Initial commit"
  git -C "$sbox/web" push -q "$bare" HEAD:main
  echo a > "$sbox/home/.a"
  make_vault "$sbox" '[plain]\n.a\n' "$bare"
  must_backup "$sbox" ""
  assert_eq "# from the host" "$(git -C "$bare" show main:README.md)"
  assert_eq "a" "$(git -C "$bare" show main:vault/plain/.a)"
}

# ---------------------------------------------------------------------------
# runner
# ---------------------------------------------------------------------------

ALL_SCENARIOS="0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59"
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
NAMES[24]="public remote: push refused, changed key not lost"
NAMES[25]="unpushed commits go out with the next run"
NAMES[26]="nested repos, ignored files, line endings round-trip"
NAMES[27]="integrity tag costs PBKDF2; old vaults upgrade"
NAMES[28]="manifest mistakes stop the run; comments work"
NAMES[29]="secret inside a plain folder stays secret"
NAMES[30]="leak-scan: more formats, fewer false alarms"
NAMES[31]="backup before restore keeps the vault"
NAMES[32]="two machines: no silent overwrites"
NAMES[33]="two machines: manifest merges, offline work"
NAMES[34]="symlinks: content backed up in both tiers"
NAMES[35]="secret archive removed only on purpose"
NAMES[36]="relative vault path; vault inside a backed-up folder"
NAMES[37]="schedule on Linux: crontab handling, times"
NAMES[38]="private files stay private"
NAMES[39]="unreadable files are named"
NAMES[40]="signals end the run; failure notification"
NAMES[41]="mass deletion needs --force"
NAMES[42]="public check: every spelling of a forge URL"
NAMES[43]="restore: blocked paths, --only, pruning, tokens"
NAMES[44]="passphrase typo; pass change; pass test (openssl)"
NAMES[45]="cloned PASSPHRASE_CMD is not run unasked"
NAMES[46]="status: deletions and --exit-code"
NAMES[47]="Keychain: not in ps, ASCII only"
NAMES[48]="interactive init: local-only and end of input"
NAMES[49]="odd file names survive everything"
NAMES[50]="work does not grow with the number of files"
NAMES[51]="lock of a crashed run is taken over"
NAMES[52]="scheduled runs retry the network"
NAMES[53]="passphrase typo; pass change; pass test (gpg)"
NAMES[54]="pass change takes another machine's secrets along"
scenario_57() {
  local sbox; sbox="$(new_sandbox)"
  local esc=$'\033' out
  echo a > "$sbox/home/.a"
  make_vault "$sbox" '[plain]\n.a\n.gone\n'

  # captured or logged, as in a scheduled run: the same words, no color codes
  must_backup "$sbox" ""
  assert_contains "==> " "$OUT"
  assert_contains "!! manifest entry matched nothing on disk: .gone" "$OUT"
  assert_not_contains "$esc" "$OUT" "backup output that is not a terminal"
  out="$(dv_as "$sbox" 2 status 2>&1)" && fail_scenario "status without a vault should fail"
  assert_contains "ERROR: no vault" "$out"
  assert_not_contains "$esc" "$out" "error output that is not a terminal"

  # the rest needs a terminal, which not every machine can hand out
  case "$(on_terminal /bin/sh -c '[ -t 1 ] && [ -t 2 ] && echo is-a-terminal' </dev/null 2>&1)" in
    *is-a-terminal*) ;;
    *) return 0 ;;
  esac

  out="$(NO_COLOR='' TERM=xterm DV_ON_TERMINAL=1 dv "$sbox" backup 2>&1)" || fail_scenario "backup on a terminal failed: $out"
  assert_contains "${esc}[1;34m==>${esc}[0m " "$out" "info on a terminal"
  assert_contains "${esc}[1;33m!!${esc}[0m manifest entry" "$out" "warning on a terminal"
  out="$(NO_COLOR='' TERM=xterm DV_ON_TERMINAL=1 dv_as "$sbox" 2 status 2>&1)"
  assert_contains "${esc}[1;31mERROR:${esc}[0m no vault" "$out" "error on a terminal"

  out="$(NO_COLOR=1 TERM=xterm DV_ON_TERMINAL=1 dv "$sbox" backup 2>&1)" || fail_scenario "backup with NO_COLOR failed: $out"
  assert_contains "!! manifest entry" "$out"
  assert_not_contains "$esc" "$out" "NO_COLOR is set"
  out="$(NO_COLOR='' TERM=dumb DV_ON_TERMINAL=1 dv "$sbox" backup 2>&1)" || fail_scenario "backup with TERM=dumb failed: $out"
  assert_contains "!! manifest entry" "$out"
  assert_not_contains "$esc" "$out" "TERM is dumb"
}
# ---------------------------------------------------------------------------
# 58: backup says what changed, in which files, and where the result is
# ---------------------------------------------------------------------------
scenario_58() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local esc=$'\033' i out
  mkdir "$sbox/home/.keys"
  echo one > "$sbox/home/.keys/one"; echo two > "$sbox/home/.keys/two"
  printf '1\n2\n3\n' > "$sbox/home/.rc"
  echo old > "$sbox/home/.old"; echo same > "$sbox/home/.same"
  make_vault "$sbox" '[plain]\n.rc\n.old\n.same\n.new\n.many/\n[secret]\n.keys/\n' "$bare"
  force_openssl_backend "$sbox/vault"
  must_backup "$sbox" ""
  assert_contains "first backup of this vault" "$OUT"
  assert_contains "3 files, 15 B: 3 new" "$OUT"
  assert_contains "2 files in one archive" "$OUT"
  assert_contains "on this machine and on origin/main" "$OUT"
  assert_not_contains "Writing objects" "$OUT" "git's own push output"

  printf '1\n2\n3\n4\n5\n' > "$sbox/home/.rc"
  rm "$sbox/home/.old"; echo new > "$sbox/home/.new"
  echo "two, edited" > "$sbox/home/.keys/two"
  touch -t 200001010000 "$sbox/home/.keys/one"
  touch -t 203001010000 "$sbox/home/.keys/two"
  must_backup "$sbox" ""
  assert_contains "last backup: " "$OUT"
  assert_contains "1 new, 1 changed, 1 deleted, 1 unchanged" "$OUT"
  echo "$OUT" | grep -E '^ +changed +\.rc +\+2 +\+\+$' >/dev/null || fail_scenario "no line for .rc: $OUT"
  echo "$OUT" | grep -E '^ +deleted +\.old +-1 +-$' >/dev/null || fail_scenario "no line for .old: $OUT"
  echo "$OUT" | grep -E '^ +new +\.new +\+1 +\+$' >/dev/null || fail_scenario "no line for .new: $OUT"
  assert_contains ".keys/two" "$OUT" "should name the secret file that was modified"
  assert_not_contains ".keys/one" "$OUT" "this secret file was not modified"
  assert_not_contains "two, edited" "$OUT" "the report must not print a secret"

  must_backup "$sbox" ""
  assert_contains "no changes to commit" "$OUT"
  assert_contains "nothing to push" "$OUT"

  # a long list is cut, and says so
  mkdir "$sbox/home/.many"
  i=0; while [ $i -lt 40 ]; do echo "$i" > "$sbox/home/.many/$i"; i=$((i+1)); done
  must_backup "$sbox" "" --no-push
  assert_contains "40 new" "$OUT"
  assert_contains "and 25 more" "$OUT"
  assert_contains "1 commit(s) not pushed yet" "$OUT"
  assert_contains "on this machine only" "$OUT"

  # another machine hears whose commits it just got
  must_backup "$sbox" ""
  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"
  echo more >> "$sbox/home/.same"
  must_backup "$sbox" ""
  must_backup "$sbox" 2
  assert_contains "1 new commit(s) from the remote" "$OUT"

  # a failed push still shows everything git had to say
  printf '#!/bin/sh\necho "the server says no" >&2\nexit 1\n' > "$bare/hooks/pre-receive"
  chmod +x "$bare/hooks/pre-receive"
  echo more >> "$sbox/home/.same"
  must_refuse "$sbox" "" "the server says no"
  assert_contains "push failed" "$OUT"
  rm "$bare/hooks/pre-receive"

  must_backup "$sbox" "" --quiet
  assert_eq "!! manifest entry matched nothing on disk: .old" "$OUT" "--quiet leaves only warnings"

  case "$(on_terminal /bin/sh -c '[ -t 1 ] && [ -t 2 ] && echo is-a-terminal' </dev/null 2>&1)" in
    *is-a-terminal*) ;;
    *) return 0 ;;
  esac
  printf '1\nchanged\n' > "$sbox/home/.rc"
  out="$(NO_COLOR='' TERM=xterm DV_ON_TERMINAL=1 dv "$sbox" backup 2>&1)" || fail_scenario "backup on a terminal failed: $out"
  assert_contains "${esc}[32m+${esc}[0m${esc}[31m----${esc}[0m" "$out" "added lines green, removed lines red"
}
# ---------------------------------------------------------------------------
# 59: status sums up and names the command to run next, and every command is
#     colored on a terminal and free of color codes everywhere else
# ---------------------------------------------------------------------------
scenario_59() {
  local sbox; sbox="$(new_sandbox)"
  local bare; bare="$(sandbox_bare "$sbox")"
  local esc=$'\033' out cmd rc
  mkdir "$sbox/home/.keys"
  echo one > "$sbox/home/.keys/one"
  echo a > "$sbox/home/.a"; echo b > "$sbox/home/.b"; echo c > "$sbox/home/.c"
  make_vault "$sbox" '[plain]\n.a\n.b\n.c\n.new*\n.d/\n[secret]\n.keys/\n' "$bare"
  out="$(dv "$sbox" status 2>&1)"
  assert_contains "no backup yet" "$out"
  assert_contains "nothing pushed yet" "$out"
  must_backup "$sbox" ""
  dv_as "$sbox" 2 restore --from "$bare" --force >/dev/null || fail_scenario "restore failed"

  out="$(dv "$sbox" status 2>&1)"
  assert_contains "✓ 3 files, all the same in the vault" "$out"
  assert_contains "✓ in sync with origin/main" "$out"
  assert_contains "==> everything is backed up" "$out"
  assert_not_contains "→" "$out" "nothing left to do"

  # the manifest is part of the backup too
  echo '# edited' >> "$sbox/vault/manifest"
  out="$(dv "$sbox" status --exit-code 2>&1)"; rc=$?
  assert_exit 2 "$rc" "an edited manifest is pending"
  assert_contains "were edited since the last backup" "$out"
  must_backup "$sbox" ""

  # a file that would stop the next backup (root can read everything)
  if [ "$(id -u)" -ne 0 ]; then
    echo x > "$sbox/home/.new1"; chmod 000 "$sbox/home/.new1"
    out="$(dv "$sbox" status --exit-code 2>&1)"; rc=$?
    assert_exit 2 "$rc" "a file that cannot be read"
    assert_contains "==> the next backup will fail" "$out"
    rm -f "$sbox/home/.new1"
  fi

  # changed here: every file named, with a count, and one thing to run
  mkdir "$sbox/home/.d"
  echo x > "$sbox/home/.d/"$'esc\033[31mape'
  echo more >> "$sbox/home/.a"; rm "$sbox/home/.b"
  echo more >> "$sbox/home/.keys/one"
  touch -t 203001010000 "$sbox/home/.keys/one"
  out="$(dv "$sbox" status 2>&1)"
  assert_contains "! 3 files: 1 new, 1 changed, 1 deleted, 1 unchanged" "$out"
  assert_contains "      changed  .a" "$out"
  assert_contains "      deleted  .b" "$out"
  assert_contains "      new      .d/esc?[31mape" "$out" "control characters in a file name"
  assert_contains "modified since the last encryption:" "$out"
  assert_contains "      .keys/one" "$out"
  assert_contains "==> backup needed" "$out"
  assert_contains "dotvault backup" "$out"

  must_backup "$sbox" "" --no-push
  assert_contains "==> push needed" "$(dv "$sbox" status 2>&1)"
  must_backup "$sbox" ""

  # changed on the other machine only, then on both
  out="$(dv_as "$sbox" 2 status 2>&1)"
  assert_contains "new commit(s) from other machines" "$out"
  assert_contains "==> restore needed" "$out"
  assert_contains "pull --ff-only" "$out"
  must_backup "$sbox" 2
  echo other >> "$sbox/home2/.a"
  out="$(dv_as "$sbox" 2 status 2>&1)"
  assert_contains "changed in both places  .a" "$out"
  assert_contains "==> conflict" "$out"
  assert_contains "dotvault restore --only plain" "$out"

  # the terminal check decides, not the command
  for cmd in "help" "version" "status" "verify" "restore --dry-run" "restore --force" "pass test" "schedule status" "schedule install --print"; do
    # shellcheck disable=SC2086 # a command and its options
    out="$(NO_COLOR='' TERM=xterm dv "$sbox" $cmd 2>&1)" || fail_scenario "$cmd failed: $out"
    assert_not_contains "$esc" "$out" "$cmd, not on a terminal"
  done
  case "$(on_terminal /bin/sh -c '[ -t 1 ] && [ -t 2 ] && echo is-a-terminal' </dev/null 2>&1)" in
    *is-a-terminal*) ;;
    *) return 0 ;;
  esac
  for cmd in "help" "status" "verify" "restore --dry-run" "restore --force" "pass test" "schedule status"; do
    # shellcheck disable=SC2086
    out="$(NO_COLOR='' TERM=xterm DV_ON_TERMINAL=1 dv "$sbox" $cmd 2>&1)" || fail_scenario "$cmd failed: $out"
    assert_contains "${esc}[" "$out" "$cmd on a terminal"
    # shellcheck disable=SC2086
    out="$(NO_COLOR=1 TERM=xterm DV_ON_TERMINAL=1 dv "$sbox" $cmd 2>&1)" || fail_scenario "$cmd failed: $out"
    assert_not_contains "$esc" "$out" "$cmd with NO_COLOR"
  done
  out="$(NO_COLOR='' TERM=xterm DV_ON_TERMINAL=1 dv_as "$sbox" 3 status 2>&1)"
  assert_contains "Create one:  ${esc}[1mdotvault init" "$out" "the command to run stands out in an error"
}
NAMES[55]="vault README: added when missing, never replaced"
NAMES[56]="vault README: other machines and the git host"
NAMES[57]="colors only on a terminal"
NAMES[58]="backup reports what changed and where it is stored"
NAMES[59]="every command: same style, next step, no stray colors"

if [ -n "$WORKER_ROOT" ]; then
  run_scenario "$1"
  exit 0
fi

TO_RUN="${*:-$ALL_SCENARIOS}"
for n in $TO_RUN; do
  if ! declare -f "scenario_$n" >/dev/null 2>&1; then
    echo "no such scenario: $n" >&2
    exit 2
  fi
done
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}"

echo "dotvault e2e suite - $DOTVAULT"
echo "bash: $(/bin/bash --version | sed -n 1p), $JOBS at a time"
echo

# shellcheck disable=SC2086 # one word per scenario number
printf '%s\n' $TO_RUN | E2E_WORKER_ROOT="$SANDBOX_ROOT" xargs -P "$JOBS" -n 1 /bin/bash "$HERE/e2e.sh"

# a worker that died without reporting counts as failed
passed=0 failed="" skipped=0
for n in $TO_RUN; do
  rc=""
  read -r rc _ 2>/dev/null < "$SANDBOX_ROOT/result.$n" || true
  case "$rc" in
    0) passed=$((passed + 1)) ;;
    77) skipped=$((skipped + 1)) ;;
    *) failed="$failed $n" ;;
  esac
done

echo
echo "passed: $passed  failed: $(echo "$failed" | wc -w | tr -d " ")  skipped: $skipped  (${SECONDS}s)"
[ -z "$failed" ] || { echo "failed scenarios:$failed"; exit 1; }
