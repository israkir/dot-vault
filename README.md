# dot-vault

Your laptop dies, or gets stolen, or just gets replaced. Now you're on a fresh machine at 11pm trying to remember which `.zshrc` aliases you actually use, digging through Time Machine for an SSH key that let you into a server you haven't touched in a year, and re-typing the same `.gitconfig` you've typed a dozen times before. None of it is hard. All of it is tedious, and tedious is exactly the kind of thing that doesn't get done until the moment you're stuck without it.

Setting up a new machine - or a VM, or a container, or a box you're handed for two days - shouldn't mean reconstructing your environment from memory and scattered backups. It should be: clone a repo, run one command, done.

`dot-vault` is a zero-dependency backup/restore tool for SSH keys, shell profiles, dotfiles, and terminal configs. One bash script, no language runtime, no package manager - just tools already on your Mac or Linux box (`bash`, `git`, `tar`, `gzip`, `openssl`, `grep`, `find`, `sed`, `awk`).

**This repo is the tool** and is meant to be public. Your actual dotfiles and keys never live here - `dotvault init` creates a separate **private** vault repo of your own that holds your data.

## Install

`dotvault` handles your SSH keys. Before running someone else's script against them, read it - it's one file, no minified bundle, no build step to hide behind: [`dotvault`](dotvault).

Clone this repo and put `dotvault` on your `PATH`. `~/.local/bin` needs no `sudo` and exists (or is easy to create and add to `PATH`) on both Intel and Apple Silicon Macs and on Linux; `/usr/local/bin` works too but may need `sudo` and, on newer Apple Silicon Macs, may not exist by default.

```sh
git clone https://github.com/israkir/dot-vault.git
cd dot-vault
mkdir -p ~/.local/bin
ln -s "$PWD/dotvault" ~/.local/bin/dotvault
# make sure ~/.local/bin is on PATH (add to your shell rc if not)
```

Or skip the clone and just grab the one file (read it first!):

```sh
mkdir -p ~/.local/bin
curl -fL -o ~/.local/bin/dotvault https://raw.githubusercontent.com/israkir/dot-vault/main/dotvault
chmod +x ~/.local/bin/dotvault
```

