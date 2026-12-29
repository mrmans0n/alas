# Computer use benchmark

`scripts/computer-use-bench.py` drives the `computer_*` tools through the `alas` CLI and aggregates the per-phase timings each reply carries in `timing_ms`. Use it to compare a change against a baseline.

## What it measures

Each scenario resolves its window from `computer_apps` by bundle id, inspects once per run, and finds refs by exact title or description (Calculator button names vary by macOS version, so a few alternatives are tried). An element that cannot be found skips the scenario with a line naming it. Scenarios that are blocked, awaiting approval, or have no window are skipped too. The script never answers an approval card: only drive apps already approved for the session.

| Scenario | App | Steps timed |
|---|---|---|
| `calculator` | Calculator | `inspect`, `screenshot`, 12 `click`s |
| `calculator-steps` | Calculator | one `computer_steps` call of the same 12 `click`s (`steps12`) |
| `textedit` | TextEdit | `inspect`, `type` (replace), `key cmd+a`, `key right` |
| `finder` | Finder | `inspect`, `click` first row, `scroll` down and up |
| `chrome` | Chrome | `inspect`, `click`, `type`, `screenshot` on the bench page |

Output is one table per scenario step: median and p95 in milliseconds per phase, plus `total` and `wall`. Tables print as each scenario finishes, and `--json` is rewritten after each one, so a run that is cut short keeps what it measured. Scenarios that have no screenshot step: `calculator-steps`, `textedit` and `finder`. With fewer than 20 samples p95 is the maximum. `--json PATH` writes `{scenario: {step: {phase: {"median", "p95", "n"}}}}`, plus the size keys described under Phases; steps that act on the window also have a `settle_by` key next to the phases, with the count of each value.

## Phases

- `resolve`: finding the window and checking access.
- `approval_wait`: waiting for the user to answer an approval card.
- `credential_probe`: checks for a system password prompt (several per action, summed).
- `before_read`: the read of the window taken before an action, for the change check.
- `cursor`: the drawn cursor's move, which the action waits for.
- `takeover_wait`: waiting for the user to stop using the app.
- `ref_recheck`: confirming the ref still names the element.
- `deliver`: sending the input.
- `settle_wait`: the pause between the input and reading the result, including the pause before a retried post-action read and the polls that confirm a drag.
- `after_read`: reading the window after the action.
- `retry`: a second, pointer-based press when the first changed nothing.
- `read`: the tree read of `computer_inspect`, or the whole of `computer_wait`.
- `capture`, `encode`: taking a screenshot and encoding it.
- `total`: the whole call inside Alas, excluding encoding the reply (that part shows up only in `wall`).
- `wall`: the script's own clock around the CLI call. On screenshot steps it also includes the CLI decoding the image and writing it to a temporary file (the script deletes that file afterwards).

Two columns give sizes in bytes, each the median over the step's samples and printed once, on the `wall` row. `reply_bytes` is the length of the reply line the CLI printed, which is what the agent reads: it shows how much a `changes` reply saves over a full `elements` list. `image_bytes` is the size of the screenshot file the reply names in `image_path`, and is blank for a step whose replies name none. In the JSON they are two numbers next to the phases, under the same names.

A batch's `timing_ms` sums each phase over its steps, and its `total` is the whole call, so compare the `total` of `steps12` with twelve times the `click` total of `calculator`. A batch reports `settle_by` on each step, which the script does not count.

Before each single ref-targeted action the script takes a fresh `computer_inspect` and looks the element up again. `calculator-steps` inspects once and takes all 12 refs from that read. Those lookups are not samples: only the scenario's own `inspect` step is recorded. If a step fails mid-scenario the script prints `stopped <scenario> at <step>: <error>`, keeps the samples so far, and moves on. A batch with any step that is not `ok` is such a failure, and its timings are not sampled.

## How each action settled

While timings are on, the reply of an action (click, type, key, scroll, drag) also carries `settle_by`: why the window was read back when it was. The script prints the values it saw under the step's table, for example `settle_by: quiet 9, quiet+reread 1`.

- `quiet`: the app reacted, then posted nothing new for a moment.
- `ceiling`: the app reacted but never went quiet, so the window was read at the ceiling.
- `no_events`: the app is observed but posted nothing after the input, so the old fixed delay passed.
- `background_only`: everything it posted came from sources that were already busy before the input (a clock, a spinner), so the old fixed delay passed.
- `no_baseline`: there was no complete read before the input to compare with, so the old fixed delay passed.
- `unobserved`: the app's notifications aren't recorded, or the action is a drag, so the old fixed delay passed.
- `+reread` after `quiet`: the early read couldn't tell whether anything changed, so the window was read again once the old fixed delay had passed. The other values are only reached at that delay or later, so they never carry it.

The value says why the first read began. A read the app didn't answer is tried once more 300 ms later, so `quiet` can sit next to a long `settle_wait`.

After a pointer retry it describes the first press; the retry's own settle isn't reported.

## Turning timings on and off

`timing_ms` and `settle_by` are gated by a hidden default. The default is read on every call, so it takes effect on the next call:

```bash
defaults write io.nlopez.alas computerUseTimings -bool YES
```

Use `io.nlopez.alas.dev` for Alas Dev. Without it the script exits 2 with instructions.

While the default is on, every agent session sees them in its replies. Turn it off after benchmarking:

```bash
defaults delete io.nlopez.alas computerUseTimings
defaults delete io.nlopez.alas.dev computerUseTimings
```

## Running it

Run it from an agent session's shell while that turn is open: refs and grants end with the turn, and the CLI reads `ALAS_SESSION_ID` and `ALAS_SOCKET_PATH` from the environment. Open the fixtures first:

- Calculator.
- An empty TextEdit document.
- A Finder window on a large folder, in list view (the script looks for rows).
- Chrome on `scripts/probes/computer-use-bench.html` (window title "Computer use bench").

```bash
python3 scripts/computer-use-bench.py --runs 10 --only calculator --json /tmp/bench-calculator.json
```

Run one scenario at a time with `--only`, in the background or with an extended tool timeout: `--runs 10` of a single scenario takes several minutes, longer than a typical agent shell timeout.

Numbers quoted in PRs come from `--runs 10` on an idle machine.
