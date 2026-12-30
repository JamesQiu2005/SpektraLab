#!/usr/bin/env python3
"""stock_perf.py -- Develop's film and paper browser, measured action by action in the running app (2.5.0, 2026-11-24).

    python3 tools/stock_perf.py measure [--app LABEL=PATH ...] [--films 121,29] [--runs N] [--out DIR]
    python3 tools/stock_perf.py ab BEFORE [AFTER] [--runs N] [--films 121,29] [--configs Debug,Release] [--keep]
    python3 tools/stock_perf.py timing [--app PATH]

`measure` launches tools/stock_perf_check.sh (Sources/Mac/MacStockPerfCheck.swift) once per app, film count and run,
**interleaved** (run 1: every app at every count, then run 2, ...), so a Mac whose load drifts drifts on every arm alike,
and prints one table: per action, the median of the runs for each app and count. Default apps: this tree's Debug and
Release builds at build/DerivedData. `--films 29` narrows the film strip to 2.4.2's 29 films on the same build, so the
cost of PR #143's 121 is a number.

`ab` is the before/after table in one command: each revision checked out into build/stock-perf-ab/<rev> (a detached
worktree), its engine and its Debug and Release apps built there, then `measure` on all of them interleaved; the
worktrees are removed at the end unless --keep (a Release build is ~2 min, an engine 15 s, on the Mac mini). BEFORE must
already have the check (the commit that added it, or later).

`STOCK_PERF_WRAP` (words) goes before each launch: a lock wrapper where other jobs share the Mac.

`timing` is `gate.py timing`'s row: the Debug app at 121 films, once, each action's counts and times held to
tools/stock_perf_budgets.json. Refuses to grade above load cores/4 (exit 3, never a pass); a missed budget is run once
more before it is believed (another session's build can cost a run a second).

Read the counts first (renders, card bodies, plans): they do not move with the load. The seconds and the main thread's
CPU do, and every row says the load it was taken at.
"""
import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))   # app/SpektraLab
ROOT = os.path.dirname(os.path.dirname(HERE))                        # the checkout
CHECK = os.path.join(HERE, "tools", "stock_perf_check.sh")
BUDGETS = os.path.join(HERE, "tools", "stock_perf_budgets.json")
ACTIONS = ["open", "walk", "scroll", "film-edit", "print-edit", "repair-edit", "edit-edit", "walk-edited", "switch",
           "walk-switched", "resident"]
# What the table shows of each row, in its order.
SHOWN = ["rendered", "from_memory", "from_disk", "plans", "card_bodies", "grid_bodies", "main_cpu_s", "main_busy",
         "longest_stall_ms", "stalled_ms", "visible_s", "all_s", "footprint_mb"]


def app_path(config, root=HERE):
    return os.path.join(root, "build", "DerivedData", "Build", "Products", f"{config}-maccatalyst", "SpektraLab.app")


def parse(log):
    """The ROW lines of one launch, as dicts; the tool's own footprint, where it read one."""
    rows, tool = [], None
    for line in log.splitlines():
        if line.startswith("stock-perf: ROW "):
            row = {}
            for word in line[len("stock-perf: ROW "):].split():
                k, _, v = word.partition("=")
                try:
                    row[k] = int(v)
                except ValueError:
                    try:
                        row[k] = float(v)
                    except ValueError:
                        row[k] = v
            rows.append(row)
        elif line.startswith("stock-perf: FOOTPRINT-TOOL "):
            tool = line[len("stock-perf: FOOTPRINT-TOOL "):].strip()
    return rows, tool


def launch(app, films, out):
    os.makedirs(out, exist_ok=True)
    load = os.getloadavg()[0]
    t0 = time.time()
    wrap = os.environ.get("STOCK_PERF_WRAP", "").split()   # e.g. a lock wrapper on a shared Mac: one launch at a time
    p = subprocess.run(wrap + ["bash", CHECK, "--app", app, "--films", str(films), "--out", out], capture_output=True, text=True)
    log = p.stdout + p.stderr
    with open(os.path.join(out, "check.log"), "w") as f:
        f.write(log)
    rows, tool = parse(log)
    for r in rows:
        r["load"] = round(load, 1)
        if r.get("action") == "resident" and tool:
            r["footprint_tool"] = tool
    print(f"  {os.path.basename(out)}: exit {p.returncode}, {len(rows)} rows, {time.time() - t0:.0f} s, load {load:.1f}"
          + (f", footprint -p {tool}" if tool else ""))
    if p.returncode != 0:
        for line in log.splitlines():
            if "FAIL" in line:
                print("    " + line)
    return p.returncode, rows


