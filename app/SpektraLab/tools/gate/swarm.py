#!/usr/bin/env python3
"""One host queue for SpektraLab builds and tests. See SWARM.md for session setup."""
import argparse
from contextlib import contextmanager
from datetime import datetime
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

PROFILE = Path(__file__).with_name("swarm.resources.json")
GIB = 1 << 30


class Deferred(Exception):
    """Incomplete work is a handoff, never a green check."""


def deadline(value, minutes):
    if not re.fullmatch(r"\d{4}-\d\d-\d\d[T ]\d\d:\d\d(?::\d\d)?(?:[+-]\d\d:\d\d)?", value) or minutes <= 0:
        raise ValueError("specify delivery YYYY-MM-DDTHH:MM[+HH:MM] and a positive debug reserve")
    end = datetime.fromisoformat(value).timestamp()
    return end - minutes * 60, end


def stamp(t):
    return datetime.fromtimestamp(t).astimezone().isoformat(timespec="seconds")


def phase(s, now):
    if now >= s["delivery"]:
        return "closed"
    return "final" if s.get("frozen") or now >= s["cutoff"] else "develop"


def admit(s, now, minutes, final):
    if final:
        return now < s["delivery"] and not s.get("finalRun")
    return phase(s, now) == "develop" and now + minutes * 60 < s["cutoff"]


def freeze(s):
    s.setdefault("frozenAt", stamp(min(s["cutoff"], time.time())))
    s["frozen"] = True
    for task in s["tasks"].values():
        if task["state"] in ("pending", "active"):
            task.update(state="deferred", reason="development cutoff", finished=s["frozenAt"])