Requires bash (3.2+, the version macOS ships), git, tar, gzip, grep, find, sed, and awk - all standard on macOS and any mainstream Linux distro - plus openssl, which is mandatory (it's also used for hashing/HMAC/change-detection even when the `gpg` encryption backend is selected). `gpg` is an optional extra, only needed if you set `ENCRYPTION_BACKEND=gpg` (or for a vault that already uses it). Nothing else to install.

## Quickstart

Your vault is a **separate private git repo** you own (not this public tool repo). Use your real GitHub username — never paste docs placeholders like `you/…`.

```sh
# Easiest: interactive setup (detects your GitHub user; can create the private repo with gh)
dotvault init

# Or, after creating an empty PRIVATE repo yourself (no README/license/gitignore):
dotvault init --remote git@github.com:YOUR_GITHUB_USER/dotvault.git

# Review the generated manifest, then back up
$EDITOR ~/.dotvault/manifest
dotvault backup
```

`init` scans your `$HOME` for common dotfiles (`.zshrc`, `.gitconfig`, `.config/kitty/`, `.ssh/`, etc.), writes a manifest with what it found active and what's common-but-missing commented out, and creates the vault's git repo. Nothing is pushed until you run `backup`.

If you already pointed origin at a bad placeholder URL, fix it:

```sh
cd ~/.dotvault
git remote set-url origin git@github.com:YOUR_GITHUB_USER/dotvault.git
```

## New machine bootstrap

This is the one chicken-and-egg problem worth calling out: your vault repo is private, and normally you'd clone it over SSH - but your SSH keys are *inside* the vault you're trying to clone.

1. On GitHub, create a **fine-grained personal access token** scoped read-only to just your vault repo.
2. Clone over HTTPS using that token:
   ```sh
   dotvault restore --from https://<token>@github.com/YOUR_GITHUB_USER/dotvault.git
   ```
   (or `git clone` it yourself into `~/.dotvault` and run `dotvault restore`)
3. `dotvault restore` decrypts and writes your SSH keys into `~/.ssh` with correct permissions (700/600/644), and the rest of your dotfiles into `$HOME`.
4. Now that your real keys are in place, switch the vault's remote to SSH and delete/revoke the temporary token:
   ```sh
   cd ~/.dotvault && git remote set-url origin git@github.com:YOUR_GITHUB_USER/dotvault.git
   ```

**Do step 4 promptly.** Until you do, the token is sitting in plaintext in `~/.dotvault/.git/config` (git stores the full `https://<token>@...` remote URL there). That's an unavoidable side effect of the HTTPS-token bootstrap itself, not a bug - it's exactly why step 1 says to scope the token read-only to just this one repo, and why step 4 exists. The token also ends up in your shell history; `dotvault` itself never prints it.

## Commands

| Command | What it does |
|---|---|
| `dotvault init [--dir D] [--remote URL] [--from URL] [--yes]` | Create a new vault (interactive remote setup if `--remote` omitted), or clone an existing one (`--from`). |
| `dotvault backup [--no-push] [--force] [--quiet] [--notify]` | Rebuild the readable tier, scan for leaked secrets, re-encrypt the secret tier if it changed, commit, push (including earlier commits that could not be pushed). `--force` settles conflicts with another machine in favour of this one and allows deleting most of the vault. `--notify` shows a desktop notification on failure. |
| `dotvault restore [--from URL] [--dry-run] [--force] [--only plain\|secrets]` | Verify, decrypt, and write files back into `$HOME`. Lists what it will do and asks first; `--force` skips the question. |
| `dotvault status [--exit-code]` | Show what differs between `$HOME`, the vault and the remote, and which command to run next. With `--exit-code`, exits 2 if a backup, restore or push is pending. |
| `dotvault verify` | Prove the secret tier is decryptable without touching `$HOME` (integrity check + listing). |
| `dotvault pass set` | Store your vault passphrase in the macOS Keychain (or get guidance on Linux). |
| `dotvault pass change` | Re-encrypt the secret tier with a new passphrase. Reads the new one from `DOTVAULT_NEW_PASSPHRASE` when there is no terminal. |
| `dotvault pass test` | Check that the configured passphrase opens the vault. |
| `dotvault schedule install\|uninstall\|status` | Set up a daily automatic backup (launchd on macOS, cron on Linux). |
| `dotvault version` | Print the version number. |
| `dotvault help` | Show usage. |

`backup` reports each step, and ends with where your files are now:

```
==> [2/5] Readable files - stored as they are, so git can show every change
    64 files, 412 KB: 1 new, 2 changed, 1 deleted, 61 unchanged
      new      .config/wezterm/server_picker.lua  +285         ++++++++++++++++++++++++
      changed  .tmux.conf                         +85          ++++++++
      changed  .zshrc                             +2 -30       +---
      deleted  .inputrc                           -1           -
...
==> backup complete in 6s
    readable  64 files, 412 KB: 1 new, 2 changed, 1 deleted, 61 unchanged
    secret    14 files in one archive, 111 KB, re-encrypted
    stored    on this machine and on origin/main (d1d1d9e)
```

The bars show added (`+`) and removed (`-`) lines, biggest change first, at most 15 files. "Modified since the last encryption" goes by file dates, so it can name a secret file that was saved without a real change. `--quiet` prints warnings and errors only.

`status` shows what is pending without changing anything, and ends with what to run next:

```
==> status of laptop against /Users/alice/.dotvault
    last backup: 3 days ago (d1d1d9e), 41 in the history
==> Readable files
    ! 64 files: 1 new, 1 changed, 1 deleted, 62 unchanged
      new      .config/kitty/theme.conf
      changed  .zshrc
      deleted  .inputrc
==> Secret files
    ✓ 14 files in one archive, 111 KB, unchanged
    last encrypted 2026-12-20T09:00:04Z on laptop
==> Remote - git@github.com:alice/dotvault.git (main)
    ✓ in sync with origin/main
==> backup needed
    → store what changed here:  dotvault backup
```

All commands use the same marks: `✓` is fine, `!` is worth a look, `✗` is a conflict or a failure, `→` is the next step with the command for it. Green, yellow and red say the same. Colors appear only on a terminal, and never with `NO_COLOR` set or `TERM=dumb`. The wording is meant for people and may change; scripts should use `status --exit-code`.

The vault location resolves as: `--dir <path>` flag > `DOTVAULT_DIR` env var > `~/.dotvault` (default).

## How it's organized

Your vault repo (**not** this one) looks like:

```
~/.dotvault/
  README.md               # how to restore this vault, for whoever opens the repo
  config                  # settings: backend, iterations, schedule, etc.
  manifest                # what to back up
  vault/
    plain/                # readable mirror of your dotfiles - diffable git history
    secrets.tar.gz.enc     # one encrypted archive for everything sensitive
    secrets.meta           # crypto parameters + integrity tag
    plain.private          # which plain files are readable only by you (git does not record that)
  .state/                  # gitignored: lock file, tmp files, logs, restore backups
```

`init` writes the `README.md`, and `backup` adds it to a vault that has none. It covers restoring on a new machine, what to check before restoring onto a server, and how to open the secret archive without `dotvault`. It is yours to edit: an existing README is never replaced. To go without one, leave it empty instead of deleting it.

Two tiers, on purpose: your shell config and editor settings are useful to diff and read in plain git history; your SSH keys and anything else sensitive go into a single encrypted blob instead.

`.state/restore-backup-<timestamp>/` holds a **plaintext** copy of every file a `restore` overwrote (including decrypted secrets like SSH keys), made just before the overwrite. It's how `restore` avoids destroying local edits you hadn't backed up yet. It's gitignored, but it is plaintext on disk - the most recent 5 are kept and older ones are pruned automatically after each successful restore; delete it yourself if you want it gone sooner.

## The manifest

```
[plain]
.zshrc
.gitconfig
.config/kitty/          # a folder, with everything in it

[secret]
.ssh/

[exclude]
*_history
*.sock
.DS_Store
```

`#` starts a comment, on its own line or after a space; write `\#` for a file name that contains ` #`. An unknown section name, an entry before the first section, or a `..` in a path stops the run with the line number, because guessing could put a secret in the readable tier.

- **Excludes** match a file name (`*_history`), a folder name (`node_modules`), or a path relative to `$HOME` (`.config/app/cache/`), in both tiers.
- **A file under both tiers is treated as secret.** You can list `.config/` as plain and `.config/tool/auth` as secret; the latter stays out of the readable tier.
- **`.git` folders are skipped** in the plain tier. The files next to them are backed up, but not that repo's history.
- **Ignore rules don't apply.** What the manifest lists is backed up, whatever a `.gitignore` says.
- **`[scan-ignore]`** is an optional section naming files the leak-scan should not check, for false alarms.

Paths are relative to `$HOME` unless they start with `/`, but **dotvault only backs up paths under `$HOME`** - an absolute path is only valid if it's still under `$HOME` (e.g. `$HOME/.config/foo`). An absolute path that resolves *outside* `$HOME` is a hard error at parse time, naming the offending manifest line, rather than being silently dropped. Shell history files and socket files are excluded by default since they're either useless to back up or actively dangerous (shell history often contains secrets typed on the command line).

`init` finds `.aws/`, `.gnupg/`, and `.netrc` if present but leaves them commented out with a warning - they're long-lived credentials, worth a deliberate decision rather than an automatic one.

**Symlinks:** if a manifest entry is a symlink, or a listed folder contains symlinks to files (a common "dotfiles repo + symlinks into `$HOME`" layout), `backup` stores the symlink's *target content* as a regular file - it dereferences on backup, it doesn't back up the link itself. Symlinks to *folders* found inside a listed folder are not followed; `backup` names them so you can list them separately. On `restore`, that stored content is written back as a regular file, **replacing** the symlink at that path rather than writing through it into whatever it still points at. If you restore onto a machine where `~/.zshrc` is a symlink into a separate dotfiles repo, that repo's file is left untouched; `~/.zshrc` becomes a plain file with the vaulted content. The restore plan (and `--dry-run`) flags these as `<path> (replaces symlink)` so it's never a surprise.

## More than one machine

Point several machines at the same vault with `dotvault init --from <url>` or `dotvault restore --from <url>`. `backup` remembers what this machine last had in common with the vault, and decides per file:

- changed only here: this version goes into the vault
- changed only on another machine: the vault's version stays, and `backup` tells you to run `dotvault restore` to get it
- changed in both places: `backup` stops and names the file. Restore the other version, or keep yours with `dotvault backup --force`

The secret tier is one archive, so it counts as one file: if another machine changed any secret and you did too, run `dotvault restore --only secrets` first, then `backup`. Restoring overwrites files of the same name (after saving a copy, see below) but never deletes your additional ones. Deletions don't travel either: a file you delete on one machine stays in the vault while another still has it. To drop it everywhere, remove it from the manifest.

A new machine that has not restored anything yet cannot empty the vault: files it doesn't have are kept. And if a backup would delete more than half of the plain files (and at least 10), it stops unless you pass `--force`.

## Config

`~/.dotvault/config` is `KEY=VALUE`, one per line, and is **parsed, not sourced**. The one setting that names a command to run is `PASSPHRASE_CMD`. If you cloned the vault and it isn't the default Keychain command, `dotvault` shows you that command and asks before running it for the first time; without a terminal it is skipped with a warning. That way a tampered vault repo can't run code on your machine unnoticed.

| Key | Default | Meaning |
|---|---|---|
| `BRANCH` | `main` | branch to push/pull |
| `ENCRYPTION_BACKEND` | `auto` | `openssl` or `gpg`. `auto` keeps what the vault already uses, and picks `openssl` for a new one |
| `PBKDF2_ITER` | `600000` | PBKDF2 iterations (openssl backend) |
| `PASSPHRASE_CMD` | `security find-generic-password -s dot-vault -w` (macOS) | command whose stdout is your passphrase |
| `AUTO_PUSH` | `yes` | push after a successful commit |
| `ALLOW_PUBLIC_REMOTE` | `no` | allow pushing to a publicly-readable remote |
| `SCHEDULE_HOUR` / `SCHEDULE_MINUTE` | `9` / `0` | daily backup time (0-23 / 0-59) |

Passphrase lookup order: `PASSPHRASE_CMD` → `DOTVAULT_PASSPHRASE` env var (for headless/CI use) → interactive prompt. Never accepted as a CLI argument - that would be visible to anyone running `ps` on the machine.

`backup` checks that the passphrase opens the existing vault before it encrypts anything, so a typo can't lock you out. Use `dotvault pass change` for a new passphrase, then store the new one on your other machines too. On macOS, `pass set` accepts plain ASCII only: the Keychain command-line tool returns anything else (`é`, `ü`, …) in a different form than it was stored.

The remote is whatever `git -C ~/.dotvault remote -v` says; change it with `git remote set-url`.

## Scheduling

```sh
dotvault schedule install   # daily backup at SCHEDULE_HOUR:SCHEDULE_MINUTE
dotvault schedule status
dotvault schedule uninstall
```

Installs a `launchd` agent on macOS (`~/Library/LaunchAgents/com.dotvault.backup.plist`) or a crontab entry on Linux. Logs go to `~/.dotvault/.state/log/`, and a failed run shows a desktop notification (on Linux only if `notify-send` can reach your desktop from cron). A scheduled run tries the network again twice (after 5 and 20 seconds) before giving up, because laptops often wake up offline. If a run was cut off by a crash or power loss, the next one notices, cleans up and carries on. Run `schedule install` again after changing the time or moving the script.

## Threat model

**Protects against:** your git host or its backups being read by someone else, and network eavesdropping in transit. The secret tier is encrypted client-side before it ever leaves your machine - GitHub (or wherever you host the vault) only ever sees ciphertext.

**Does not protect against:** a compromised machine (if someone has a shell on your box while your keys are decrypted or your passphrase is in the Keychain, they have your keys), or a weak/forgotten passphrase. File *names* and contents in the plain tier are readable to anyone who can read the repo. If you forget the passphrase, the secret tier is unrecoverable by design - keep it in a password manager too.

**Git history is forever.** Changing your passphrase re-encrypts going forward but does not unpublish old blobs already pushed. If you suspect a key was compromised, rotate the *key itself* (generate a new SSH key, revoke the old one) rather than relying on git history scrubbing, which is unreliable once something has been pushed to a remote you don't fully control.

**Vaults written by 0.1.0 with the `openssl` backend** carry an integrity tag that let someone holding the blob test passphrase guesses far faster than `PBKDF2_ITER` intends. The next `backup` replaces it, but the old blobs stay in your git history. If your passphrase is short or guessable, run `dotvault pass change` *and* replace the keys in the vault.

Every `backup` scans the plain tier for things that look like private keys or common API token formats (`ghp_...`, AWS access keys, Slack tokens, passwords in URLs, etc.) and refuses to commit if it finds any - misconfiguration (a token pasted into `.zshrc`) is a more realistic failure mode day-to-day than a crypto break. It is a safety net, not a guarantee: it only knows common formats. Every push checks whether the remote is anonymously readable (GitHub, GitLab and Bitbucket only; on other hosts, make sure yourself that the repo is private) and refuses unless you explicitly opt in with `ALLOW_PUBLIC_REMOTE=yes`.

Run `dotvault verify` periodically (e.g. right after `backup`) and consider occasionally doing a real `dotvault restore --from <url>` into a scratch `$HOME` - an untested backup isn't a backup.

## Testing

`tests/e2e.sh` drives the real `dotvault` binary through real backup/restore flows in disposable `mktemp -d` sandboxes and asserts on what actually happened: files, permissions, git commits, exit codes, messages. It's not unit tests - it's scenario drills, each one answering a "does this actually work, and not corrupt anything" question (idempotence, tamper detection, wrong-passphrase handling, leak-scan, the public-remote guard, concurrent runs, restore safety, spaces in paths, multi-machine sync, and more).

Your real `$HOME`, vault, git config, Keychain, launchd, and crontab are never touched - every scenario points `HOME`, `DOTVAULT_DIR`, and git's config files at its own sandbox, puts stand-ins for the Keychain, launchd, crontab and notification commands first on `PATH`, and remotes are local `git init --bare` repos standing in for GitHub. No real network access unless you opt in.

```sh
tests/e2e.sh                         # run everything
tests/e2e.sh 2 4 7                   # run only scenarios 2, 4, and 7
JOBS=1 tests/e2e.sh                  # one at a time instead of one per CPU core
KEEP_SANDBOX=1 tests/e2e.sh 7        # leave the sandbox on disk to inspect
RUN_NETWORK_TESTS=1 tests/e2e.sh 8   # also run the opt-in live-network check
```

Run it before relying on the tool and after changing anything in `dotvault`.

### Real-machine smoke drill

The e2e suite proves the *mechanism* works in a sandbox. Before trusting it with your actual dotfiles, do this once on your real machine - it's non-destructive (no `restore`, no push until the very end):

```sh
dotvault init --remote git@github.com:YOUR_GITHUB_USER/dotvault.git
$EDITOR ~/.dotvault/manifest   # review what got picked up
dotvault backup --no-push      # commit locally, don't push yet
dotvault verify                # prove the secret tier decrypts
dotvault restore --dry-run     # see what a restore would touch - everything should be "already up to date"
dotvault backup                # now push for real
```

## Roadmap / other backup targets

The vault repo's remote is just a git remote, so any git host works today by changing it with `git remote set-url` - GitLab, Bitbucket, Gitea, self-hosted. Beyond git:

- **rclone** (one optional dependency) to push the vault to S3, Google Drive, Dropbox, B2, etc. - the blob is already encrypted before it leaves your machine, so this is mostly a transport choice.
- **rsync/scp** to a NAS or server, or just **Syncthing/a USB drive** - the vault is a plain directory on disk.
- An **age** backend (including hardware-key plugins) for people willing to accept one small dependency in exchange for modern AEAD crypto instead of encrypt-then-MAC over `openssl enc`.

## Why encrypt-then-MAC?

`openssl enc` has no built-in authentication - garbled or tampered ciphertext just decrypts to garbage (or, in adversarial cases, attacker-controlled plaintext) without any error. `dotvault` computes an HMAC-SHA256 over the ciphertext at encrypt time and verifies it *before* attempting to decrypt anything, so corruption or tampering is caught up front instead of surfacing as a confusing `tar` error mid-extract. The HMAC key is derived from your passphrase with the same PBKDF2 cost as the encryption key (and its own salt), so the tag is no shortcut for guessing the passphrase. The `gpg` backend gets the same property for free from its built-in MDC.