def measure(apps, films, runs, out):
    """apps: [(label, path)]. Interleaved: every arm once per run."""
    results = {}   # (label, films) -> [rows of each run]
    worst = 0
    for run in range(1, runs + 1):
        for n in films:
            for label, path in apps:
                print(f"stock-perf: run {run}, {label}, {n} films")
                rc, rows = launch(path, n, os.path.join(out, f"{label}-{n}-run{run}"))
                worst = max(worst, rc)
                results.setdefault((label, n), []).append(rows)
    with open(os.path.join(out, "rows.json"), "w") as f:
        json.dump({f"{k[0]} {k[1]}": v for k, v in results.items()}, f, indent=1)
    table(results)
    return worst, results


def median_row(runs, action):
    got = [r for rows in runs for r in rows if r.get("action") == action]
    if not got:
        return None
    med = {}
    for k in SHOWN + ["load", "shown"]:
        vals = [r[k] for r in got if isinstance(r.get(k), (int, float))]
        if vals:
            med[k] = statistics.median(vals)
    med["n"] = len(got)
    tools = [r["footprint_tool"] for r in got if "footprint_tool" in r]
    if tools:
        med["footprint_tool"] = tools[-1]
    return med


def table(results):
    head = ["action", "arm"] + SHOWN + ["load", "n"]
    print("\n" + "\t".join(head))
    for action in ACTIONS:
        for (label, n), runs in results.items():
            m = median_row(runs, action)
            if not m:
                continue
            cells = [action, f"{label}/{n}"] + [fmt(m.get(k)) for k in SHOWN] + [fmt(m.get("load")), str(m["n"])]
            if "footprint_tool" in m:
                cells.append("footprint -p " + m["footprint_tool"])
            print("\t".join(cells))


def fmt(v):
    if v is None:
        return "-"
    if isinstance(v, float) and not v.is_integer():
        return f"{v:.3g}" if abs(v) < 100 else f"{v:.0f}"
    return str(int(v))


def git(*args, cwd=ROOT):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()


def build_revision(rev, configs, base):
    """A detached worktree of `rev` under `base`, its engine and apps built there. Returns the worktree's app folder."""
    sha = git("rev-parse", "--short", rev)
    wt = os.path.join(base, sha)
    if not os.path.isdir(wt):
        git("worktree", "add", "--detach", wt, sha)
    app = os.path.join(wt, "app", "SpektraLab")
    def step(what, cmd, cwd):
        print(f"stock-perf ab: {sha}: {what}")
        with open(os.path.join(base, f"{sha}-{what.replace(' ', '-')}.log"), "w") as log:
            wrap = os.environ.get("STOCK_PERF_WRAP", "").split()
            if subprocess.run(wrap + cmd, cwd=cwd, stdout=log, stderr=subprocess.STDOUT).returncode != 0:
                sys.exit(f"stock-perf ab: {sha}: {what} failed (see {log.name})")
    step("engine", ["bash", "tools/build_engine_mac.sh"], app)
    step("project", ["python3", "gen_project.py"], app)
    for config in configs:
        step(f"{config} build", ["xcodebuild", "-jobs", os.environ.get("SPK_BUILD_JOBS", "4"), "-project", "SpektraLab.xcodeproj", "-scheme", "SpektraLab", "-configuration", config,
                                 "-destination", "platform=macOS,variant=Mac Catalyst", "-derivedDataPath", "build/DerivedData", "build"], app)
    return sha, wt, app


