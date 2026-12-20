#!/usr/bin/env python3
"""Package and smoke-test the native polly and pollyd binaries built in CI."""

import argparse
import ctypes as c
import json
import os
from pathlib import Path
import platform
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import zipfile


def output(*args):
    return subprocess.check_output(args, text=True)


def copy_license_files(source, destination):
    for item in source.iterdir():
        if item.is_file() and item.name.upper().startswith(("LICENSE", "COPYING", "NOTICE")):
            destination.mkdir(parents=True, exist_ok=True)
            shutil.copy2(item, destination / item.name)


def copy_notices(notices, system):
    copy_license_files(Path("vsql"), notices / "vsql")
    copy_license_files(Path(".ci-deps/usearch"), notices / "usearch")
    copy_license_files(Path(os.environ["VMODULES"]) / "vmarkdown", notices / "vmarkdown")
    copy_license_files(Path(shutil.which("v")).resolve().parent, notices / "vlang")
    host = next(line.split()[1] for line in output("rustc", "-vV").splitlines()
                if line.startswith("host:"))
    metadata = json.loads(output(
        "cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", host,
        "--manifest-path", "thirdparty/pgwire_bridge/Cargo.toml",
    ))
    crate_notices = notices / "rust"
    crate_notices.mkdir()
    inventory = []
    for package in sorted(metadata["packages"], key=lambda item: (item["name"], item["version"])):
        if not package["source"]:
            continue
        name = f'{package["name"]}-{package["version"]}'
        inventory.append(f'{name}\t{package["license"] or "see license files"}')
        root = Path(package["manifest_path"]).parent
        copy_license_files(root, crate_notices / name)
        if package["license_file"]:
            source = root / package["license_file"]
            (crate_notices / name).mkdir(exist_ok=True)
            shutil.copy2(source, crate_notices / name / source.name)
    (crate_notices / "dependencies.tsv").write_text("\n".join(inventory) + "\n", encoding="utf-8")

    if system == "Windows":
        base = Path(os.environ["VCPKG_INSTALLATION_ROOT"]) / "installed/x64-windows/share"
        for package in ("sqlite3", "xxhash"):
            shutil.copy2(base / package / "copyright", notices / f"{package}-copyright.txt")
    elif system == "Darwin":
        for package in ("sqlite", "xxhash", "bdw-gc"):
            if package != "bdw-gc" or subprocess.run(
                ["brew", "list", "--versions", package], stdout=subprocess.DEVNULL
            ).returncode == 0:
                prefix = os.getenv("POLLY_RELEASE_XXHASH_PREFIX") if package == "xxhash" else None
                copy_license_files(Path(prefix or output("brew", "--prefix", package).strip()), notices / package)
    else:
        for package in ("libsqlite3-0", "libxxhash0", "libgc1"):
            source = Path("/usr/share/doc") / package / "copyright"
            if source.exists():
                shutil.copy2(source, notices / f"{package}-copyright.txt")


def bundle_linux(binaries, library):
    library.mkdir()
    shutil.copy2(Path("thirdparty/native/lib/libusearch_c.so"), library)
    for binary in binaries:
        for line in output("ldd", binary).splitlines():
            name, separator, found = line.strip().partition(" => ")
            if not separator:
                continue
            if found == "not found":
                raise RuntimeError(f"{binary.name}: dependency {name} is missing")
            if name.startswith(("libsqlite3.so.", "libxxhash.so.", "libgc.so.", "libusearch_c.so")):
                path = Path(found.split(" (", 1)[0])
                shutil.copy2(path, library / name)
        subprocess.run(["patchelf", "--set-rpath", "$ORIGIN/lib", binary], check=True)


def macho_dependencies(path):
    return [line.strip().rsplit(" (compatibility version", 1)[0]
            for line in output("otool", "-L", path).splitlines()[1:]]


def macho_rpaths(path):
    return re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+?) \(offset \d+\)",
                      output("otool", "-l", path))


