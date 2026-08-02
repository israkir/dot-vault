# dot-vault

Your laptop dies, or gets stolen, or just gets replaced. Now you're on a fresh machine at 11pm trying to remember which `.zshrc` aliases you actually use, digging through Time Machine for an SSH key that let you into a server you haven't touched in a year, and re-typing the same `.gitconfig` you've typed a dozen times before. None of it is hard. All of it is tedious, and tedious is exactly the kind of thing that doesn't get done until the moment you're stuck without it.

Setting up a new machine - or a VM, or a container, or a box you're handed for two days - shouldn't mean reconstructing your environment from memory and scattered backups. It should be: clone a repo, run one command, done.

`dot-vault` is a zero-dependency backup/restore tool for SSH keys, shell profiles, dotfiles, and terminal configs. One bash script, no language runtime, no package manager - just tools already on your Mac or Linux box (`bash`, `git`, `tar`, `gzip`, `openssl`, `grep`, `find`, `sed`).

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
curl -o ~/.local/bin/dotvault https://raw.githubusercontent.com/israkir/dot-vault/main/dotvault
chmod +x ~/.local/bin/dotvault
```

Requires bash (3.2+, the version macOS ships), git, tar, gzip, grep, find, and sed - all standard on macOS and any mainstream Linux distro - plus openssl, which is mandatory (it's also used for hashing/HMAC/change-detection even when the `gpg` encryption backend is selected). `gpg` is an optional extra, only needed if you set `ENCRYPTION_BACKEND=gpg`. Nothing else to install.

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
# set REMOTE= to the same URL in ~/.dotvault/config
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

**Do step 4 promptly.** Until you do, the token is sitting in plaintext in `~/.dotvault/.git/config` (git stores the full `https://<token>@...` remote URL there). That's an unavoidable side effect of the HTTPS-token bootstrap itself, not a bug - it's exactly why step 1 says to scope the token read-only to just this one repo, and why step 4 exists.

## Commands

| Command | What it does |
|---|---|
| `dotvault init [--dir D] [--remote URL] [--from URL] [--yes]` | Create a new vault (interactive remote setup if `--remote` omitted), or clone an existing one (`--from`). |
| `dotvault backup [--no-push] [--quiet]` | Rebuild the readable tier, scan for leaked secrets, re-encrypt the secret tier if it changed, commit, push. |
| `dotvault restore [--from URL] [--dry-run] [--force] [--only plain\|secrets]` | Verify, decrypt, and write files back into `$HOME`. |
| `dotvault status` | Show drift between `$HOME` and the vault, and git ahead/behind. |
| `dotvault verify` | Prove the secret tier is decryptable without touching `$HOME` (integrity check + listing). |
| `dotvault pass set\|test` | Store/check your vault passphrase in the macOS Keychain (or get guidance on Linux). |
| `dotvault schedule install\|uninstall\|status` | Set up a daily automatic backup (launchd on macOS, cron on Linux). |
| `dotvault version` | Print the version number. |
| `dotvault help` | Show usage. |

The vault location resolves as: `--dir <path>` flag > `DOTVAULT_DIR` env var > `~/.dotvault` (default).

## How it's organized

Your vault repo (**not** this one) looks like:

```
~/.dotvault/
  config                  # settings: remote, backend, iterations, etc.
  manifest                # what to back up
  vault/
    plain/                # readable mirror of your dotfiles - diffable git history
    secrets.tar.gz.enc     # one encrypted archive for everything sensitive
    secrets.meta           # crypto parameters + integrity tag
  .state/                  # gitignored: lock file, tmp files, logs, restore backups
```

Two tiers, on purpose: your shell config and editor settings are useful to diff and read in plain git history; your SSH keys and anything else sensitive go into a single encrypted blob instead.

`.state/restore-backup-<timestamp>/` holds a **plaintext** copy of every file a `restore` overwrote (including decrypted secrets like SSH keys), made just before the overwrite. It's how `restore` avoids destroying local edits you hadn't backed up yet. It's gitignored, but it is plaintext on disk - the most recent 5 are kept and older ones are pruned automatically after each successful restore; delete it yourself if you want it gone sooner.

## The manifest

```
[plain]
.zshrc
.gitconfig
.config/kitty/          # trailing "/" = recursive

[secret]
.ssh/

[exclude]
*_history
*.sock
.DS_Store
```

Paths are relative to `$HOME` unless they start with `/`, but **dotvault only backs up paths under `$HOME`** - an absolute path is only valid if it's still under `$HOME` (e.g. `$HOME/.config/foo`). An absolute path that resolves *outside* `$HOME` is a hard error at parse time, naming the offending manifest line, rather than being silently dropped. Excludes apply to both tiers - shell history files and socket files are excluded by default since they're either useless to back up or actively dangerous (shell history often contains secrets typed on the command line).

`init` finds `.aws/`, `.gnupg/`, and `.netrc` if present but leaves them commented out with a warning - they're long-lived credentials, worth a deliberate decision rather than an automatic one.

**Symlinks:** if a manifest entry points at a symlink (a common "dotfiles repo + symlinks into `$HOME`" layout), `backup` stores the symlink's *target content* as a regular file - it dereferences on backup, it doesn't back up the link itself. On `restore`, that stored content is written back as a regular file, **replacing** the symlink at that path rather than writing through it into whatever it still points at. If you restore onto a machine where `~/.zshrc` is a symlink into a separate dotfiles repo, that repo's file is left untouched; `~/.zshrc` becomes a plain file with the vaulted content. The restore plan (and `--dry-run`) flags these as `<path> (replaces symlink)` so it's never a surprise.

