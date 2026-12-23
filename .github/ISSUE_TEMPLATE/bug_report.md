---
name: Bug report
about: Something in dotvault doesn't work as expected
title: ""
labels: bug
assignees: ""
---

**Do not include real secrets, keys, passphrases, or manifest contents that
reveal sensitive paths.** If this is a security issue (e.g. a way secrets
could leak), please use [SECURITY.md](https://github.com/israkir/dot-vault/blob/main/SECURITY.md) instead of a
public issue.

## Environment

- OS / distro:
- `bash --version` (first line):
- `dotvault version`:
- Encryption backend (`backend=` in `~/.dotvault/vault/secrets.meta`):

## What happened

<!-- What you ran, what you expected, what happened instead. -->

## Steps to reproduce

<!--
Ideally reproduce this against the tests/e2e.sh sandbox harness (a
mktemp -d HOME, not your real one) rather than your real dotfiles/keys -
see CONTRIBUTING.md. If you can turn it into a failing e2e scenario,
even better.
-->

## Relevant output

<!-- Paste command output here. Redact anything sensitive. -->