def budget(cfg, host, slots):
    d = cfg["defaults"]
    reserve = d["reserveEfficiencyCores"] if host.get("ecores") is not None else d["reservePhysicalCoresWhenTopologyUnknown"]
    cores = min(cfg["monitor"]["maxCompiledAndAgentCpuSlots"], max(0, host["cores"] - reserve))
    memory = host["ram"] - d["reserveMemoryGiB"]
    lanes = len(d["lanes"])
    n = min(slots - d["parentSlots"], d["maxWorkerAgents"], lanes * d["maxActivePerLane"],
            cores // d["coresPerWorker"])
    while n > 0:
        primary = min(lanes, n)
        left = (memory - d["parentAllowanceGiB"] - primary * d["workerAllowanceGiB"]
                - (n - primary) * d["lightWorkerAllowanceGiB"])
        jobs = min(d["compileJobsCeiling"], cores - n - 1, left // d["compileJobAllowanceGiB"])
        if jobs > 0:
            return dict(cpu=cores, memory=memory, workers=n, compile=jobs,
                        tests=min(jobs, d["cpuTestJobsCeiling"]))
        n -= 1
    return dict(cpu=cores, memory=memory, workers=0, compile=0, tests=0)


def read(*argv):
    p = subprocess.run(argv, capture_output=True, text=True, timeout=5)
    if p.returncode:
        raise Deferred(p.stderr.strip() or "cannot measure " + argv[0])
    return p.stdout


def probe():
    # vm.swapusage reports the current allocation. vm_stat reports cumulative
    # page traffic. Using either in place of the other gives a false all-clear.
    raw = read("sysctl", "-i", "hw.physicalcpu", "hw.memsize", "vm.swapusage",
               "kern.memorystatus_vm_pressure_level", "hw.perflevel0.physicalcpu", "hw.perflevel1.physicalcpu")
    values = dict(line.split(": ", 1) for line in raw.splitlines() if ": " in line)
    used = re.search(r"\bused\s*=\s*([\d.]+)\s*([BKMGTP])", values["vm.swapusage"])
    vm = read("vm_stat")
    pages = re.search(r"page size of (\d+) bytes", vm)
    out = re.search(r"Swapouts:\s*(\d+)", vm)
    if not used or not pages or not out:
        raise Deferred("cannot read swap counters")
    heat = read("pmset", "-g", "therm")
    return dict(cores=int(values["hw.physicalcpu"]), ram=int(values["hw.memsize"]) // GIB,
                pcores=int(values.get("hw.perflevel0.physicalcpu", 0)) or None,
                ecores=int(values.get("hw.perflevel1.physicalcpu", 0)) or None,
                free=shutil.disk_usage(Path.cwd()).free / GIB,
                pressure=int(values["kern.memorystatus_vm_pressure_level"]),
                swap=int(float(used[1]) * 1024 ** "BKMGTP".index(used[2])),
                out=int(pages[1]) * int(out[1]),
                hot=any(int(v) < 100 for v in re.findall(r"CPU_(?:Speed|Scheduler)_Limit\s*=\s*(\d+)", heat)))


def level(s, host, delta):
    cfg = s["config"]
    m, disk = cfg["monitor"], cfg["disk"]
    swap, rate = m["swapUsedBytes"], m["swapoutMiBPerWindow"]
    growth = max(0, s["baselineFree"] - host["free"])
    if (host["pressure"] >= 4 or host["swap"] >= swap["pauseAt"] or delta > rate["pauseAbove"]
            or host["free"] < disk["minFreeGiB"] or growth >= disk["maxGrowthGiB"]):
        return 2
    if (host["pressure"] != 1 or host["hot"] or host["swap"] >= swap["throttleAt"]
            or delta >= rate["throttleAt"] or growth >= disk["reviewAtGiB"]
            or host["free"] < disk["minFreeGiB"] + disk["maxGrowthGiB"] - growth):
        return 1
    return 0


def monitor(s, host, now):
    cfg = s["config"]
    m, d = cfg["monitor"], cfg["defaults"]
    window = m["windowSeconds"]
    history = s.setdefault("samples", [])
    # Keep the preceding sample as well. At 15 s plus probe overhead, four
    # samples otherwise silently shrink a one minute window to 45 seconds.
    history[:] = [x for x in history if x[0] <= now]
    while len(history) > 1 and history[1][0] <= now - window:
        history.pop(0)
    delta = max(0, host["out"] - history[0][1]) / 2**20 if history else 0
    history.append([now, host["out"]])
    severity = level(s, host, delta)
    if severity:
        s["healthySince"] = None
        s["hold"] = max(severity, s.get("hold", 0))
    else:
        if s.get("healthySince") is None:
            s["healthySince"] = now
        if s.get("hold") and now - s["healthySince"] >= window * m["normalWindowsToRecover"]:
            s["hold"] = 0
            s["healthySince"] = now
    severity = max(severity, s.get("hold", 0))
    caps = budget(cfg, host, s["slots"])
    if severity == 2 or not caps["compile"]:
        caps.update(workers=0, compile=0, tests=0)
        severity = 2
    elif severity:
        low = m["throttledCaps"]
        for key, limit in (("workers", "workers"), ("compile", "compileJobs"), ("tests", "testJobs")):
            caps[key] = min(caps[key], low[limit])
    else:
        ramp = d["initialWorkerAgents"]
        if s.get("baselineAt"):
            elapsed = now - max(s["healthySince"], s["baselineAt"])
            ramp += int(elapsed // (window * d["healthyWindowsPerStep"])) * d["rampStepWorkers"]
        caps["workers"] = min(caps["workers"], ramp)
    return dict(**caps, mode=["normal", "throttle", "pause"][severity],
                pressure=host["pressure"], hot=host["hot"],
                freeGiB=round(host["free"], 2), swapBytes=host["swap"], swapoutMiB=round(delta, 2))


def save(path, obj):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as f:
        json.dump(obj, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(f.name, path)


@contextmanager
def state(path):
    # Never hold the session metadata lock while waiting for the host lock.
    with path.with_suffix(".mutex").open("a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        s = json.loads(path.read_text())
        if s.get("format") != "spektralab-swarm-1" or "hostQueue" in s:
            raise ValueError("use the original session file, open snapshots in swarm.html")
        if phase(s, time.time()) != "develop":
            freeze(s)
        for job in s["jobs"]:
            if job["state"] in ("running", "queued"):
                try:
                    os.kill(job["pid"], 0)  # existence only, never signal an unrelated process
                except ProcessLookupError:
                    job.update(state="incomplete", reason="runner exited", finished=stamp(time.time()))
        try:
            yield s
        finally:
            s["savedAt"] = int(time.time())
            save(path, s)


@contextmanager
def queue(lock, eligible, owner=None):
    """An abandoned ticket loses its flock even on SIGKILL. Never unlink the host lock."""
    ticket = lock.parent / f"{lock.name}.wait-{time.time_ns():020}-{os.getpid()}"
    with ticket.open("x") as turn, lock.open("a+") as held:
        fcntl.flock(turn, fcntl.LOCK_EX)
        try:
            info = json.dumps(owner or {"pid": os.getpid(), "cwd": str(Path.cwd())}, ensure_ascii=False)
            turn.write(info)
            turn.flush()
            reported = False
            while True:
                if not eligible():
                    raise Deferred("cutoff reached or insufficient time after waiting")
                try:
                    for other in sorted(lock.parent.glob(lock.name + ".wait-*")):
                        if other >= ticket:
                            break
                        try:
                            with other.open() as prior:
                                fcntl.flock(prior, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        except FileNotFoundError:
                            continue
                    fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if not reported:
                        held.seek(0)
                        print("swarm: queued behind", held.read().strip() or "another request", file=sys.stderr)
                        reported = True
                    time.sleep(.25)
            held.seek(0)
            held.truncate()
            held.write(info + "\n")
            held.flush()
            yield held.fileno()
        finally:
            ticket.unlink(missing_ok=True)


def host_root():
    root = Path("/private/tmp") / ("spektralab-swarm-" + str(os.getuid()))
    root.mkdir(mode=0o700, exist_ok=True)
    if root.is_symlink() or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077:
        raise ValueError("expected a private, user-owned host queue directory")
    return root


def load_plan(path, lanes):
    if not path:
        return {}
    tasks = {}
    for row in json.loads(path.read_text())["tasks"]:
        name = row["id"]
        if not name or name in tasks or row["lane"] not in lanes or row.get("role", "writer") not in ("writer", "review"):
            raise ValueError(f"invalid task {name}")
        tasks[name] = dict(lane=row["lane"], title=row.get("title", name), agent=row.get("agent", ""),
                           role=row.get("role", "writer"), after=row.get("after", []), state="pending")
    remaining = set(tasks)
    while remaining:
        ready = {k for k in remaining if set(tasks[k]["after"]) <= tasks.keys() - remaining}
        if not ready:
            raise ValueError(f"missing or circular dependencies: {sorted(remaining)}")
        remaining -= ready
    return tasks


def start(args):
    profile = args.profile.resolve()
    data = profile.read_bytes()
    cfg = json.loads(data)
    if cfg["schemaVersion"] != 2 or cfg["coordination"]["maxHeavyTasks"] != 1:
        raise ValueError("expected resource profile v2, one heavy task")
    d = cfg["defaults"]
    cfg["activeProfile"] = args.mode or cfg["activeProfile"]
    if cfg["activeProfile"] == "interactive":
        d.update(cfg["interactiveOverrides"])
    if (cfg["activeProfile"] not in ("interactive", "overnight")
            or cfg["coordination"]["sharedLock"] != ".spektralab-tests.lock"
            or not 0 < cfg["monitor"]["sampleSeconds"] <= cfg["monitor"]["windowSeconds"]
            or not 0 < cfg["monitor"]["swapUsedBytes"]["throttleAt"] < cfg["monitor"]["swapUsedBytes"]["pauseAt"]
            or min(d["reserveEfficiencyCores"], d["reserveMemoryGiB"]) < 0
            or min(d["coresPerWorker"], d["compileJobAllowanceGiB"], d["healthyWindowsPerStep"]) <= 0):
        raise ValueError("invalid host limits or queue configuration")
    slots = args.slots if args.slots is not None else d["fallbackSessionSlotsIncludingParent"]
    if slots < 2:
        raise ValueError("slots include the parent")
    cutoff, delivery = deadline(args.deliver_by, cfg["deadline"]["debugMinutes"])
    if cutoff <= time.time():
        raise Deferred("delivery leaves no development window")
    host = probe()
    # Per-user, not per worktree, profile copy, SDK checkout, or session.
    host_root()
    root = args.output_dir.resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    s = dict(config=cfg, profile=str(profile), sha256=hashlib.sha256(data).hexdigest(),
             slots=slots, baselineFree=host["free"], cutoff=cutoff, delivery=delivery,
             cutoffLocal=stamp(cutoff), deliveryLocal=stamp(delivery), host=host, started=stamp(time.time()),
             tasks=load_plan(args.plan, d["lanes"]), jobs=[], format="spektralab-swarm-1")
    s["savedAt"] = s["sampledAt"] = int(time.time())
    s["limits"] = monitor(s, host, time.time())
    path = root / f"session-{time.time_ns()}.json"
    save(path, s)
    print(f"SPK_SWARM_SESSION={path}", file=sys.stderr)
    print(f"swarm: freeze {stamp(cutoff)}, deliver {stamp(delivery)}, {s['limits']}", file=sys.stderr)
    print(path)


def refresh(path):
    host = probe()
    with state(path) as s:
        s["limits"] = monitor(s, host, time.time())
        # One observation per minute is enough for the overnight history.
        series = s.setdefault("metrics", [])
        now = int(time.time())
        if not series or now - series[-1]["at"] >= 60 or series[-1]["mode"] != s["limits"]["mode"]:
            series.append(dict(s["limits"], at=now))
        s["sampledAt"] = now
        return s["limits"]


def log(path, event, **fields):
    with path.with_suffix(".jsonl").open("a") as f:
        print(json.dumps(dict(time=stamp(time.time()), event=event, cwd=str(Path.cwd()), **fields)), file=f)


def stop_group(p):
    # Shell jobs started in the background can inherit ignored SIGINT.
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(p.pid, sig)
        except ProcessLookupError:
            break
        for _ in range(30):
            p.poll()
            try:
                os.killpg(p.pid, 0)
            except ProcessLookupError:
                break
            time.sleep(.1)
    p.wait()


def job_name(cmd):
    # Don't store arbitrary arguments, which can contain credentials.
    name = Path(cmd[0]).name
    if len(cmd) > 1 and (name.startswith("python") or name in ("bash", "sh")):
        if cmd[1].endswith((".py", ".sh")):
            name = Path(cmd[1]).name
    if name == "gate.py" and len(cmd) > 2:
        name += " " + cmd[2]
        if "--only" in cmd and cmd.index("--only") + 1 < len(cmd):
            name += " " + cmd[cmd.index("--only") + 1]
    return name


@contextmanager
def job_slot(path, lock, eligible, task, cmd):
    with state(path) as s:
        item = s["tasks"].get(task)
        if task and (not item or item["state"] != "active" or item["role"] != "writer"):
            raise Deferred("run requires an active writer task")
        owner = dict(id=str(time.time_ns()), pid=os.getpid(), task=task or "", session=path.stem,
                     agent=item["agent"] if item else "coordinator", cwd=str(Path.cwd()),
                     command=job_name(cmd), queued=stamp(time.time()), lock=lock.name)
        index = len(s.setdefault("jobs", []))
        s["jobs"].append(dict(owner, state="queued"))
    def allowed():
        if task and json.loads(path.read_text())["tasks"][task]["state"] != "active":
            raise Deferred("task no longer active")
        return eligible()
    result = dict(state="incomplete")
    queued = time.monotonic()
    try:
        with queue(lock, allowed, owner) as fd:
            result["waited"] = round(time.monotonic() - queued, 2)
            with state(path) as s:
                s["jobs"][index].update(state="running", started=stamp(time.time()), waited=result["waited"])
            yield fd, result
    except BaseException as error:
        result["reason"] = str(error) or type(error).__name__
        raise
    finally:
        with state(path) as s:
            result.setdefault("waited", round(time.monotonic() - queued, 2))
            s["jobs"][index].update(**result, finished=stamp(time.time()))


def run(path, args):
    final = args.action == "final"
    if final:
        gate = Path.cwd() / "tools/gate.py"
        if not gate.is_file():
            raise ValueError("start final from the integration worktree's app/SpektraLab")
        if not Path("build/DerivedData/Build/Products/Debug-maccatalyst/SpektraLab.app/Contents/MacOS/SpektraLab").is_file():
            raise Deferred("build the integrated Debug app before the development cutoff")
        cmd = [sys.executable, str(gate), "full", "--jobs", "1"]
    else:
        cmd = args.command
        if cmd[:1] == ["--"]:
            cmd = cmd[1:]
        if not cmd:
            raise ValueError("run requires -- command [args]")
    with state(path) as s:
        cfg = s["config"]
        minutes = 0 if final else args.minutes if args.minutes is not None else cfg["deadline"]["defaultTaskMinutes"]
        if not final and (not math.isfinite(minutes) or minutes <= 0):
            raise ValueError("expected positive estimated minutes")
        if final and "finalRun" not in s and time.time() < s["delivery"]:
            freeze(s)  # stop development before waiting behind a running command
        lock = host_root() / cfg["coordination"]["sharedLock"]
        if lock.name != ".spektralab-tests.lock" or lock.parent != host_root():
            raise ValueError("invalid lock path")

    def eligible():
        # save() replaces atomically. Waiters need no write access on each poll.
        return admit(json.loads(path.read_text()), time.time(), minutes, final)

    since = time.monotonic()
    task = None if final else args.task
    with job_slot(path, lock, eligible, task, cmd) as (fd, result):
        caps = refresh(path)
        with state(path) as s:
            if not admit(s, time.time(), minutes, final):
                raise Deferred("frozen or time budget exhausted")
            if not caps["compile"]:
                raise Deferred(f"host paused: {caps}")
            scratch = cfg["workloads"]["integrationGate" if final else "coldBuild"]["scratchGiB"]
            if caps["freeGiB"] - scratch < max(cfg["disk"]["minFreeGiB"], s["baselineFree"] - cfg["disk"]["maxGrowthGiB"]):
                raise Deferred("not enough scratch space in the session disk budget")
            until = s["delivery" if final else "cutoff"]
            if final:
                s["finalRun"] = dict(started=stamp(time.time()), cwd=str(Path.cwd()))
        jobs = caps["compile"]
        tests = caps["tests"] if not final and args.cpu_only else 1
        env = dict(os.environ, SPK_SWARM_SESSION=str(path), SPK_SWARM_HELD=str(os.getpid()),
                   SPK_BUILD_JOBS=str(jobs), SPK_TEST_JOBS=str(tests),
                   SPK_SWARM_UNTIL=str(until), SPK_SWARM_FINAL="1" if final else "0")
        if Path(cmd[0]).name == "xcodebuild":
            if "-jobs" in cmd:
                i = cmd.index("-jobs") + 1
                jobs = min(jobs, max(1, int(cmd[i])))
                del cmd[i-1:i+1]
            cmd[1:1] = ["-jobs", str(jobs)]
        label = job_name(cmd)
        started = time.monotonic()
        log(path, "start", name=label, final=final, waited=round(started-since, 2), caps=caps)
        print(f"swarm: {label} compile={jobs} tests={tests} until {stamp(until)}", file=sys.stderr)
        rc, reason = 3, ""
        p = None
        try:
            p = subprocess.Popen(cmd, env=env, start_new_session=True, pass_fds=(fd,))
            while p.poll() is None:
                left = until - time.time()
                if left <= 0:
                    reason = "deadline"
                    break
                try:
                    p.wait(timeout=min(cfg["monitor"]["sampleSeconds"], left))
                except subprocess.TimeoutExpired:
                    if time.time() >= until:
                        continue
                    limits = refresh(path)
                    log(path, "sample", caps=limits)
                    with state(path) as s:
                        if not final and s.get("frozen"):
                            reason = "frozen"
                    if not limits["compile"]:
                        reason = "host paused"
                    if reason:
                        break
            if not reason:
                rc = p.returncode if time.time() < until else 3
        finally:
            # Interrupt only our process group. Don't transfer the lock while its
            # cleanup is running. An app launched by the user is never a target.
            if p is not None and p.poll() is None:
                stop_group(p)
            if reason:
                print(f"swarm: incomplete ({reason})", file=sys.stderr)
            with state(path) as s:
                if final:
                    s["finalRun"].update(finished=stamp(time.time()), code=rc)
                elif args.baseline and rc == 0:
                    s.setdefault("baselineAt", time.time())
            log(path, "finish", name=label, code=rc, reason=reason)
            result.update(state="passed" if rc == 0 else "incomplete" if rc == 3 else "failed",
                          code=rc, reason=reason, elapsed=round(time.monotonic()-started, 2))
        return rc


def summary(s):
    return dict(phase=phase(s, time.time()), cutoff=s["cutoffLocal"], delivery=s["deliveryLocal"],
                minutesLeft=0 if s.get("frozen") else round(max(0, s["cutoff"]-time.time()) / 60, 1),
                limits=s["limits"], tasks=s["tasks"], final=s.get("finalRun"))


def watch(path):
    """The coordinator can wait without owning a build slot or launching a gate."""
    previous = None
    while True:
        with state(path) as s:
            left = s["cutoff"] - time.time()
            if left <= 0 or s.get("frozen"):
                freeze(s)
                print("swarm: development closed, hand off deferred tasks", flush=True)
                return
        caps = refresh(path)
        current = (caps["mode"], caps["workers"], caps["compile"])
        if previous != current:
            print(stamp(time.time()), caps, flush=True)
            previous = current
        time.sleep(max(0, min(s["config"]["monitor"]["sampleSeconds"], s["cutoff"] - time.time())))


def update(path, args):
    if args.action in ("claim", "status"):
        refresh(path)
    with state(path) as s:
        now = time.time()
        tasks = s["tasks"]
        if args.action == "claim":
            active = [v for v in tasks.values() if v["state"] == "active"]
            d = s["config"]["defaults"]
            item = tasks.get(args.name, dict(state="pending", lane=args.lane, after=[]))
            if (args.lane not in d["lanes"] or item["lane"] != args.lane or item["state"] != "pending"
                    or not args.name or args.minutes <= 0):
                raise ValueError("expected pending task, configured lane and positive estimate")
            role = args.role or item.get("role", "writer")
            agent = args.agent or item.get("agent") or f"{args.lane}-{role}"
            if any(v.get("agent") == agent for v in active):
                raise Deferred("agent already has an active task")
            if any(tasks[k]["state"] != "done" for k in item["after"]):
                raise Deferred("waiting for dependencies: " + ", ".join(item["after"]))
            if not admit(s, now, args.minutes, False):
                tasks[args.name] = dict(item, state="deferred", reason="insufficient time", agent=agent)
                raise Deferred("task does not fit before cutoff")
            lane = [v for v in active if v["lane"] == args.lane]
            if (len(active) >= s["limits"]["workers"] or len(lane) >= d["maxActivePerLane"]
                    or any(v["role"] == role for v in lane)):
                raise Deferred("worker or lane already occupied")
            tasks[args.name] = dict(item, state="active", agent=agent, role=role,
                                    cwd=str(Path.cwd()), minutes=args.minutes, started=stamp(now))
        elif args.action in ("done", "defer", "progress"):
            task = tasks[args.name]
            if task["state"] != "active" or phase(s, now) != "develop":
                raise Deferred("closed task, leave for next session")
            if args.action != "progress" and any(j["task"] == args.name and j["state"] in ("queued", "running")
                                                  for j in s["jobs"]):
                raise Deferred("wait for this task's commands to finish")
            task.setdefault("history", []).append(dict(at=stamp(now), action=args.action, note=args.note))
            if args.action == "progress":
                task.update(note=args.note, updated=stamp(now))
            else:
                task.update(state="done" if args.action == "done" else "deferred",
                            note=args.note, finished=stamp(now))
        elif args.action == "freeze":
            freeze(s)
        elif args.action == "handoff":
            print("# SpektraLab · 交接\n")
            print(f"开发截止 {s['cutoffLocal']}　交付 {s['deliveryLocal']}　阶段 {phase(s, now)}\n")
            for status in ("deferred", "pending", "active", "done"):
                print(f"## {status}\n")
                for name, item in tasks.items():
                    if item["state"] == status:
                        print(f"- {item['lane']} · {name}　{item.get('title', '')}　{item.get('agent', '')}　"
                              f"{item.get('note', '')}　{item.get('reason', '')}　{item.get('cwd', '')}")
                print()
            print("## Debug\n")
            print(json.dumps(s.get("finalRun", "未启动"), ensure_ascii=False))
            return
        print(json.dumps(summary(s), indent=2, ensure_ascii=False))


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--session", default=os.environ.get("SPK_SWARM_SESSION"))
    actions = cli.add_subparsers(dest="action", required=True)
    new = actions.add_parser("start")
    new.add_argument("--deliver-by", required=True, help="YYYY-MM-DDTHH:MM with optional UTC offset")
    new.add_argument("--profile", type=Path, default=PROFILE)
    new.add_argument("--output-dir", type=Path, default=Path(".swarm-runs"))
    new.add_argument("--plan", type=Path, help="JSON task list with lanes and dependencies")
    new.add_argument("--mode", choices=["interactive", "overnight"])
    new.add_argument("--slots", type=int, help="runtime concurrency including parent")
    actions.add_parser("status")
    actions.add_parser("watch", help="sample until development cutoff, then freeze and return")
    actions.add_parser("handoff", help="write a Markdown handoff to stdout, even when host probes are unavailable")
    actions.add_parser("freeze")
    actions.add_parser("final", help="freeze and run one Debug full gate from app/SpektraLab")
    claim = actions.add_parser("claim")
    claim.add_argument("lane")
    claim.add_argument("name")
    claim.add_argument("--minutes", type=int, required=True)
    claim.add_argument("--role", choices=["writer", "review"])
    claim.add_argument("--agent")
    for action in ("done", "defer", "progress"):
        sub = actions.add_parser(action)
        sub.add_argument("name")
        sub.add_argument("note")
    job = actions.add_parser("run")
    job.add_argument("--task", default=os.environ.get("SPK_SWARM_TASK"))
    gui = actions.add_parser("dashboard")
    gui.add_argument("--port", type=int, default=8765)
    actions.add_parser("report", help="write a self-contained offline dashboard to stdout")
    job.add_argument("--minutes", type=float)
    job.add_argument("--cpu-only", action="store_true")
    job.add_argument("--baseline", action="store_true", help="successful cold build enables worker ramp")
    job.add_argument("command", nargs=argparse.REMAINDER)
    args = cli.parse_args()
    if args.action == "start":
        return start(args)
    if not args.session:
        cli.error("set SPK_SWARM_SESSION to the file printed by start")
    path = Path(args.session).resolve(strict=True)
    if args.action == "report":
        from swarm_dashboard import report
        return report(path)
    if args.action == "dashboard":
        with state(path):
            pass
        from swarm_dashboard import serve
        return serve(path, args.port, host_root(), refresh)
    if args.action == "watch":
        return watch(path)
    if args.action in ("run", "final"):
        if os.environ.get("SPK_SWARM_HELD"):
            raise Deferred("already inside a managed command, do not nest the runner")
        return run(path, args)
    update(path, args)


if __name__ == "__main__":
    try:
        signal.signal(signal.SIGTERM, signal.default_int_handler)
        sys.exit(main())
    except (Deferred, OSError, subprocess.TimeoutExpired, ValueError, KeyError, TypeError, IndexError, KeyboardInterrupt) as error:
        print(f"swarm: incomplete: {error}", file=sys.stderr)
        sys.exit(3)
