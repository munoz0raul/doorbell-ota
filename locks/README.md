# Lock files — pin the Qualcomm layers to an exact QLI release

A kas **lock file** freezes `meta-qcom` (and friends) to exact commits, so a build
is byte‑for‑byte reproducible regardless of what moved on the `wrynose` branch
since. `build-os.sh` layers `locks/qli-2.1.lock.yml` on top of the board kas file
by default (`--lock` to pick another).

The lock is **optional**: without it, the board kas files build from their
`branch: wrynose` pin (QLI 2.x LTS) — functional, but a moving target. For CI and
for anything you ship, use a lock.

## Generate a lock for your release

A lock is produced by resolving the current branch tips once and dumping them:

```bash
# resolve the layers for a board, then dump the pinned commits to a lock file
kas dump --update --lock --inplace-of-file \
  kas/iq-9075-evk.yml > locks/qli-2.1.lock.yml
```

Or, with the containerized flow this repo uses:

```bash
./build-os.sh --kasfile kas/iq-9075-evk.yml --action shell
# inside the shell:  kas dump --update --lock ... > /repo/locks/qli-2.1.lock.yml
```

Commit the resulting `locks/qli-2.1.lock.yml`. It looks like:

```yaml
header:
  version: 14
overrides:
  repos:
    meta-qcom:         {commit: <sha>}
    meta-qcom-arduino: {commit: <sha>}
    meta-foundries:    {commit: <sha>}
```

Bump it deliberately (re‑run `kas dump`) when you want to move to a newer QLI
snapshot — never by hand.

> This repo ships **no** lock by default, because the exact commits depend on the
> QLI release you target. Generate one as above before your first reproducible/CI
> build; `build-os.sh` warns and falls back to branch pins until you do.
