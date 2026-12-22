# Security Policy

`dotvault` handles SSH keys and other long-lived credentials. Please report
security issues privately rather than as a public GitHub issue.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting for this repo: go to the
**Security** tab → **Advisories** → **Report a vulnerability**. This opens a
private channel with the maintainer; it does not create a public issue.

If you can't use that for some reason, open a regular issue asking to be
contacted privately, without including any exploit details in the issue
itself.

Please include:

- the version (`dotvault version`) and OS/bash version affected
- steps to reproduce, ideally against the `tests/e2e.sh` sandbox harness
  rather than real dotfiles/keys
- what you'd expect to happen vs. what actually happens

## Scope

In scope:

- the `dotvault` script itself: the encryption/decryption path, the
  leak-scan, the public-remote guard, permission handling on restored
  files (`~/.ssh`, etc.), lock/state handling, and any way normal usage
  could leak secret material (to disk, to the vault repo, to a third party)
  that the README's threat model doesn't already document as expected.
- `tests/e2e.sh` if it fails to actually exercise the thing it claims to
  (a test that always passes regardless of the bug it's supposed to catch
  is itself a security-relevant gap).

Out of scope / already-known tradeoffs (see the README's "Threat model"
section for the full picture):

- a compromised machine with a shell while your keys are decrypted or your
  passphrase is in the Keychain - dotvault can't protect against that.
- a weak or forgotten passphrase - the secret tier is unrecoverable by
  design if you lose the passphrase.
- your git host itself being compromised in a way that lets an attacker
  read *encrypted* blobs - they only see ciphertext, so what protects you
  is the strength of your passphrase. Anything that makes guessing it
  cheaper than `PBKDF2_ITER` suggests **is** in scope (0.1.0 had such a
  bug, see the README's "Git history is forever").

## Git history is forever

This is documented in the README, but bears repeating here: changing your
vault passphrase (`dotvault pass change`) re-encrypts *future* backups, it does not unpublish
ciphertext already pushed to your git host's history. If you believe an SSH
key (or anything else in the secret tier) was compromised, **rotate the key
itself** - generate a new one, revoke the old one wherever it was
authorized - rather than relying on git history rewriting, which is
unreliable once something has left your machine to a remote you don't fully
control (forks, caches, reflogs on the host side, etc.).

## Disclosure

There's no fixed SLA (this is a small, unfunded open-source project), but
security reports will be prioritized over feature work. Credit will be
given in the release notes unless you ask not to be named.
