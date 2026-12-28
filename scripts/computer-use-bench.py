#!/usr/bin/env python3
"""Per-phase benchmark for the computer_* tools, driven through the alas CLI.

Run it from an agent session's shell while the turn is open. See
docs/computer-use/benchmark.md.
"""
import argparse
import collections
import json
import math
import os
import statistics
import subprocess
import sys
import tempfile
import time

NO_TIMING = (
    "No timing_ms in replies. Run: defaults write <bundle id> computerUseTimings -bool YES "
    "(io.nlopez.alas, or io.nlopez.alas.dev for Alas Dev)."
)

CALC_KEYS = [
    ["7"], ["8"], ["+", "add", "Add"], ["9"], ["×", "*", "multiply", "Multiply"], ["3"],
    ["−", "-", "subtract", "Subtract"], ["4"], ["=", "equals", "Equals"], ["5"], ["6"],
    ["All Clear", "Clear", "AC", "C"],
]


# per-step byte sizes, each a column of the table and a key of the JSON
SIZES = ("reply_bytes", "image_bytes")


# approval values of an app that cannot be driven; an allowed app reports its grant scope
# (turn, session or always)
NOT_ALLOWED = ("blocked", "denied", "needs_approval")


def is_temp_file(path):
    """True for a regular file (not a link) inside the temporary directory."""
    root = os.path.realpath(tempfile.gettempdir()) + os.sep
    return (os.path.isfile(path) and not os.path.islink(path)
            and os.path.realpath(path).startswith(root))


class Skip(Exception):
    pass


class NoTiming(Exception):
    pass


def emit(text="", file=None):
    """Print and flush at once, so a run that is killed or piped keeps what it showed."""
    print(text, file=file or sys.stdout, flush=True)


# ---- pure parts -------------------------------------------------------------

def percentile95(samples):
    """p95 over fewer than 20 samples is the maximum."""
    if not samples:
        return 0
    ordered = sorted(samples)
    if len(ordered) < 20:
        return ordered[-1]
    return ordered[math.ceil(0.95 * len(ordered)) - 1]


def summarize(samples):
    return {"median": round(statistics.median(samples), 1), "p95": round(percentile95(samples), 1), "n": len(samples)}


def find_element(reply, names=(), role=None):
    """First element whose title, then description, equals one of names (exact).
    With no names, the first element of the role."""
    elements = reply.get("elements") or []
    if not names:
        return next((e for e in elements if e.get("role") == role), None)
    for field in ("title", "description"):
        for name in names:
            for e in elements:
                if e.get(field) == name and (role is None or e.get("role") == role):
                    return e
    return None


def check_batch(reply, count):
    """A batch that stopped short is faster than the one asked for, so it is no sample."""
    steps = reply.get("steps") or []
    if len(steps) != count or any(s.get("status") != "ok" for s in steps):
        raise Skip(f"computer_steps: {reply.get('warning') or 'not every step ran'}")


def format_table(scenario, step, phases, sizes=None):
    """phases: {phase: {"median","p95","n"}}, sizes: {"reply_bytes"|"image_bytes": median};
    returns the text of one table. A size belongs to the whole step, so it is shown once,
    on the last row."""
    sizes = sizes or {}
    order = [p for p in phases if p not in ("total", "wall")] + [p for p in ("total", "wall") if p in phases]
    n = max((phases[p]["n"] for p in order), default=0)
    lines = [f"{scenario} / {step} (n={n})",
             f"{'phase':<18}{'median ms':>10}{'p95 ms':>10}" + "".join(f"{k:>13}" for k in SIZES)]
    for p in order:
        row = f"{p:<18}{phases[p]['median']:>10.1f}{phases[p]['p95']:>10.1f}"
        if p == order[-1]:
            row += "".join(f"{sizes[k]:>13.0f}" if k in sizes else " " * 13 for k in SIZES)
        lines.append(row.rstrip())
    return "\n".join(lines)


def aggregate(raw, settled, sizes):
    """raw: {step: {phase: [ms]}}, settled: {step: {settle_by: count}},
    sizes: {step: {"reply_bytes"|"image_bytes": [bytes]}}
    -> {step: {phase: summary, "settle_by": counts, "reply_bytes": median, "image_bytes": median}},
    the last three only for steps that have them"""
    results = {step: {ph: summarize(v) for ph, v in phases.items() if v} for step, phases in raw.items()}
    for step, counts in settled.items():
        results[step]["settle_by"] = dict(counts)
    for step, samples in sizes.items():
        results[step].update({k: statistics.median(v) for k, v in samples.items()})
    return results


