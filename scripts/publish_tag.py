"""Stage exactly the tested PollyDB archives and publish a verified GitHub draft."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

from release_sync import packages, validate, version


def checksum(path):
    with path.open("rb") as stream:
        return "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest()


def inventory(directory, tag=None):
    paths = sorted(p for p in directory.glob("*/*") if p.is_file())
    if not paths:
        raise ValueError("No release archives")
    if tag is None:
        # Dry runs use the v.mod version selected by the packaging workflow.
        tag = paths[0].name.removeprefix("pollydb-").removeprefix("desktop-").split("-")[0]
    expected = packages(tag)
    files = {path.name: path for path in paths}
    if len(paths) != len(expected) or set(files) != expected:
        raise ValueError(f"Expected eight unique archives for {tag}. "
                         f"Missing {expected - files.keys()}, unexpected {files.keys() - expected}")
    return files


def prepare(directory, tag=None):
    files = inventory(directory, tag)
    sums = directory / "SHA256SUMS"
    sums.write_text("".join(f"{checksum(files[n])[7:]}  {n}\n" for n in sorted(files)))
    print(sums.read_text(), end="")


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def verify_ref(tag):
    ref = f"refs/tags/{tag}"
    remote = subprocess.check_output(
        ["git", "ls-remote", "origin", ref, ref + "^{}"], text=True)
    refs = {name: sha for sha, name in (line.split() for line in remote.splitlines())}
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    if refs.get(ref + "^{}", refs.get(ref)) != head:
        raise ValueError("Release tag moved or disappeared")


def publish(directory, tag):
    files = inventory(directory, tag)
    files["SHA256SUMS"] = directory / "SHA256SUMS"
    expected = {n: checksum(p) for n, p in files.items()}
    validate(files["SHA256SUMS"].read_bytes(), {
        name: value.removeprefix("sha256:") for name, value in expected.items() if name != "SHA256SUMS"
    })
    verify_ref(tag)
    releases = json.loads(gh("release", "list", "--limit", "100", "--json",
                             "tagName,isLatest,isDraft,isPrerelease"))
    latest = next((r["tagName"] for r in releases if r["isLatest"]), None)
    if latest and version(tag) < version(latest):
        raise ValueError(f"Refusing to supersede {latest} with {tag}")
    existing = next((r for r in releases if r["tagName"] == tag), None)
    if not existing:
        gh("release", "create", tag, "--verify-tag", "--draft",
           "--generate-notes", "--title", "PollyDB " + tag)
    elif existing["isPrerelease"]:
        raise ValueError("Refusing to promote an existing prerelease")

    def remote_digests():
        data = json.loads(gh("release", "view", tag, "--json", "assets"))
        return {a["name"]: a["digest"] for a in data["assets"]}

    remote = remote_digests()
    if not remote.items() <= expected.items():
        raise ValueError("Conflicting release assets, refusing to overwrite")
    missing = [str(files[n]) for n in files if n not in remote]
    if missing:
        if existing and not existing["isDraft"]:
            raise ValueError("Refusing to modify a published release")
        gh("release", "upload", tag, *missing)
    if remote_digests() != expected:
        raise ValueError("GitHub attachment verification failed")
    verify_ref(tag)
    if not existing or existing["isDraft"]:
        gh("release", "edit", tag, "--draft=false", "--latest", "--verify-tag")
    print(f"Published and verified {tag}")


if __name__ == "__main__":
    mode, directory = sys.argv[1:]
    ref = os.environ["GITHUB_REF"]
    tag = ref.removeprefix("refs/tags/") if os.environ["GITHUB_EVENT_NAME"] == "push" else None
    if mode == "prepare":
        prepare(Path(directory), tag)
    elif mode == "publish" and tag and ref.startswith("refs/tags/"):
        publish(Path(directory), tag)
    else:
        raise SystemExit("Publishing requires a stable tag push")