def ab(args):
    base = os.path.join(HERE, "build", "stock-perf-ab")
    os.makedirs(base, exist_ok=True)
    configs = args.configs.split(",")
    arms, trees = [], []
    for name, rev in (("before", args.before), ("after", args.after)):
        sha, wt, app = build_revision(rev, configs, base)
        trees.append(wt)
        for config in configs:
            arms.append((f"{name}-{sha}-{config.lower()}", app_path(config, app)))
    films = [int(x) for x in args.films.split(",")]
    out = args.out or os.path.join(base, time.strftime("%Y%m%d-%H%M%S"))
    try:
        worst, _ = measure(arms, films, args.runs, out)
    finally:
        if not args.keep:
            for wt in trees:
                subprocess.run(["git", "worktree", "remove", "--force", wt], cwd=ROOT)
            subprocess.run(["git", "worktree", "prune"], cwd=ROOT)
    print(f"stock-perf ab: rows in {out}/rows.json")
    return worst


def timing(args):
    load, quiet = os.getloadavg()[0], (os.cpu_count() or 8) / 4
    print(f"stock-perf timing: load {load:.1f} (graded only at or under {quiet:.1f})")
    if load > quiet:
        print("stock-perf timing: NOT GRADED: the Mac is busy")
        return 3
    with open(BUDGETS) as f:
        budgets = json.load(f)
    app = args.app or app_path(budgets.get("config", "Debug"))
    out = os.path.join(HERE, "build", "stock-perf-timing")
    def grade(rows):
        misses = []
        by = {r["action"]: r for r in rows}
        for action, limits in budgets["actions"].items():
            r = by.get(action)
            if r is None:
                misses.append(f"{action}: no row")
                continue
            for k, most in limits.items():
                v = r.get(k)
                if not isinstance(v, (int, float)) or v > most:
                    misses.append(f"{action}: {k} {v} over {most}")
        return misses
    misses = None
    for attempt in (1, 2):
        shutil.rmtree(out, ignore_errors=True)
        rc, rows = launch(app, budgets.get("films", 121), out)
        if rc != 0:
            print(f"stock-perf timing: FAIL the check itself failed (exit {rc}); its log: {out}/check.log")
            return 1
        misses = grade(rows)
        if not misses:
            print(f"stock-perf timing: PASS every action within its budget (attempt {attempt})")
            return 0
        print(f"stock-perf timing: {len(misses)} over budget on attempt {attempt}: " + "; ".join(misses))
    print("stock-perf timing: FAIL over budget twice")
    return 1


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("measure")
    m.add_argument("--app", action="append", default=[], help="LABEL=PATH, repeatable (default: debug and release here)")
    m.add_argument("--films", default="121,29")
    m.add_argument("--runs", type=int, default=1)
    m.add_argument("--out")
    a = sub.add_parser("ab")
    a.add_argument("before")
    a.add_argument("after", nargs="?", default="HEAD")
    a.add_argument("--films", default="121,29")
    a.add_argument("--runs", type=int, default=2)
    a.add_argument("--configs", default="Debug,Release")
    a.add_argument("--out")
    a.add_argument("--keep", action="store_true")
    t = sub.add_parser("timing")
    t.add_argument("--app")
    args = p.parse_args()
    if os.environ.get("SPK_SWARM_SESSION") and not os.environ.get("SPK_SWARM_HELD"):
        runner = os.path.join(HERE, "tools", "gate", "swarm.py")
        os.execv(sys.executable, [sys.executable, runner, "run", "--", sys.executable, *sys.argv])
    if args.cmd == "measure":
        apps = [tuple(x.split("=", 1)) for x in args.app] or \
            [(c.lower(), app_path(c)) for c in ("Debug", "Release") if os.path.isdir(app_path(c))]
        out = args.out or os.path.join(HERE, "build", "stock-perf", time.strftime("%Y%m%d-%H%M%S"))
        worst, _ = measure(apps, [int(x) for x in args.films.split(",")], args.runs, out)
        sys.exit(1 if worst else 0)
    if args.cmd == "ab":
        sys.exit(1 if ab(args) else 0)
    sys.exit(timing(args))


if __name__ == "__main__":
    main()