def format_step(scenario, step, stats):
    """One step of aggregate(): its table, then how its actions settled, if it has that."""
    text = format_table(scenario, step,
                        {p: s for p, s in stats.items() if p != "settle_by" and p not in SIZES},
                        {k: stats[k] for k in SIZES if k in stats})
    counts = stats.get("settle_by")
    if counts:
        ordered = sorted(counts.items(), key=lambda c: (-c[1], c[0]))
        text += "\nsettle_by: " + ", ".join(f"{value} {n}" for value, n in ordered)
    return text


# ---- CLI calls --------------------------------------------------------------

class Driver:
    def __init__(self, alas):
        self.alas = alas
        self.raw = {}
        self.settled = {}  # {step: Counter of settle_by}, for the steps that report it
        self.sizes = {}  # {step: {"reply_bytes"|"image_bytes": [bytes]}}
        self.step = None  # step in progress, for error lines

    def call(self, tool, args, step=None, check=None):
        if step is not None:
            self.step = step
        started = time.monotonic()
        try:
            proc = subprocess.run([self.alas, "tool", "call", tool, json.dumps(args)],
                                  capture_output=True, text=True, timeout=120)
        except (OSError, subprocess.TimeoutExpired) as e:
            raise Skip(f"{tool}: {e}")
        wall = (time.monotonic() - started) * 1000
        out = proc.stdout.strip()
        first = out.splitlines()[0] if out else ""
        if proc.returncode != 0:
            raise Skip(f"{tool}: {out or proc.stderr.strip() or 'exit ' + str(proc.returncode)}")
        try:
            reply = json.loads(first)
        except ValueError:
            raise Skip(f"{tool}: {first or proc.stderr.strip() or 'empty reply'}")
        if not isinstance(reply, dict):
            raise Skip(f"{tool}: unexpected reply {first[:80]}")
        # the CLI writes each screenshot to a temporary file and names it in the reply
        image_path = reply.get("image_path")
        image_bytes = None
        saved = isinstance(image_path, str) and is_temp_file(image_path)
        if saved:
            try:
                image_bytes = os.path.getsize(image_path)
            except OSError:
                pass
        if tool == "computer_screenshot" and saved:
            try:
                os.remove(image_path)
            except OSError:
                pass
        if check is not None:
            check(reply)
        if step is not None:
            timing = reply.get("timing_ms")
            if not isinstance(timing, dict):
                raise NoTiming()
            bucket = self.raw.setdefault(step, {})
            for phase, ms in timing.items():
                bucket.setdefault(phase, []).append(ms)
            bucket.setdefault("wall", []).append(wall)
            sizes = self.sizes.setdefault(step, {})
            sizes.setdefault("reply_bytes", []).append(len(first.encode("utf-8")))
            if image_bytes is not None:
                sizes.setdefault("image_bytes", []).append(image_bytes)
            settle_by = reply.get("settle_by")
            if isinstance(settle_by, str):
                self.settled.setdefault(step, collections.Counter())[settle_by] += 1
        return reply

    def window(self, bundle_id, title_contains=None):
        apps = self.call("computer_apps", {}).get("apps", [])
        for app in apps:
            if app.get("bundle_id") != bundle_id:
                continue
            if app.get("approval") in NOT_ALLOWED:
                raise Skip(f"{app.get('name', bundle_id)} approval is {app.get('approval')}")
            for w in app.get("windows") or []:
                if title_contains is None or title_contains in (w.get("title") or ""):
                    return w["window_id"]
        raise Skip(f"no window for {bundle_id}" + (f" titled {title_contains!r}" if title_contains else ""))


def fresh_ref(d, wid, names, what, role=None, query=None):
    """Refs name a position in one read and every action re-records them, so look the
    element up in a fresh inspect before each ref-targeted action. Not a sample.
    A query filters the read and searches as deep as a read may go (page elements can
    sit below the default depth)."""
    args = {"window_id": wid}
    if query:
        args["query"] = query
        args["max_depth"] = 32
    e = find_element(d.call("computer_inspect", args), names, role)
    if e is None:
        raise Skip(f"element not found: {what}")
    return e["ref"]


