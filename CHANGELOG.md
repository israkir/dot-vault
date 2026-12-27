# Changelog

All notable changes to this project are documented here.

## [Unreleased]

### Security

- The integrity tag of the `openssl` backend no longer gives away a fast
  way to guess the passphrase: its key is now derived with the same PBKDF2
  cost as the encryption key (`format=2`). Older vaults still open, and the
  next `backup` upgrades them. Old blobs stay in git history: if your
  passphrase is weak, run `pass change` and replace the keys themselves.
- Unknown manifest sections (such as `[secrets]`), entries before the first
  section and `..` in paths stop the run. Before, files listed under a
  mistyped section could end up in the readable tier.
- A file covered by both tiers is only stored encrypted.
- `PASSPHRASE_CMD` from a cloned vault is shown and confirmed before it
  runs for the first time.
- The public-remote check now covers push URLs, SSH host aliases,
  upper-case host names, trailing slashes and `ssh://` URLs, and runs right
  before every push.
- `pass set` no longer passes the passphrase to `security` as an argument,
  where `ps` could show it. Access tokens in URLs are no longer printed.
- Leak-scan: more formats (`gho_`/`ghu_`/`ghs_`/`ghr_`, AWS secret keys,
  npm tokens and passwords, passwords in URLs, `*_PASSWORD=`/`*_TOKEN=`
  assignments), fewer false alarms, and matches are reported by file and
  line without printing the secret.
- Plain files that only you can read stay that way after a `restore`.
- `.npmrc` is suggested for the secret tier.

### Fixed

- Color codes no longer end up in the log of a scheduled run or in piped
  output: `==>`, `!!` and `ERROR:` are colored only on a terminal, and not
  at all when `NO_COLOR` is set or `TERM` is `dumb`.
- A changed secret could be marked as backed up although it never reached
  the vault, when the run stopped after encrypting.
- Commits that failed to push were not retried until something changed.
- Folders that are git repositories were stored as an empty pointer. Files
  matched by an ignore rule were left out. A `.gitattributes` file could
  change line endings.
- With two machines, a backup on one silently reverted changes made on the
  other, and backing up a new machine before restoring emptied the vault.
  See "More than one machine" in the README.
- A mistyped passphrase re-encrypted the vault with the typo.
- Trailing comments in the manifest, as shown in the README, were taken as
  part of the path. Excludes now also match paths and folder names.
- Symlinked files in the secret tier and symlinked folders were stored as
  links or left out.
- Removing all `[secret]` entries left the old archive in the vault.
- An unreadable file was skipped or ended the run without naming it.
- A relative `--dir` or `DOTVAULT_DIR` broke scheduled runs, and a vault
  inside a backed-up folder copied itself.
- `restore` stopped halfway if a folder was where a file should go. It now
  checks first and writes nothing.
- `restore --dry-run` listed identical files as overwritten.
- `restore` failed if `~/.ssh` is a symlink.
- `schedule install` failed on Linux with an empty crontab, removed other
  jobs containing "dotvault", and accepted invalid times.
- `SIGTERM` was ignored during a backup.
- On macOS, a backup could fail at random with `printf: write error:
  Interrupted system call`.
- Interactive `init` can create a local-only vault, and no longer loops or
  quits silently.
- `tests/e2e.sh` removes its sandboxes. They used to pile up in `$TMPDIR`.

### Added

- The vault repo gets a `README.md` that explains how to restore it, with or
  without `dotvault`. `init` writes it, and `backup` adds it to vaults that
  have no README. An existing one is never replaced.
- `backup --force`, `backup --notify` (used by scheduled runs),
  `status --exit-code`, `pass change`.
- `backup` stops before deleting more than half of the plain files (and at
  least 10).
- `[scan-ignore]` manifest section.
- Scheduled runs retry `fetch` and `push`, and give up on a dead SSH
  connection instead of hanging.
- A lock left behind by a crash is taken over by the next run, which also
  removes any decrypted files the crashed run left in `.state/tmp`.
- Leak-scan patterns for Paddle API keys (`pdl_live_apikey_`,
  `pdl_sdbx_apikey_`) and webhook secrets (`pdl_ntfset_`).

### Changed

- All commands report in the style of `backup`: sections, `✓`/`!`/`✗` marks,
  colors on a terminal, and the next command to run. `status` lists changed
  files in aligned columns below a count, and ends with whether a backup,
  push or restore is needed. Its wording changed, so scripts should use
  `status --exit-code`.
