# Computer use benchmark

`scripts/computer-use-bench.py` drives the `computer_*` tools through the `alas` CLI and aggregates the per-phase timings each reply carries in `timing_ms`. Use it to compare a change against a baseline.

## What it measures

Each scenario resolves its window from `computer_apps` by bundle id, inspects once per run, and finds refs by exact title or description (Calculator button names vary by macOS version, so a few alternatives are tried). An element that cannot be found skips the scenario with a line naming it. Scenarios that are blocked, awaiting approval, or have no window are skipped too. The script never answers an approval card: only drive apps already approved for the session.

| Scenario | App | Steps timed |
|---|---|---|
| `calculator` | Calculator | `inspect`, `screenshot`, 12 `click`s |
| `textedit` | TextEdit | `inspect`, `type` (replace), `key cmd+a`, `key right` |
| `finder` | Finder | `inspect`, `click` first row, `scroll` down and up |
| `chrome` | Chrome | `inspect`, `click`, `type`, `screenshot` on the bench page |

Output is one table per scenario step: median and p95 in milliseconds per phase, plus `total` (the tool's own clock) and `wall` (the script's clock around the CLI call). With fewer than 20 samples p95 is the maximum. `--json PATH` writes `{scenario: {step: {phase: {"median", "p95", "n"}}}}`.

## Phases

- `resolve`: finding the window and checking access.
- `approval_wait`: waiting for the user to answer an approval card.
- `credential_probe`: checks for a system password prompt (several per action, summed).
- `before_read`: the read of the window taken before an action, for the change check.
- `cursor`: the drawn cursor's move, which the action waits for.
- `takeover_wait`: waiting for the user to stop using the app.
- `ref_recheck`: confirming the ref still names the element.
- `deliver`: sending the input.
- `settle_wait`: the pause between the input and reading the result.
- `after_read`: reading the window after the action.
- `retry`: a second, pointer-based press when the first changed nothing.
- `read`: the tree read of `computer_inspect`, or the whole of `computer_wait`.
- `capture`, `encode`: taking a screenshot and encoding it.
- `total`: the whole call inside Alas; `wall` in the table is the script's own clock around the CLI call.

Refs name a position in one read and every action re-records them, so before each ref-targeted action the script takes a fresh `computer_inspect` and looks the element up again. Those lookups are not samples: only the scenario's own `inspect` step is recorded. If a step fails mid-scenario the script prints `stopped <scenario> at <step>: <error>`, keeps the samples so far, and moves on.

## Turning timings on and off

`timing_ms` is gated by a hidden default. Enable it, then start a new agent turn:

```bash
defaults write io.nlopez.alas computerUseTimings -bool YES
```

Use `io.nlopez.alas.dev` for Alas Dev. Turn it off with `defaults delete <bundle id> computerUseTimings`. Without it the script exits 2 with instructions.

## Running it

Run it from an agent session's shell while that turn is open: refs and grants end with the turn, and the CLI reads `ALAS_SESSION_ID` and `ALAS_SOCKET_PATH` from the environment. Open the fixtures first:

- Calculator.
- An empty TextEdit document.
- A Finder window on a large folder.
- Chrome on `scripts/probes/computer-use-bench.html` (window title "Computer use bench").

```bash
python3 scripts/computer-use-bench.py --runs 10 --only calculator,textedit --json /tmp/bench.json
```

Numbers quoted in PRs come from `--runs 10` on an idle machine.
