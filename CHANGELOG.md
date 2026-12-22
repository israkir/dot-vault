# Changelog

All notable changes to this project are documented here.

## [Unreleased]

### Added

- Leak-scan patterns for Paddle API keys (`pdl_live_apikey_`,
  `pdl_sdbx_apikey_`) and webhook secrets (`pdl_ntfset_`).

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