- `status` also reports an edited manifest or config and files it cannot read
  as pending, and `status --exit-code` exits 2 for them.
- `schedule status` shows the time of the installed job and, on macOS,
  whether its last run failed.
- `backup` reports what it does in five steps: commits that came from other
  machines, a line per changed file with added and removed lines, `[scan-ignore]`
  entries, which secret files were modified since the last encryption, and
  whether the result is on the remote or on this machine only. Git's own push
  output is shown only when the push fails. `--quiet` still prints warnings
  and errors only.
- `backup`, `restore` and `status` no longer start several programs per
  file. With 300 files they are about 3 to 25 times faster.
- `tests/e2e.sh` runs scenarios in parallel (`JOBS=1` for one at a time).
- CI: lint and Linux tests share one job, and macOS has its own workflow on
  Intel runners that is retried when GitHub has no runner free.
- `ENCRYPTION_BACKEND=auto` keeps the backend of an existing vault and uses
  `openssl` for a new one, so a vault can be opened on a machine without
  `gpg` unless you chose `gpg`.
- `pass test` checks that the passphrase opens the vault, not just that one
  is stored. `pass set` refuses non-ASCII passphrases, which the Keychain
  tool does not return unchanged.

### Removed

- The `REMOTE` config setting, which had no effect. Old configs that
  contain it still load. The remote is git's `origin`.

## [0.1.0] - 2026-08-02

Initial public release.

### Fixed

- `backup` no longer discards uncommitted edits to `manifest`/`config` -
  only the generated `vault/` tier is reset before a fetch/rebase, and the
  rebase now runs with autostash so a dirty manifest doesn't block it.
- A manifest entry that matches nothing on disk (typo, moved file) now
  warns loudly in both `backup` and `status` instead of being silently
  dropped.
- `restore` and `verify` now take the same lock `backup` does, so a
  scheduled backup can no longer run concurrently with a restore/verify and
  overwrite a half-restored `$HOME`.
- `acquire_lock` no longer releases a lock it failed to acquire (a
  pre-existing bug: the lock path was recorded before the `mkdir` that
  claims it, so a failed acquisition could still rmdir another process's
  lock via the exit trap).
- `init` fails loudly if no git commit identity (`user.email`/`user.name`)
  is configured, instead of reporting success on a vault with zero
  commits and letting `backup` fail later with a raw git error.
- Manifest entries that resolve to an absolute path outside `$HOME` are
  now a hard error at parse time (naming the offending line), instead of
  being silently skipped while `backup` still reports success.
- `restore` replaces a symlinked destination with a real file instead of
  writing through it into whatever the symlink points at (relevant for the
  common "dotfiles repo + symlinks into `$HOME`" layout). The restore plan
  flags these as `<path> (replaces symlink)`.
- The "choose a passphrase" prompt/confirmation now only appears on the
  very first encryption of the secret tier, not on every re-encryption.

### Added

- `status` reports files tracked in the vault that are no longer produced
  by the manifest (`deleted:`) - previously these showed no drift even
  though the next backup would delete them from the vault.
- `.state/restore-backup-<timestamp>/` directories are pruned to the most
  recent 5 after a successful restore, instead of accumulating forever.
- The launchd agent now carries the `PATH` it was installed with
  (`EnvironmentVariables`), so Homebrew-only `git`/`openssl` don't break
  scheduled backups.
- `dotvault schedule install` now checks the vault exists first, instead
  of installing a job that points at nothing.
- A shared `need_value` check across all value-taking flags (`--dir`,
  `--remote`, `--from`, `--only`, ...), so a flag with a missing value now
  fails loudly instead of silently falling back to a default.
- Leak-scan patterns for `glpat-`, `sk-`/`sk-ant-`, `AIza`, `npm_`, and
  `hf_` token formats.
- `version` and `help` documented in `usage()`.

### Changed

- `ensure_gitignore` no longer clobbers a cloned vault's existing
  `.gitignore` (`init --from` / `restore --from`) - it only writes one when
  absent, or appends the `.state/` line if missing.
- The vault directory is now created/cloned with `chmod 700`.
- Removed dead code (`default_manifest_template`, never called).
- Corrected the dependency list (header comment and README): `openssl` is
  mandatory (used for hashing/HMAC/change-detection even on the `gpg`
  backend), `gzip` and `sed` were missing from the list, `gpg` is an
  optional extra.
- `tests/e2e.sh`'s tampered-blob scenario no longer depends on `python3` -
  it flips a byte with `dd`/`od` instead, skipping gracefully if either is
  unavailable.