def bundle_macos(binaries, library):
    library.mkdir()
    pending = [(binary, Path("build") / binary.name) for binary in binaries]
    usearch = Path("thirdparty/native/lib/libusearch_c.dylib")
    bundled_usearch = library / usearch.name
    shutil.copy2(usearch, bundled_usearch)
    bundled_usearch.chmod(0o755)
    pending.append((bundled_usearch, usearch))
    staged = {usearch.name: usearch}
    for target, original in pending:
        edits = []
        for dependency in macho_dependencies(original):
            if dependency.startswith(("/usr/lib/", "/System/Library/")):
                continue
            name = Path(dependency).name
            bundled = library / name
            if target == bundled:
                continue  # A dylib's ID appears first in otool -L.
            if name not in staged:
                possible = [Path(dependency.replace("@loader_path", str(original.parent.resolve())))]
                if dependency.startswith("@rpath/"):
                    possible = [
                        Path(path.replace("@loader_path", str(original.parent.resolve()))
                             .replace("@executable_path", str(Path("build").resolve()))) / name
                        for path in macho_rpaths(original)
                    ]
                source = next((path for path in possible if path.is_file()), None)
                if source is None:
                    raise RuntimeError(f"{original}: cannot locate {dependency} in {possible}")
                shutil.copy2(source, bundled)
                bundled.chmod(0o755)
                staged[name] = source
                pending.append((bundled, source))
            local = f"@loader_path/{'lib/' if target.parent != library else ''}{name}"
            edits.extend(("-change", dependency, local))
        if target.parent == library:
            edits.extend(("-id", f"@rpath/{target.name}"))
        if edits:
            subprocess.run(["install_name_tool", *edits, target], check=True)
        subprocess.run(["codesign", "--force", "--sign", "-", target], check=True)
        subprocess.run(["codesign", "--verify", target], check=True)


def smoke_test_usearch(extracted):
    library_name = {
        "Linux": "lib/libusearch_c.so",
        "Darwin": "lib/libusearch_c.dylib",
        "Windows": "libusearch_c.dll",
    }[platform.system()]
    library = c.CDLL(str(extracted / library_name))

    class Options(c.Structure):
        _fields_ = [
            ("metric_kind", c.c_int), ("metric", c.c_void_p), ("quantization", c.c_int),
            ("dimensions", c.c_size_t), ("connectivity", c.c_size_t),
            ("expansion_add", c.c_size_t), ("expansion_search", c.c_size_t), ("multi", c.c_bool),
        ]

    err_ptr = c.POINTER(c.c_char_p)
    handle = c.c_void_p
    key = c.c_uint64
    signatures = {
        "usearch_init": (handle, (c.POINTER(Options), err_ptr)),
        "usearch_reserve": (None, (handle, c.c_size_t, err_ptr)),
        "usearch_add": (None, (handle, key, c.c_void_p, c.c_int, err_ptr)),
        "usearch_search": (c.c_size_t, (
            handle, c.c_void_p, c.c_int, c.c_size_t, c.POINTER(key), c.POINTER(c.c_float), err_ptr,
        )),
        "usearch_free": (None, (handle, err_ptr)),
    }
    for name, (result_type, arg_types) in signatures.items():
        function = getattr(library, name)
        function.restype = result_type
        function.argtypes = arg_types

    def call(name, *args):
        error = c.c_char_p()
        result = getattr(library, name)(*args, c.byref(error))
        if error.value:
            raise RuntimeError(f"{name}: {error.value.decode(errors='replace')}")
        return result

    cosine, f32 = 1, 1
    index = call("usearch_init", c.byref(Options(metric_kind=cosine, quantization=f32, dimensions=2)))
    if not index:
        raise RuntimeError("USearch failed to create index")
    try:
        call("usearch_reserve", index, 2)
        vector = c.c_float * 2
        call("usearch_add", index, 1, vector(1, 0), f32)
        call("usearch_add", index, 2, vector(0, 1), f32)
        keys, distances = (key * 2)(), vector()
        count = call("usearch_search", index, vector(0.95, 0.05), f32, 2, keys, distances)
        if count != 2 or list(keys) != [1, 2] or not distances[0] < distances[1]:
            raise RuntimeError(f"unexpected USearch ranking: {count}, {list(keys)}, {list(distances)}")
    finally:
        call("usearch_free", index)
    print(f"Extracted USearch library passed the nearest-neighbor check: {library_name}", flush=True)