def run_calculator(d, wid):
    d.call("computer_inspect", {"window_id": wid}, "inspect")
    d.call("computer_screenshot", {"window_id": wid}, "screenshot")
    for names in CALC_KEYS:
        d.step = "click"
        ref = fresh_ref(d, wid, names, names[0])
        d.call("computer_click", {"window_id": wid, "ref": ref}, "click")


def run_calculator_steps(d, wid):
    d.step = "steps12"
    reply = d.call("computer_inspect", {"window_id": wid})
    steps = []
    for names in CALC_KEYS:
        e = find_element(reply, names)
        if e is None:
            raise Skip(f"element not found: {names[0]}")
        steps.append({"action": "click", "ref": e["ref"]})
    d.call("computer_steps", {"window_id": wid, "steps": steps}, "steps12",
           check=lambda r: check_batch(r, len(steps)))


def run_textedit(d, wid):
    d.call("computer_inspect", {"window_id": wid}, "inspect")
    d.step = "type"
    ref = fresh_ref(d, wid, (), "text area", role="AXTextArea")
    d.call("computer_type", {"window_id": wid, "ref": ref, "text": "The quick brown fox", "mode": "replace"}, "type")
    d.call("computer_key", {"window_id": wid, "keys": "cmd+a"}, "key cmd+a")
    d.call("computer_key", {"window_id": wid, "keys": "right"}, "key right")


def run_finder(d, wid):
    d.call("computer_inspect", {"window_id": wid}, "inspect")
    for step, extra in (("click", None), ("scroll down", 5), ("scroll up", -5)):
        d.step = step
        ref = fresh_ref(d, wid, (), "first row", role="AXRow")
        if extra is None:
            d.call("computer_click", {"window_id": wid, "ref": ref}, step)
        else:
            d.call("computer_scroll", {"window_id": wid, "ref": ref, "dy": extra}, step)


def run_chrome(d, wid):
    d.call("computer_inspect", {"window_id": wid}, "inspect")
    d.step = "click"
    ref = fresh_ref(d, wid, ("Bench button",), "Bench button", query="Bench")
    d.call("computer_click", {"window_id": wid, "ref": ref}, "click")
    d.step = "type"
    ref = fresh_ref(d, wid, ("Bench field",), "Bench field", query="Bench")
    d.call("computer_type", {"window_id": wid, "ref": ref, "text": "benchmark"}, "type")
    d.call("computer_screenshot", {"window_id": wid}, "screenshot")


SCENARIOS = {
    "calculator": ("com.apple.calculator", None, run_calculator),
    "calculator-steps": ("com.apple.calculator", None, run_calculator_steps),
    "textedit": ("com.apple.TextEdit", None, run_textedit),
    "finder": ("com.apple.finder", None, run_finder),
    "chrome": ("com.google.Chrome", "Computer use bench", run_chrome),
}


def main():
    ap = argparse.ArgumentParser(description="Per-phase benchmark for the computer_* tools.")
    ap.add_argument("--runs", type=int, default=10)
    ap.add_argument("--only", default="", help="comma list of: " + ",".join(SCENARIOS))
    ap.add_argument("--json", metavar="PATH")
    ap.add_argument("--alas", default="alas", metavar="PATH")
    args = ap.parse_args()
    if args.runs < 1:
        ap.error("--runs must be at least 1")
    names = [n for n in args.only.split(",") if n] or list(SCENARIOS)
    unknown = [n for n in names if n not in SCENARIOS]
    if unknown:
        ap.error("unknown scenario: " + ",".join(unknown))

    results = {}
    for name in names:
        bundle, title, fn = SCENARIOS[name]
        d = Driver(args.alas)
        try:
            for _ in range(args.runs):
                fn(d, d.window(bundle, title))
        except Skip as e:
            if d.raw:
                emit(f"stopped {name} at {d.step}: {e}")
            else:
                emit(f"skipped {name}: {e}")
                continue
        except NoTiming:
            emit(NO_TIMING, file=sys.stderr)
            return 2
        results[name] = aggregate(d.raw, d.settled, d.sizes)
        for step, stats in results[name].items():
            emit(format_step(name, step, stats))
            emit()
        # rewritten after every scenario so a killed run keeps what was measured
        if args.json:
            with open(args.json + ".tmp", "w") as f:
                json.dump(results, f, indent=2)
            os.replace(args.json + ".tmp", args.json)
    return 0


if __name__ == "__main__":
    sys.exit(main())
