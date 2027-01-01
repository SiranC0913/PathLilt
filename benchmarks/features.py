"""Development feature checks, separate from timings. Windows, Python 3.11+, pwsh 7.5+.

python features.py PACKAGE INDEXED_PARENT NEW_REPORT.json
Use an existing indexed directory and a fresh report path outside the package.
Live --doctor searches the whole index, so only its missing-instance case runs.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid
from datetime import UTC, datetime


FILES = {"a 报告.txt": 5, "b-note.txt": 13, "c.CSV": 21}
VERSION = "PathLilt 0.10.0-dev"
PS = r"""
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$rows = @(& $env:PL_SCRIPT -Root $env:PL_ROOT -NoRecurse -Type File -Ext txt -Fields name,size_bytes -Sort Size -Descending -AsObject)
foreach ($row in $rows) {
    if ($row -isnot [pscustomobject] -or $row.size_bytes -isnot [long]) { exit 1 }
}
ConvertTo-Json -InputObject $rows -Compress
"""


class Failure(Exception):
    """Only literal, publishable codes may be raised here."""


def require(condition, code):
    if not condition:
        raise Failure(code)


def run(*args, expected=0, data=b"", env=None):
    try:
        p = subprocess.run(args, input=data, capture_output=True, timeout=15, env=env)
    except subprocess.TimeoutExpired:
        raise Failure("TIMEOUT") from None
    except OSError:
        raise Failure("LAUNCH_FAILED") from None
    require(p.returncode == expected and not p.stderr, "PROCESS_ERROR")
    return p.stdout


def doctor(exe):
    # CLI exits with 3. The structured IPC error has its own exit value.
    raw = run(exe, "--instance", "missing" + uuid.uuid4().hex, "--doctor", expected=3)
    error = json.loads(raw)["error"]
    require(error["code"] == "EVERYTHING_NOT_RUNNING" and error["exit"] == 8,
            "DIAGNOSTIC_MISMATCH")


def wait_index(exe, where, paths):
    expected = sorted(str(p).casefold() for p in paths)
    deadline = time.monotonic() + 30
    stable = 0
    while time.monotonic() < deadline:
        rows = json.loads(run(exe, "--query", where))
        stable = stable + 1 if sorted(p.casefold() for p in rows) == expected else 0
        if stable == 2:
            return
        time.sleep(0.25)
    raise Failure("INDEX_TIMEOUT")


def projection(exe, where, paths, contract):
    expected = []
    for p in paths:
        info = p.stat()
        # On Windows Python 3.11 exposes creation time as st_ctime_ns.
        ns = info.st_birthtime_ns if hasattr(info, "st_birthtime_ns") else info.st_ctime_ns
        created = datetime.fromtimestamp(ns // 10**9, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
        expected.append(dict(size_bytes=FILES[p.name], extension=p.suffix[1:],
                             name=p.name, date_created=created))
    fields = ",".join(expected[0])
    if contract:
        request = dict(result="all", where=where, fields=fields, limit=len(paths))
        raw = run(exe, "--worker", "--contract", data=(json.dumps(request) + "\n").encode())
    else:
        raw = run(exe, "--query", where, "--fields", fields)
    rows = json.loads(raw)
    require(isinstance(rows, list), "BAD_RESPONSE")
    require(all(row["date_created"] is not None for row in rows), "CREATION_TIME_UNAVAILABLE")
    # Preserve field order, JSON types and duplicates. Row order is unspecified.
    require(sorted(map(json.dumps, rows)) == sorted(map(json.dumps, expected)), "FIELDS_MISMATCH")


def wrapper(package, root):
    script = package / "scripts" / "Find-PathLilt.ps1"
    require(script.is_file(), "WRAPPER_MISSING")
    env = dict(os.environ, PL_SCRIPT=str(script), PL_ROOT=str(root))
    raw = run("pwsh.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", PS, env=env)
    expected = [dict(name=k, size_bytes=v) for k, v in FILES.items() if k.endswith(".txt")]
    expected.sort(key=lambda item: item["size_bytes"], reverse=True)
    require(json.dumps(json.loads(raw)) == json.dumps(expected), "OBJECTS_MISMATCH")


def check(results, name, action, *args):
    try:
        action(*args)
        results[name] = "PASS"
    except Failure as exc:
        results[name] = str(exc)
    except (ValueError, KeyError, TypeError, AttributeError):
        results[name] = "BAD_RESPONSE"
    except OSError:
        results[name] = "IO_ERROR"
    return results[name] == "PASS"


def exercise(package, parent, report):
    exe = package / "bin" / "pathlilt.exe"
    require(sys.platform == "win32" and parent.is_dir(), "INVALID_ENVIRONMENT")
    require(not parent.is_relative_to(package), "WORK_IN_PACKAGE")
    require(run(exe, "--version") == (VERSION + "\n").encode(), "VERSION_MISMATCH")
    report["version"] = VERSION
    report["sha256"] = hashlib.sha256(exe.read_bytes()).hexdigest()
    results = report["checks"]
    check(results, "doctor_missing_instance", doctor, exe)
    root = Path(tempfile.mkdtemp(dir=parent, prefix="pathlilt-features-"))
    original_root = root.lstat()
    paths = {}
    try:
        for name, size in FILES.items():
            p = root / name
            with p.open("xb") as f:
                paths[p] = p.stat()
                f.write(b"x" * size)
            require(p.stat().st_size == size, "FIXTURE_WRITE")
        where = f'file: parent:"{root}\\"'
        if check(results, "index", wait_index, exe, where, paths):
            check(results, "fields_cli", projection, exe, where, paths, False)
            check(results, "fields_contract", projection, exe, where, paths, True)
            check(results, "powershell_objects", wrapper, package, root)
        else:
            for key in ("fields_cli", "fields_contract", "powershell_objects"):
                results[key] = "SKIPPED_INDEX"
    finally:
        require(os.path.samestat(original_root, root.lstat()), "ROOT_REPLACED")
        for p, original in paths.items():
            require(os.path.samestat(original, p.lstat()), "FIXTURE_REPLACED")
            p.unlink()
        root.rmdir()


def main():
    if len(sys.argv) != 4:
        print("USAGE: python features.py PACKAGE INDEXED_PARENT NEW_REPORT.json", file=sys.stderr)
        return 2
    report = {"checks": {}, "doctor_live": "SKIPPED_UNSCOPED"}
    try:
        package, parent, output = (Path(arg).resolve() for arg in sys.argv[1:])
        require(not output.is_relative_to(package), "OUTPUT_IN_PACKAGE")
        with output.open("x", encoding="utf-8", newline="\n") as stream:
            try:
                exercise(package, parent, report)
            except Failure as exc:
                report["error"] = str(exc)
            except Exception:
                report["error"] = "SETUP_OR_CLEANUP_FAILED"
            report["ok"] = "error" not in report and all(v == "PASS" for v in report["checks"].values())
            json.dump(report, stream, indent=2)
            stream.write("\n")
    except Exception:
        print("REPORT_PATH_ERROR", file=sys.stderr)
        return 2
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
