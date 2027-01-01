"""Paired Windows benchmark. Python 3.11+, two PathLilt executables, live Everything 1.5.

python measure.py STABLE.exe DEV.exe INDEXED_PARENT NEW_RESULTS_DIR
Only fixed queries inside a newly created directory. Never print paths or responses.
"""
import argparse
from collections import Counter
from contextlib import contextmanager
import csv
import hashlib
import json
import os
from pathlib import Path
import platform
import queue
import random
import subprocess
import sys
import tempfile
import threading
import time

SEED = 20270101
MODES = (("fresh", 30), ("warmup", 5), ("resident", 100))
VERSIONS = {"A": "PathLilt 0.9.0", "B": "PathLilt 0.10.0-dev"}
HEADER = "mode,round,case,order,version,ns,bytes,status"
CLOCK = time.perf_counter_ns


class Check(Exception):
    pass


def need(condition, code):
    if not condition:
        raise Check(code)


def encode(obj):
    return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


def decode(raw):
    need(raw.endswith(b"\n") and raw.count(b"\n") == 1 and b"\r" not in raw, "framing")
    try:
        return json.loads(raw.decode("utf-8"))
    except ValueError:
        raise Check("bad_json") from None


def equal(actual, expected):
    # JSON types are significant, object key order is not.
    return json.dumps(actual, sort_keys=True) == json.dumps(expected, sort_keys=True)


def plan(root):
    files = {}
    for i in range(1000):
        j = i % 500
        side = "甲" if i < 500 else "乙"
        ext = ("txt", "csv", "md", "log")[sum(j >= n for n in (200, 350, 450))]
        name = f"r{j:03} 报告 {2022 + j % 5}.{ext}"
        files[root / side / f"set {j % 10}" / name] = i + 1
    return files


@contextmanager
def fixture(parent):
    root = Path(tempfile.mkdtemp(prefix="pl-pair-", dir=parent))
    dirs = {root: root.lstat()}
    created = {}
    try:
        files = plan(root)
        for p, size in files.items():
            for d in (p.parent.parent, p.parent):
                if d not in dirs:
                    d.mkdir()
                    dirs[d] = d.lstat()
            with p.open("xb") as stream:
                created[p] = p.lstat()
                stream.write(b"x" * size)
        yield root, files
    finally:
        # Check identities before touching any file. Never remove unexpected contents.
        for p, info in (*dirs.items(), *created.items()):
            need(os.path.samestat(info, p.lstat()), "fixture_changed")
        for p in created:
            p.unlink()
        for d in reversed(dirs):
            d.rmdir()


def total(sizes):
    sizes = list(sizes)
    return dict(complete=True, files=len(sizes), folders=0,
                total_size_bytes=sum(sizes), unknown_size=0)


def cases(root, files):
    scope = f'file: "{root}\\"'
    branches = [scope + " ext:" + ext for ext in ("txt", "log")]
    req = {
        "miss": dict(result="count", where=scope + ' wfn:"absent.bin"'),
        "count": dict(result="count", where=scope),
        "page": dict(result="page", where=scope, limit=50, offset=0),
        "all": dict(result="all", where=scope, limit=len(files)),
        "stats": dict(result="total", where=scope),
        "group": dict(result="count", where=scope, by="extension"),
        "year": dict(result="count", where=scope, name_year=2024),
        "top": dict(result="top", where=scope, order="largest", n=10),
        "compare": dict(result="compare", where=branches),
    }
    counts = Counter(p.suffix[1:] for p in files)
    expected = {
        "miss": 0, "count": len(files), "stats": total(files.values()),
        "group": dict(complete=True, group_count=len(counts), groups_truncated=False,
                      columns=["extension", "files"], rows=[list(x) for x in counts.most_common()]),
        "year": sum(p.stem.endswith(" 2024") for p in files),
        "top": dict(complete=True, paths=list(map(str, sorted(files, key=files.get, reverse=True)[:10]))),
        "compare": [total(v for p, v in files.items() if p.suffix == ext) for ext in (".txt", ".log")],
    }
    names = sorted(files, key=lambda p: p.name)
    # Each name occurs twice. Page 1 ends on a complete pair. Do not require a tie-break.
    lists = {n: (set(map(str, names[:n])), [p.name for p in names[:n]]) for n in (50, 1000)}

    def validate(case, raw):
        value = decode(raw)
        if case in expected:
            need(equal(value, expected[case]), case + "_mismatch")
            return
        n = 50 if case == "page" else 1000
        if case == "page":
            need(isinstance(value, dict) and "items" in value, "missing_page")
            items = value.pop("items")
            need(equal(value, dict(matched=1000, returned=50, offset=0, limit=50,
                                   has_more=True, next_offset=50)), "cursor")
            value = items
        need(isinstance(value, list) and len(value) == n and all(type(x) is str for x in value),
             "list_shape")
        paths, leaves = lists[n]
        need(set(value) == paths and [os.path.basename(x) for x in value] == leaves, "paths_or_order")

    return req, validate


