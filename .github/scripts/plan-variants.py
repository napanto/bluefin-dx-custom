#!/usr/bin/env python3
"""Choose which image variants a CI run builds.

Prints GITHUB_OUTPUT lines: `matrix` (the variants), `prebuild` (the parts to compile
ahead, see build_files/prebuild.sh) and `base` (digest of the amd64 base image).

Manual runs and pushes build what they were asked for. A SCHEDULED run builds a
variant only when the result would differ from the published image:
  * the upstream base changed,
  * a newer kernel is out for a variant that follows one (hwe, vanilla*), or
  * the published image is older than MAX_AGE_DAYS (package updates from the repos).
Whenever something cannot be determined, the variant is built.

Environment: EVENT (github.event_name), VARIANT (a tag or "all"), IMAGE, BASE.
The reasons go to stderr.
"""
import datetime
import json
import os
import re
import subprocess
import sys
import urllib.request
import xml.etree.ElementTree as ET

VARIANTS = [
    {"tag": "lts", "flavor": "stock", "zfs_require": "1"},
    {"tag": "lts-rt", "flavor": "rt-el10", "zfs_require": "0"},
    {"tag": "lts-hwe", "flavor": "hwe", "zfs_require": "0"},
    {"tag": "lts-vanilla", "flavor": "vanilla", "zfs_require": "0"},
    {"tag": "lts-vanilla-rt", "flavor": "vanilla-rt", "zfs_require": "0"},
]
MAX_AGE_DAYS = 7
KOJI = "https://kojipkgs.fedoraproject.org/packages/kernel/"
COPR = ("https://download.copr.fedorainfracloud.org/results/"
        "@kernel-vanilla/fedora/fedora-{rel}-x86_64/")


def fetch(url):
    with urllib.request.urlopen(url, timeout=60) as r:
        return r.read()


def skopeo(*args):
    return json.loads(subprocess.run(["skopeo", "inspect", *args], check=True,
                                     capture_output=True, text=True).stdout)


def version_key(v):
    return [int(x) for x in re.findall(r"\d+", v)]


def base_digest(ref):
    """Digest of the amd64 image behind a tag (same rule as build.yml)."""
    raw = skopeo("--raw", f"docker://{ref}")
    if "manifests" in raw:
        return next(m["digest"] for m in raw["manifests"]
                    if m["platform"]["architecture"] == "amd64")
    return skopeo(f"docker://{ref}")["Digest"]


def newest_vanilla(package, rel):
    """Newest VERSION-RELEASE of a kernel package in the vanilla COPR."""
    root = COPR.format(rel=rel)
    ns = {"r": "http://linux.duke.edu/metadata/repo",
          "c": "http://linux.duke.edu/metadata/common"}
    md = ET.fromstring(fetch(root + "repodata/repomd.xml"))
    href = md.find("r:data[@type='primary']/r:location", ns).get("href")
    tool = "zstd" if href.endswith(".zst") else "gzip"
    xml = subprocess.run([tool, "-dc"], input=fetch(root + href), check=True,
                         capture_output=True).stdout
    found = [p.find("c:version", ns) for p in ET.fromstring(xml).findall("c:package", ns)
             if p.findtext("c:name", namespaces=ns) == package]
    return max((f"{v.get('ver')}-{v.get('rel')}" for v in found), key=version_key)


def newest_fedora(rel):
    """Newest VERSION-RELEASE of the Fedora kernel on Koji (as lib.sh does)."""
    versions = re.findall(r'href="(\d[^"/]*)/"', fetch(KOJI).decode())
    for v in sorted(versions, key=version_key, reverse=True):
        rels = re.findall(rf'href="([^"/]*\.fc{rel})/"', fetch(f"{KOJI}{v}/").decode())
        if rels:
            return f"{v}-{max(rels, key=version_key)}"
    raise LookupError(f"no fc{rel} kernel on Koji")


def reason_to_build(variant, image, base):
    """Why this variant needs a build, or None."""
    labels = skopeo(f"docker://{image}:{variant['tag']}")["Labels"]
    shipped_base = labels["dev.napanto.base.ref"].split("@")[-1]
    if shipped_base != base:
        return f"base changed ({shipped_base[:19]} -> {base[:19]})"
    if variant["flavor"] in ("hwe", "vanilla", "vanilla-rt"):
        shipped = re.sub(r"\.x86_64.*$", "", labels["ostree.linux"])
        rel = re.search(r"\.fc(\d+)$", shipped).group(1)
        if variant["flavor"] == "hwe":
            newest = newest_fedora(rel)
        else:
            newest = newest_vanilla(
                "kernel-rt-core" if variant["flavor"] == "vanilla-rt" else "kernel-core", rel)
        if newest != shipped:
            return f"kernel changed ({shipped} -> {newest})"
    created = datetime.datetime.fromisoformat(
        labels["org.opencontainers.image.created"].replace("Z", "+00:00"))
    age = datetime.datetime.now(datetime.timezone.utc) - created
    if age > datetime.timedelta(days=MAX_AGE_DAYS):
        return f"published image is {age.days} days old"
    return None


def prebuild_jobs(variants, base):
    """One job per machine. Without a known base there is nothing to key on."""
    if not variants or not base:
        return []
    jobs = [{"name": "common", "flavor": "stock", "parts": "strongswan grd waypipe"}]
    for v in variants:
        # stock keeps the base's own kernel and ZFS module.
        if v["flavor"] != "stock":
            jobs.append({"name": f"{v['tag']}-zfs", "flavor": v["flavor"], "parts": "zfs"})
        if v["flavor"] in ("vanilla", "vanilla-rt"):
            jobs.append({"name": f"{v['tag']}-gpu", "flavor": v["flavor"], "parts": "gpu"})
    return jobs


def main():
    wanted = os.environ.get("VARIANT") or "all"
    selected = [v for v in VARIANTS if wanted in ("all", v["tag"])]
    if not selected:
        sys.exit(f"FATAL: unknown variant '{wanted}'")
    try:
        base = base_digest(os.environ["BASE"])
    except Exception as e:  # noqa: BLE001 -- any doubt means: build
        print(f"cannot read the base ({e!r}): building everything", file=sys.stderr)
        base = ""
    if os.environ.get("EVENT") == "schedule" and base:
        keep = []
        for v in selected:
            try:
                why = reason_to_build(v, os.environ["IMAGE"], base)
            except Exception as e:  # noqa: BLE001
                why = f"cannot compare with the published image ({e!r})"
            print(f"{v['tag']}: " + (f"BUILD, {why}" if why else "up to date, skipped"),
                  file=sys.stderr)
            if why:
                keep.append(v)
        selected = keep
    for key, value in (("matrix", selected), ("prebuild", prebuild_jobs(selected, base))):
        print(f"{key}={json.dumps(value, separators=(',', ':'))}")
    print(f"base={base}")


if __name__ == "__main__":
    main()