## Config

`~/.dotvault/config` is `KEY=VALUE`, one per line, and is **parsed, not sourced** - a tampered clone of your vault can't get arbitrary code execution just by being loaded.

| Key | Default | Meaning |
|---|---|---|
| `REMOTE` | (empty) | git remote URL |
| `BRANCH` | `main` | branch to push/pull |
| `ENCRYPTION_BACKEND` | `auto` | `auto`, `openssl`, or `gpg` |
| `PBKDF2_ITER` | `600000` | PBKDF2 iterations (openssl backend) |
| `PASSPHRASE_CMD` | `security find-generic-password -s dot-vault -w` (macOS) | command whose stdout is your passphrase |
| `AUTO_PUSH` | `yes` | push after a successful commit |
| `ALLOW_PUBLIC_REMOTE` | `no` | allow pushing to a publicly-readable remote |
| `SCHEDULE_HOUR` / `SCHEDULE_MINUTE` | `9` / `0` | daily backup time |

Passphrase lookup order: `PASSPHRASE_CMD` → `DOTVAULT_PASSPHRASE` env var (for headless/CI use) → interactive prompt. Never accepted as a CLI argument - that would be visible to anyone running `ps` on the machine.

## Scheduling

```sh
dotvault schedule install   # daily backup at SCHEDULE_HOUR:SCHEDULE_MINUTE
dotvault schedule status
dotvault schedule uninstall
```

Installs a `launchd` agent on macOS (`~/Library/LaunchAgents/com.dotvault.backup.plist`) or a crontab entry on Linux. Logs go to `~/.dotvault/.state/log/`.

## Threat model

**Protects against:** your git host or its backups being read by someone else, and network eavesdropping in transit. The secret tier is encrypted client-side before it ever leaves your machine - GitHub (or wherever you host the vault) only ever sees ciphertext.

**Does not protect against:** a compromised machine (if someone has a shell on your box while your keys are decrypted or your passphrase is in the Keychain, they have your keys), or a weak/forgotten passphrase. If you forget the passphrase, the secret tier is unrecoverable by design - keep it in a password manager too.

**Git history is forever.** Rotating your passphrase re-encrypts going forward but does not unpublish old blobs already pushed. If you suspect a key was compromised, rotate the *key itself* (generate a new SSH key, revoke the old one) rather than relying on git history scrubbing, which is unreliable once something has been pushed to a remote you don't fully control.

Every `backup` scans the plain tier for things that look like private keys or common API token formats (`ghp_...`, AWS access keys, Slack tokens, etc.) and refuses to commit if it finds any - misconfiguration (a token pasted into `.zshrc`) is a more realistic failure mode day-to-day than a crypto break. Every push checks whether the remote is anonymously readable and refuses unless you explicitly opt in with `ALLOW_PUBLIC_REMOTE=yes`.

Run `dotvault verify` periodically (e.g. right after `backup`) and consider occasionally doing a real `dotvault restore --from <url>` into a scratch `$HOME` - an untested backup isn't a backup.

## Testing

`tests/e2e.sh` drives the real `dotvault` binary through real backup/restore flows in disposable `mktemp -d` sandboxes and asserts on what actually happened: files, permissions, git commits, exit codes, messages. It's not unit tests - it's scenario drills, each one answering a "does this actually work, and not corrupt anything" question (idempotence, tamper detection, wrong-passphrase handling, leak-scan, the public-remote guard, concurrent runs, restore safety, spaces in paths, multi-machine sync, and more).

Your real `$HOME`, vault, git config, Keychain, launchd, and crontab are never touched - every scenario points `HOME`, `DOTVAULT_DIR`, and git's config files at its own sandbox, and remotes are local `git init --bare` repos standing in for GitHub. No real network access unless you opt in.

```sh
tests/e2e.sh                         # run everything
tests/e2e.sh 2 4 7                   # run only scenarios 2, 4, and 7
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
dotvault restore --dry-run     # see what a restore would touch - should be nothing new/changed
dotvault backup                # now push for real
```

## Roadmap / other backup targets

The vault repo's remote is just a git remote, so any git host works today by changing `REMOTE` - GitLab, Bitbucket, Gitea, self-hosted. Beyond git:

- **rclone** (one optional dependency) to push the vault to S3, Google Drive, Dropbox, B2, etc. - the blob is already encrypted before it leaves your machine, so this is mostly a transport choice.
- **rsync/scp** to a NAS or server, or just **Syncthing/a USB drive** - the vault is a plain directory on disk.
- An **age** backend (including hardware-key plugins) for people willing to accept one small dependency in exchange for modern AEAD crypto instead of encrypt-then-MAC over `openssl enc`.

## Why encrypt-then-MAC?

`openssl enc` has no built-in authentication - garbled or tampered ciphertext just decrypts to garbage (or, in adversarial cases, attacker-controlled plaintext) without any error. `dotvault` computes an HMAC-SHA256 over the ciphertext at encrypt time and verifies it *before* attempting to decrypt anything, so corruption or tampering is caught up front instead of surfacing as a confusing `tar` error mid-extract. The `gpg` backend gets the same property for free from its built-in MDC.
