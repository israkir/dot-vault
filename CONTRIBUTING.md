# Contributing

`dotvault` is one bash script (`dotvault`) plus one end-to-end test harness
(`tests/e2e.sh`). Keeping it that way - no build step, no dependency
manager, no language runtime beyond bash itself - is a deliberate design
constraint, not an oversight. Please keep changes consistent with that.

## Running the test suite

```sh
./tests/e2e.sh              # run everything
./tests/e2e.sh 2 4 7        # run only scenarios 2, 4, and 7
KEEP_SANDBOX=1 ./tests/e2e.sh 7   # leave the sandbox on disk to inspect
```

Every scenario runs in its own `mktemp -d` sandbox with `HOME`,
`DOTVAULT_DIR`, and git's config files all pointed inside it, and with
stand-ins for `security`, `launchctl`, `crontab`, `osascript` and
`notify-send` first on `PATH` - your real `$HOME`, vault, Keychain,
launchd, and crontab are never touched. Run dotvault through the `dv` /
`dv_as` helpers so that stays true. See the comment at the top of
`tests/e2e.sh` for details.

Scenarios run in parallel, one per CPU core, so they must not depend on each
other. `JOBS=1 ./tests/e2e.sh` runs them one at a time.

Also run, if available locally (CI always runs both):

```sh
bash -n dotvault tests/e2e.sh
shellcheck -s bash dotvault tests/e2e.sh
```

## The bash 3.2 constraint

macOS ships bash 3.2 (the last GPLv2 release Apple will ship) as
`/bin/bash`, and that's the bar `dotvault` targets - not whatever bash
happens to be on your Linux box or installed via Homebrew. Concretely, this
means avoiding:

- associative arrays (`declare -A`) - bash 3.2 doesn't have them
- `mapfile` / `readarray` - use a `while IFS= read -r` loop instead
- `local -n` (nameref) - pass values explicitly instead
- anything else that's a bash 4+ feature

Indexed arrays (`arr=(...)`, `"${arr[@]}"`), `[[ ]]`, `$(...)`, and
parameter expansion like `${s//pat/rep}` are all fine - bash 3.2 has those.

If you're not sure whether something is bash-3.2-safe, test against the
actual macOS `/bin/bash`, not whatever `bash --version` prints in a Linux
CI container or a Homebrew-installed shell.

## Starting programs is what costs time

A shell script is slow when it starts a program per file: a few
milliseconds each, times every file in the vault. Loops over files should
stick to bash builtins and hand whole lists to one `git`, `awk` or `cp`
(see `classify_plain_files` and `copy_files`). Scenario 50 fails if that
slips.

Don't print inside a `while ... done < <(command)` loop. In bash 3.2 the
command exiting can interrupt the `printf`, and the run fails at random
(about once in 300 listings on a busy Mac). Write the command's output to a
file or variable first, then loop over that.

## CI

- `ci.yml` runs shellcheck and the suite on Linux, for every push to `main`
  and every pull request.
- `macos.yml` runs the suite on macOS when the script or its tests change.
  GitHub sometimes has no macOS runner free and cancels the job before it
  starts; `macos-retry.yml` then runs it again, up to three times. A macOS
  job that is red with **no steps** says nothing about the code.

## Every behavior change needs an e2e scenario

This project doesn't have unit tests - `tests/e2e.sh` scenarios are drills
against the real binary in a real sandbox, each answering a "does this
actually work, and not corrupt anything" question. If you fix a bug or add
a behavior:

1. Write the scenario first and confirm it **fails** against the
   unfixed code - a scenario that would have passed either way doesn't
   prove anything.
2. Make the fix.
3. Confirm the new scenario (and the rest of the suite) passes.
4. Add the scenario number to `ALL_SCENARIOS` and give it an entry in the
   `NAMES` array at the bottom of `tests/e2e.sh`.

## Style notes

- No comments explaining *what* code does - name things so it's obvious.
  Comments are for *why*: a non-obvious constraint, a workaround, an
  invariant a future edit could easily break.
- Prefer `die_*` / `warn` helpers with actionable next steps over a bare
  error message - see the existing ones (`die_no_vault`,
  `die_public_remote`, etc.) for the pattern.
- Keep the leak-scan regex free of empty alternation branches (e.g.
  `(RSA |)`) - some `grep` implementations (ugrep in particular) error out
  on those instead of matching, and a scan that errors must never be
  silently treated as "no hits".