def verify_daemon_version(daemon, tag, env):
    expected = f"pollyd {tag.removeprefix('v')}"
    with tempfile.TemporaryDirectory(prefix="polly-version-") as cwd:
        for flag in ("--version", "-V", "version"):
            result = subprocess.run([daemon.resolve(), flag], cwd=cwd, env=env,
                                    capture_output=True, text=True, timeout=15)
            if result.returncode or result.stdout.strip() != expected:
                raise RuntimeError(f"{daemon} {flag}: expected {expected!r}, "
                                   f"got {result.stdout!r} (exit {result.returncode}): {result.stderr}")
    print(f"Verified extracted daemon: {expected}", flush=True)


def smoke_test(extracted, suffix, pg_config, tag):
    env = dict(os.environ)
    for name in ("LD_LIBRARY_PATH", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH"):
        env.pop(name, None)
    if suffix:
        native = (Path.cwd() / "thirdparty/native/bin").resolve()
        env["PATH"] = os.pathsep.join(item for item in env.get("PATH", "").split(os.pathsep)
                                      if Path(item).resolve() != native)
    env["POLLYTREE_META_DIR"] = str(extracted.parent / "smoke-meta")
    polly = extracted / f"polly{suffix}"
    daemon = extracted / f"pollyd{suffix}"
    verify_daemon_version(daemon, tag, env)
    result = subprocess.run([polly, "sql", "--engine", "memory", "--json", "VALUES (42)"],
                            cwd=extracted.parent, env=env, check=True, text=True,
                            capture_output=True)
    if json.loads(result.stdout)[0]["rows"] != [["42"]]:
        raise RuntimeError(result.stdout)
    subprocess.run([daemon, "--help"], cwd=extracted.parent, env=env, check=True,
                   stdout=subprocess.DEVNULL, timeout=15)
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    with subprocess.Popen([daemon, "--trust-local", "--engine", "memory", "--pg-port", str(port)],
                          cwd=extracted.parent, env=env, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) as server:
        try:
            deadline = time.monotonic() + 15
            while True:
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                        break
                except OSError:
                    if server.poll() is not None:
                        raise RuntimeError(server.stdout.read())
                    if time.monotonic() >= deadline:
                        raise RuntimeError("packaged pollyd did not listen")
                    time.sleep(0.1)
        finally:
            if server.poll() is None:
                server.terminate()
                server.wait(timeout=10)
    if pg_config:
        subprocess.run(["python3", "scripts/pgwire_compare.py", "--pollyd", daemon,
                        "--pg-config", pg_config], env=env, check=True)
    # Windows locks a loaded DLL until the process exits.
    subprocess.run([sys.executable, Path(__file__).resolve(), "--verify-usearch", extracted],
                   cwd=extracted.parent, env=env, check=True, timeout=15)
    print(f"Extracted binaries passed smoke tests: {extracted.name}", flush=True)


def make_archive(output_dir, work, package, suffix):
    base = output_dir.resolve() / package
    if not suffix:
        return shutil.make_archive(str(base), "gztar", work, package)
    archive = Path(f"{base}.zip")
    # Cargo registry sources can carry Unix epoch timestamps, before ZIP's minimum date.
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED, strict_timestamps=False) as output_zip:
        for item in sorted((work / package).rglob("*")):
            if item.is_file():
                output_zip.write(item, item.relative_to(work))
    return archive


