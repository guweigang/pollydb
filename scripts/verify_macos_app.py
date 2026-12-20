#!/usr/bin/env python3
"""Verify that the extracted desktop app is independent of its build host."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile
import time


SYSTEM_LIBRARIES = ("/usr/lib/", "/System/Library/", "/Library/Apple/System/Library/")


def otool(option, binary):
    return subprocess.check_output(["/usr/bin/otool", option, str(binary)], text=True, timeout=15)


def verify_links(app):
    macos = app / "Contents/MacOS"
    frameworks = app / "Contents/Frameworks"
    for binary in [*(macos / name for name in ("PollyDB", "polly", "pollyd")), *sorted(frameworks.glob("*.dylib"))]:
        if not binary.is_file() or not binary.resolve().is_relative_to(app):
            raise RuntimeError(f"Missing or external Mach-O: {binary}")
        for line in otool("-L", binary).splitlines():
            if not line.startswith("\t"):
                continue  # File and architecture headers.
            dep = line.strip().split(" (compatibility version", 1)[0]
            if dep.startswith(SYSTEM_LIBRARIES):
                continue
            if not dep.startswith("@loader_path/"):
                raise RuntimeError(f"{binary.name}: non-portable dependency {dep}")
            target = (binary.parent / dep.removeprefix("@loader_path/")).resolve()
            if not target.is_relative_to(frameworks) or not target.is_file():
                raise RuntimeError(f"{binary.name}: missing or external bundled dependency {dep}")
        if re.search(r"^\s*cmd LC_RPATH\s*$", otool("-l", binary), re.MULTILINE):
            raise RuntimeError(f"{binary.name}: unexpected runtime search path")
    print("Verified macOS desktop Mach-O dependency paths", flush=True)


def smoke_test(app, psql):
    bin_dir = app / "Contents/MacOS"
    with tempfile.TemporaryDirectory(prefix="polly-desktop-smoke-") as temporary:
        work = Path(temporary)
        home = work / "home"
        home.mkdir()
        env = {"HOME": str(home), "TMPDIR": str(work), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
               "POLLYTREE_META_DIR": str(work / "meta")}

        def run(*args):
            return subprocess.check_output(args, cwd=work, env=env, text=True, timeout=30)

        print(run(bin_dir / "PollyDB", "--self-test").strip(), flush=True)
        rows = json.loads(run(bin_dir / "polly", "sql", "--engine", "memory", "--json", "VALUES (42)"))[0]["rows"]
        if rows != [["42"]]:
            raise RuntimeError(f"Unexpected packaged polly result: {rows}")
        run(bin_dir / "polly", "init", work / "desktop_smoke")
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        log_path = work / "pollyd.log"
        with log_path.open("w") as log, subprocess.Popen(
            [bin_dir / "pollyd", "--trust-local", "--pg-port", str(port), "--http-addr", "off"],
            cwd=work, env=env, stdout=log, stderr=subprocess.STDOUT,
        ) as server:
            try:
                deadline = time.monotonic() + 15
                while True:
                    if server.poll() is not None:
                        raise RuntimeError(f"Bundled pollyd exited with status {server.returncode}")
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                            break
                    except OSError:
                        if time.monotonic() >= deadline:
                            raise RuntimeError("Bundled pollyd did not listen")
                        time.sleep(0.1)
                result = run(psql, "-XAtq", "-v", "ON_ERROR_STOP=1",
                             f"postgresql://polly@127.0.0.1:{port}/desktop_smoke?sslmode=disable&connect_timeout=5",
                             "-c", "CREATE TABLE smoke (id INTEGER PRIMARY KEY, marker VARCHAR(32))",
                             "-c", "INSERT INTO smoke VALUES (42, 'bundled-pollyd-ok')",
                             "-c", "SELECT current_database(), id, marker FROM smoke").strip()
                if result != "desktop_smoke|42|bundled-pollyd-ok":
                    raise RuntimeError(f"Unexpected bundled pollyd result: {result!r}")
            except Exception:
                print(log_path.read_text(), flush=True)
                raise
            finally:
                if server.poll() is None:
                    server.terminate()
                    try:
                        server.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        server.kill()
                        server.wait()
        print(f"Verified extracted desktop database read/write: {result}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--links-only", action="store_true")
    args = parser.parse_args()
    app = args.app.resolve()
    verify_links(app)
    if not args.links_only:
        psql = shutil.which(os.environ.get("PSQL", "psql"))
        if not psql:
            parser.error("psql is required for the desktop smoke test (set PSQL to its path)")
        smoke_test(app, psql)


if __name__ == "__main__":
    main()