def cmd(exe):
    return [exe, "--worker", "--contract"]


@contextmanager
def worker(exe):
    with subprocess.Popen(cmd(exe), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as proc:
        lines = queue.Queue()

        def read():
            for line in iter(proc.stdout.readline, b""):
                lines.put(line)
            lines.put(b"")

        thread = threading.Thread(target=read, daemon=True)
        thread.start()

        def ask(data):
            proc.stdin.write(data)
            proc.stdin.flush()
            try:
                line = lines.get(timeout=30)
            except queue.Empty:
                raise Check("timeout") from None
            need(line, "eof")
            return line

        try:
            yield ask
            proc.stdin.close()
            need(proc.wait(timeout=10) == 0, "worker_exit")
            thread.join(timeout=2)
            need(not thread.is_alive() and lines.get_nowait() == b"", "extra_response")
        finally:
            if proc.poll() is None:
                proc.kill()


def verify(exe, root, files, req, validate, stage, version, report):
    need({p: p.stat().st_size for p in root.rglob("*") if p.is_file()} == files, "disk")
    with worker(exe) as ask:
        attempts = stable = 0
        deadline = time.monotonic() + 45
        while stable < 3:
            attempts += 1
            try:
                for case in ("count", "all", "stats"):
                    validate(case, ask(encode(req[case])))
                stable += 1
            except Check:
                if stage == "after":
                    raise
                stable = 0
            need(time.monotonic() < deadline, "index_timeout")
            if stable < 3:
                time.sleep(0.25)
        # Check each indexed file size individually, outside the timed runs.
        for p, size in files.items():
            where = f'file: parent:"{p.parent}\\" wfn:"{p.name}"'
            answer = decode(ask(encode(dict(result="total", where=where))))
            need(equal(answer, total([size])), "file_size")
        for case, obj in req.items():
            validate(case, ask(encode(obj)))
        report["checks"].append(dict(stage=stage, version=version, attempts=attempts,
                                     verified_sizes=len(files), cases=len(req)))


def boundaries(exe, version, req, validate, report):
    with worker(exe) as ask:
        payload = ask(encode(req["all"]))
        validate("all", payload)
        exact = dict(req["all"], max_bytes=len(payload))
        need(ask(encode(exact)) == payload, "exact_lf_budget")
        report["exact_budget"][version] = len(payload)
        for obj, code in ((dict(req["all"], limit=999), "RESULT_LIMIT_EXCEEDED"),
                          (dict(exact, max_bytes=len(payload) - 1), "OUTPUT_LIMIT")):
            data = encode(obj)
            start = CLOCK()
            raw = ask(data)
            ns = CLOCK() - start
            result = decode(raw)
            need(type(result) is dict and set(result) == {"error"} and
                 result["error"].get("code") == code and result["error"].get("exit") == 3, "boundary")
            validate("count", ask(encode(req["count"])))
            report["expected_errors"].append(dict(version=version, code=code, ns=ns,
                                                  bytes=len(raw), recovered=True))


def run_rounds(writer, mode, rounds, targets, payloads, validate, rng):
    failures = 0
    for number in range(1, rounds + 1):
        order = "AB" if number % 2 else "BA"
        cases = list(payloads)
        rng.shuffle(cases)
        for case in cases:
            data = payloads[case]
            for version in order:
                target = targets[version]
                status, raw = "ok", b""
                start = CLOCK()
                try:
                    if mode == "fresh":
                        proc = subprocess.run(target, input=data, stdout=subprocess.PIPE,
                                              stderr=subprocess.DEVNULL, timeout=30)
                        ns = CLOCK() - start
                        raw = proc.stdout
                        need(proc.returncode == 0, "exit")
                    else:
                        raw = target(data)
                        ns = CLOCK() - start
                except (OSError, Check, subprocess.TimeoutExpired):
                    writer.writerow((mode, number, case, order, version, CLOCK() - start, len(raw), "io"))
                    raise Check("io") from None  # Abort rather than re-pair or restart a worker.
                try:
                    validate(case, raw)
                except Check as exc:
                    status = str(exc)
                    failures += 1
                writer.writerow((mode, number, case, order, version, ns, len(raw), status))
    return failures


def measure(exes, parent, output, report):
    for key, exe in exes.items():
        version = subprocess.check_output([exe, "--version"], timeout=10, stderr=subprocess.DEVNULL)
        need(version.decode().strip() == VERSIONS[key], "version")
        report["binaries"][key] = dict(version=VERSIONS[key], sha256=hashlib.sha256(exe.read_bytes()).hexdigest())
    with fixture(parent) as (root, files):
        report["root_json_bytes"] = len(encode(str(root))) - 3  # omit quotes and LF
        req, validate = cases(root, files)
        payloads = {k: encode(v) for k, v in req.items()}
        for key, exe in exes.items():
            verify(exe, root, files, req, validate, "before", key, report)
            boundaries(exe, key, req, validate, report)
        rng = random.Random(SEED)
        with (output / "samples.csv").open("x", encoding="utf-8", newline="") as fp:
            writer = csv.writer(fp, lineterminator="\n")
            writer.writerow(HEADER.split(","))
            commands = {k: cmd(v) for k, v in exes.items()}
            failures = run_rounds(writer, *MODES[0], commands, payloads, validate, rng)
            with worker(exes["A"]) as a, worker(exes["B"]) as b:
                for mode, rounds in MODES[1:]:
                    failures += run_rounds(writer, mode, rounds, {"A": a, "B": b}, payloads, validate, rng)
        report["sample_failures"] = failures
        for key, exe in exes.items():
            verify(exe, root, files, req, validate, "after", key, report)
        need(not failures, "invalid_samples")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("stable", "dev", "parent", "output"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    parent, output = args.parent.resolve(), args.output.resolve()
    if sys.platform != "win32" or not parent.is_dir() or output.exists():
        parser.error("need Windows, an indexed parent and a new output directory")
    output.mkdir()
    report = dict(seed=SEED, python=platform.python_version(), binaries={}, checks=[],
                  expected_errors=[], exact_budget={}, ok=False)
    try:
        measure({"A": args.stable.resolve(), "B": args.dev.resolve()}, parent, output, report)
        report["ok"] = True
    except Check as exc:
        report["error"] = str(exc)
    except Exception as exc:
        report["error"] = type(exc).__name__
    with (output / "checks.json").open("x", encoding="utf-8", newline="\n") as fp:
        json.dump(report, fp, indent=2)
        fp.write("\n")
    print("PASS" if report["ok"] else "FAIL " + report["error"])
    return int(not report["ok"])


if __name__ == "__main__":
    sys.exit(main())