def verify_desktop_archive(archive):
    with zipfile.ZipFile(archive) as package:
        files = {Path(item.filename) for item in package.infolist() if not item.is_dir()}
    if platform.system() == "Darwin":
        bin_dir = Path("PollyDB.app/Contents/MacOS")
        actual = {path.name for path in files if path.parent == bin_dir and not path.name.startswith("._")}
        expected = {"PollyDB", "polly", "pollyd"}
    else:
        actual = {path.name for path in files if path.suffix.lower() == ".exe"}
        expected = {"PollyDB.exe", "polly.exe", "pollyd.exe"}
        if not {Path(name) for name in expected}.issubset(files):
            raise RuntimeError(f"{archive}: Windows binaries must be alongside PollyDB.exe")
    if actual != expected or any(
        path.name.lower().lstrip("._").startswith(("agentview", "ai_pr_demo", "pollylink_sidecar")) for path in files
    ):
        raise RuntimeError(f"{archive}: unexpected desktop payload: {sorted(actual)}")
    print(f"Verified desktop executables: {', '.join(sorted(expected))}; no demos")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", nargs="?")
    parser.add_argument("--verify-usearch", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--output", type=Path, default=Path("dist"))
    parser.add_argument("--export-notices", type=Path, help="copy bundled notices for the desktop package")
    parser.add_argument("--verify-desktop", type=Path, help="verify the desktop ZIP executable layout")
    parser.add_argument("--pg-config", help="run the PostgreSQL comparison with the extracted pollyd")
    args = parser.parse_args()
    if args.verify_desktop:
        verify_desktop_archive(args.verify_desktop)
        return
    if args.verify_usearch:
        smoke_test_usearch(args.verify_usearch)
        return
    if not args.tag:
        parser.error("a release tag is required")
    system = platform.system()
    arch = {"AMD64": "x86_64", "aarch64": "arm64"}.get(platform.machine(), platform.machine())
    platform_name = "macos" if system == "Darwin" else system.lower()
    package = f"pollydb-{args.tag}-{platform_name}-{arch}"
    suffix = ".exe" if system == "Windows" else ""
    linux_cpu = {"x86_64": "x86-64", "arm64": "ARM64"}.get(arch, arch)
    requirements = {
        "Linux": f"Built and tested on Ubuntu 24.04 ({linux_cpu}) with glibc.",
        "Darwin": "Built and tested on macOS 15. The executables are ad-hoc signed.",
        "Windows": "Built and tested on Windows x64. Requires the Microsoft Visual C++ x64 runtime.",
    }
    args.output.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="polly-release-") as scratch:
        work = Path(scratch)
        stage = work / package
        stage.mkdir()
        binaries = [stage / f"{name}{suffix}" for name in ("polly", "pollyd")]
        for binary in binaries:
            shutil.copy2(Path("build") / binary.name, binary)
        if system == "Linux":
            bundle_linux(binaries, stage / "lib")
        elif system == "Darwin":
            bundle_macos(binaries, stage / "lib")
        else:
            for name in ("sqlite3.dll", "xxhash.dll", "libusearch_c.dll"):
                shutil.copy2(Path("thirdparty/native/bin") / name, stage / name)

        notices = stage / "licenses"
        notices.mkdir()
        copy_notices(notices, system)
        revision = output("git", "rev-parse", "HEAD").strip()
        (stage / "README.txt").write_text(
            f"PollyDB {args.tag} ({revision})\n{requirements[system]}\n"
            "Keep the bundled libraries alongside the executables.\n"
            "Start with polly --help and pollyd --help.\n"
            "These binaries are built with USearch support. Its shared library is bundled.\n",
            encoding="utf-8",
        )
        archive = make_archive(args.output, work, package, suffix)
        extraction = work / "extracted"
        shutil.unpack_archive(archive, extraction)
        extracted = extraction / package
        expected = {binary.name for binary in binaries}
        support = {"README.txt", "licenses", "lib"} if not suffix else {
            "README.txt", "licenses", "sqlite3.dll", "xxhash.dll", "libusearch_c.dll",
        }
        if {item.name for item in extracted.iterdir()} != expected | support:
            raise RuntimeError("Headless release has unexpected contents")
        print(f"Verified headless payload: {', '.join(sorted(expected))}; no app or demos", flush=True)
        smoke_test(extracted, suffix, args.pg_config, args.tag)
        if args.export_notices:
            shutil.copytree(notices, args.export_notices, dirs_exist_ok=True)
        print(archive)


if __name__ == "__main__":
    main()
