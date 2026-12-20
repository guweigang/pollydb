"""Publish checksums, mirror stable releases to CNB, and verify public downloads."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

GH = "https://api.github.com/repos/guweigang/pollydb"
CNB = "https://cnb.cool/bullsoft/pollydb"
API = "https://api.cnb.cool/bullsoft/pollydb/-/releases"
BUILD = "https://api.cnb.cool/bullsoft/pollydb/-/build"
ROOT = Path(__file__).resolve().parents[1]
VERSION = ROOT / "website/release.txt"


def version(tag):
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError("Expected vX.Y.Z")
    return tuple(map(int, tag[1:].split(".")))


def packages(tag):
    version(tag)
    return {f"pollydb{kind}-{tag}-{platform}.{ext}"
            for kind in ("", "-desktop")
            for platform in ("linux-arm64", "linux-x86_64", "macos-arm64",
                             "macos-x86_64", "windows-x86_64")
            if not (kind and platform.startswith("linux"))
            for ext in ["zip" if kind or platform.startswith("windows") else "tar.gz"]}


def request(url, data=None, method=None):
    headers = {"Accept": "application/json"}
    if url.startswith(BUILD + "/"):
        headers["Authorization"] = "Bearer " + os.environ["CNB_TRIGGER_TOKEN"]
    elif url.startswith(API):
        headers["Authorization"] = "Bearer " + os.environ["CNB_TOKEN"]
    elif url.startswith(GH) and os.getenv("GH_TOKEN"):
        headers["Authorization"] = "Bearer " + os.environ["GH_TOKEN"]
    if data is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(data).encode()
    with urlopen(Request(url, data, headers, method=method), timeout=45) as response:
        return json.loads(response.read() or b"{}")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def download(url):
    with urlopen(url, timeout=180) as response:
        return response.read()


def checksums(tag, assets):
    expected = packages(tag)
    if not expected.issubset(assets):
        print("Waiting for", sorted(expected - assets.keys()))
        return None
    return {name: assets[name]["digest"].removeprefix("sha256:") for name in expected}


def validate(sums, expected):
    entries = [line.split() for line in sums.decode().splitlines() if line.strip()]
    actual = {name: value for value, name in entries}
    if (len(entries) != len(expected) or actual != expected or
            not all(re.fullmatch("[a-f0-9]{64}", value) for value in actual.values())):
        raise ValueError("SHA256SUMS differs from GitHub digests")


def sync_refs(tag):
    ref = "refs/tags/" + tag
    def git(*args):
        return subprocess.check_output(["git", *args], text=True).strip()
    source = "https://github.com/guweigang/pollydb.git"
    remote = git("ls-remote", CNB, ref)
    if remote and git("ls-remote", source, ref) != remote:
        raise ValueError("CNB tag already points elsewhere")
    if git("rev-parse", "--is-shallow-repository") == "true":
        git("fetch", "--unshallow", "--no-tags", "origin", "main")
    local = "refs/mirror/" + tag
    git("fetch", "--no-tags", "origin" if remote else source, ref + ":" + local)
    sha = git("rev-parse", local + "^{commit}")
    base = git("merge-base", "HEAD", sha)
    if base not in (sha, git("rev-parse", "HEAD")):
        raise ValueError("CNB main has diverged")
    if not remote:
        git("push", "origin", local + ":" + ref)
    if base != sha:
        git("push", "origin", sha + ":refs/heads/main")


def upload(path, name, data):
    info = request(path + "/asset-upload-url",
                   dict(asset_name=name, size=len(data), overwrite=False, ttl=0))
    verify = info["verify_url"]
    if verify.startswith("/"):
        verify = "https://api.cnb.cool" + verify
    if not verify.startswith(path + "/asset-upload-confirmation/") or not info["upload_url"].startswith("https://"):
        raise ValueError("Unexpected upload endpoint")
    with urlopen(Request(info["upload_url"], data=data, method="PUT"), timeout=240):
        pass
    request(verify, {})


def mirror(release, assets, hashes):
    tag = release["tag_name"]
    try:
        target = request(API + "/tags/" + tag)
    except HTTPError as exc:
        if exc.code != 404:
            raise
        target = None
    if not target:
        # Draft releases may be absent from the public tag lookup.
        target = next((r for r in request(API) if r["tag_name"] == tag), None)
    sync_refs(tag)
    if not target:
        target = request(API, dict(tag_name=tag, name=release["name"] or "PollyDB " + tag,
                                   body=release["body"] or "", draft=True, make_latest="false"))
    path = API + "/" + str(target["id"])
    existing = {a["name"]: a for a in target["assets"] or []}
    for name, value in hashes.items():
        if name in existing:
            if existing[name]["hash_value"] != value:
                raise ValueError("Conflicting CNB attachment " + name)
            continue
        data = download(assets[name]["browser_download_url"])
        if digest(data) != value:
            raise ValueError("Download mismatch " + name)
        upload(path, name, data)
    verified = {a["name"]: a["hash_value"] for a in request(path)["assets"]}
    if not hashes.items() <= verified.items():
        raise ValueError("CNB verification failed")
    if target["draft"]:
        request(path, dict(draft=False, make_latest="true"), "PATCH")
    print(tag, "CNB verified", len(hashes), "assets")


def trigger_mirror(tag):
    result = request(BUILD + "/start", dict(
        branch="main", event="api_trigger", sync="false",
        title=f"Mirror PollyDB {tag}", env={"POLLY_RELEASE_TAG": tag}))
    sn = result.get("sn", "")
    if not result.get("success") or not re.fullmatch(r"[a-zA-Z0-9_-]+", sn):
        raise RuntimeError("CNB did not accept the build")
    print("CNB build", sn, flush=True)
    deadline = time.monotonic() + 900
    while time.monotonic() < deadline:
        time.sleep(6)
        status = request(BUILD + "/status/" + sn)["status"]
        if status == "success":
            print("CNB mirror completed", sn, flush=True)
            return
        if status.lower() in ("failed", "fail", "failure", "error", "canceled",
                              "cancelled", "timeout", "stopped", "skipped"):
            raise RuntimeError(f"CNB build {sn} ended with {status}")
    raise TimeoutError(f"CNB build {sn} did not complete within 15 minutes")


def run(mode):
    if mode not in ("checksums", "mirror", "website", "verify", "publish"):
        raise ValueError(mode)
    suffix = "tags/" + os.environ["RELEASE_TAG"] if mode == "checksums" else "latest"
    release = request(GH + "/releases/" + suffix)
    tag = release["tag_name"]
    version(tag)
    if mode != "checksums" and (release["draft"] or release["prerelease"]):
        raise ValueError("Stable releases only")
    expected = os.getenv("POLLY_RELEASE_TAG")
    if expected and tag != expected:
        if mode == "mirror":
            raise ValueError("Latest release changed during sync")
        print("Skipping release that is not the latest stable version", expected)
        return
    if mode == "website" and version(tag) <= version(VERSION.read_text().strip()):
        return
    assets = {a["name"]: a for a in release["assets"]}
    hashes = checksums(tag, assets)
    if hashes is None:
        return
    if "SHA256SUMS" not in assets:
        if mode != "checksums":
            print("Waiting for SHA256SUMS")
            return
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "SHA256SUMS"
            file.write_text("".join(f"{hashes[n]}  {n}\n" for n in sorted(hashes)))
            validate(file.read_bytes(), hashes)
            subprocess.run(["gh", "release", "upload", tag, str(file)], check=True)
        return
    if mode == "checksums":
        manifest = subprocess.check_output(["gh", "release", "download", tag, "-p", "SHA256SUMS", "-O", "-"])
    else:
        manifest = download(assets["SHA256SUMS"]["browser_download_url"])
    validate(manifest, hashes)
    hashes["SHA256SUMS"] = digest(manifest)
    if mode == "mirror":
        mirror(release, assets, hashes)
    elif mode in ("website", "verify", "publish"):
        if mode == "publish":
            trigger_mirror(tag)
        for name, value in hashes.items():
            url = f"{CNB}/-/releases/download/{tag}/{name}"
            if digest(download(url)) != value:
                raise ValueError("Public CNB download mismatch " + name)
        print(tag, "public downloads verified")
        if mode != "verify" and version(tag) > version(VERSION.read_text().strip()):
            if request(GH + "/releases/latest")["tag_name"] != tag:
                raise RuntimeError("Latest release changed before website update")
            VERSION.write_text(tag + "\n")


if __name__ == "__main__":
    run(sys.argv[1])
