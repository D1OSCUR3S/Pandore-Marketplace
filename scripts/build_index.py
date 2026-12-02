#!/usr/bin/env python3
"""Build one archive per addon, publish missing GitHub Releases, write index.json.

Reads addons/<id>/manifest.toml for every addon folder. See README.md.
Standard library only, Python 3.11 or newer.
"""

import argparse
import gzip
import hashlib
import io
import json
import os
import re
import stat
import subprocess
import sys
import tarfile
import tempfile
import tomllib
from pathlib import Path, PurePosixPath

REPO = "D1OSCUR3S/Pandore-Marketplace"
REPO_URL = f"https://github.com/{REPO}"
ROOT = Path(__file__).resolve().parent.parent

# Limits enforced by Pandore (crates/pandore-core/src/sources.rs).
MAX_INDEX_BYTES = 1024 * 1024
MAX_ARTIFACT_BYTES = 64 * 1024 * 1024
MAX_UNPACKED_BYTES = 256 * 1024 * 1024
MAX_ARCHIVE_ENTRIES = 4096
MAX_ICON_BYTES = 64 * 1024
MAX_NAME_CHARS = 64
MAX_DESCRIPTION_CHARS = 1000

OSES = {"macos", "linux", "windows"}
ARCHES = {"arm64", "x86_64"}
# Semver without build metadata: "+" is refused because the version ends up
# in a Release tag, an asset name and a URL.
SEMVER = re.compile(
    r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(-(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*)?"
)
SEGMENT = re.compile(r"[a-z0-9-]+")


class Fail(Exception):
    pass


def warn(msg):
    print(f"warning: {msg}", file=sys.stderr)


def info(msg):
    print(msg, file=sys.stderr)


def is_junk(name):
    return name.startswith("._") or name in (".DS_Store", "__MACOSX")


def is_valid_id(s):
    # Same rule as Pandore's manifest::is_valid_id.
    parts = s.split(".")
    return len(s) <= 128 and len(parts) >= 2 and all(SEGMENT.fullmatch(p) for p in parts)


def is_valid_cap_name(s):
    # Same rule as Pandore's capabilities::is_valid_name.
    parts = s.split(".")
    return len(parts) == 2 and all(SEGMENT.fullmatch(p) for p in parts)


def is_https_url(s):
    # Same rule as Pandore's manifest::is_https_url.
    if not s.startswith("https://") or any(c.isspace() for c in s):
        return False
    return re.split(r"[/?#]", s[len("https://"):])[0] != ""


def check_path(addon_dir, field, value, want_dir=False):
    """A manifest path: relative, no "..", inside the folder, no links, exists."""
    if not isinstance(value, str) or not value or "\\" in value:
        raise Fail(f"{field}: invalid path {value!r}")
    p = PurePosixPath(value)
    if p.is_absolute() or any(part in ("..", ".") for part in value.split("/")):
        raise Fail(f"{field}: path must be relative, without '.' or '..': {value!r}")
    current = addon_dir
    for part in p.parts:
        if is_junk(part):
            raise Fail(f"{field}: references a junk file: {value!r}")
        current = current / part
        if current.is_symlink():
            raise Fail(f"{field}: path is or goes through a symlink: {value!r}")
    if want_dir:
        if not current.is_dir():
            raise Fail(f"{field}: directory not found: {value!r}")
    elif not current.is_file():
        # is_file() follows links, but no part of the path is a link here.
        raise Fail(f"{field}: regular file not found: {value!r}")


def capability_list(caps, key):
    entries = caps.get(key, [])
    if not isinstance(entries, list):
        raise Fail(f"capabilities.{key} must be a list")
    out = []
    for i, e in enumerate(entries):
        name = e.get("name") if isinstance(e, dict) else None
        if not isinstance(name, str) or not is_valid_cap_name(name):
            raise Fail(f"capabilities.{key}[{i}].name is invalid: {name!r}")
        entry = {"name": name}
        if "scope" in e:
            scope = e["scope"]
            if not isinstance(scope, list) or not all(isinstance(x, str) for x in scope):
                raise Fail(f"capabilities.{key}[{i}].scope must be a list of strings")
            entry["scope"] = scope
        # "reason" is never copied.
        out.append(entry)
    return out


def read_addon(addon_dir):
    """Validates one addon folder. Returns (index entry without artifacts, platforms)."""
    name = addon_dir.name
    if name.startswith(".") or "/" in name or "\\" in name:
        raise Fail("folder name must be a plain path segment not starting with '.'")
    if addon_dir.is_symlink():
        raise Fail("addon folder must not be a symlink")
    manifest_path = addon_dir / "manifest.toml"
    if manifest_path.is_symlink() or not manifest_path.is_file():
        raise Fail("manifest.toml must be a regular file")
    try:
        m = tomllib.loads(manifest_path.read_text(encoding="utf-8"))
    except (tomllib.TOMLDecodeError, UnicodeDecodeError) as e:
        raise Fail(f"manifest.toml is not valid TOML: {e}")

    for field in ("id", "version", "tier", "api"):
        if not isinstance(m.get(field), str) or not m[field]:
            raise Fail(f"missing or empty field: {field}")
    addon_id, version, tier, api = m["id"], m["version"], m["tier"], m["api"]
    if not is_valid_id(addon_id):
        raise Fail(f"invalid id {addon_id!r}: lowercase reverse-domain, [a-z0-9-] segments")
    if name != addon_id:
        raise Fail(f"folder name must equal the id {addon_id!r}")
    if not SEMVER.fullmatch(version):
        raise Fail(f"invalid version {version!r}: semver without build metadata ('+')")
    if tier not in ("wasm", "native"):
        raise Fail(f"unknown tier {tier!r}")

    caps = m.get("capabilities", {})
    if not isinstance(caps, dict):
        raise Fail("capabilities must be a table")
    required = capability_list(caps, "required")
    optional = capability_list(caps, "optional")

    # Every field of manifest.toml that holds a path.
    if "icon" in m:
        check_path(addon_dir, "icon", m["icon"])
    entry = m.get("entry", {})
    if isinstance(entry, dict) and "module" in entry:
        check_path(addon_dir, "entry.module", entry["module"])
    loc = m.get("localization", {})
    if isinstance(loc, dict) and "resources" in loc:
        check_path(addon_dir, "localization.resources", loc["resources"], want_dir=True)

    if tier == "wasm":
        if "module" not in entry:
            raise Fail("a wasm addon needs entry.module")
        platforms = ["any"]
    else:
        binaries = m.get("binaries", [])
        if not isinstance(binaries, list) or not binaries:
            raise Fail("a native addon needs at least one [[binaries]] entry")
        platforms = []
        for i, b in enumerate(binaries):
            if not isinstance(b, dict):
                raise Fail(f"binaries[{i}] must be a table")
            if b.get("os") not in OSES or b.get("arch") not in ARCHES:
                raise Fail(f"binaries[{i}]: unknown os/arch {b.get('os')!r}/{b.get('arch')!r}")
            check_path(addon_dir, f"binaries[{i}].path", b.get("path"))
            platform = f"{b['os']}-{b['arch']}"
            if platform in platforms:
                raise Fail(f"binaries[{i}]: duplicate platform {platform}")
            platforms.append(platform)

    homepage = m.get("homepage")
    # Pandore refuses a manifest whose homepage is not an https URL, so the
    # package could never install: fail here instead of falling back.
    if homepage is not None and not (isinstance(homepage, str) and is_https_url(homepage)):
        raise Fail(f"homepage must be an https URL: {homepage!r}")
    origin = homepage or REPO_URL
    name_by_locale, description_by_locale = display_texts(addon_dir, m)
    entry = {
        "id": addon_id,
        "version": version,
        "tier": tier,
        "api": api,
        "capabilities": {"required": required, "optional": optional},
        "artifacts": [],
        "origin": origin,
    }
    if name_by_locale:
        entry["name"] = name_by_locale
    if description_by_locale:
        entry["description"] = description_by_locale
    if "icon" in m:
        icon = (addon_dir / m["icon"]).read_text(encoding="utf-8")
        if len(icon.encode("utf-8")) > MAX_ICON_BYTES or "<svg" not in icon:
            raise Fail(f"icon must be an SVG of at most {MAX_ICON_BYTES} bytes")
        entry["icon"] = icon
    return entry, platforms


def display_texts(addon_dir, m):
    """Name and description by locale, resolved from the addon's locale files.

    A manifest value that is no key of a locale file is taken as literal text.
    """
    loc = m.get("localization", {})
    strings = {}
    if isinstance(loc, dict) and "resources" in loc:
        for f in sorted((addon_dir / loc["resources"]).glob("*.toml")):
            try:
                strings[f.stem] = tomllib.loads(f.read_text(encoding="utf-8"))
            except (tomllib.TOMLDecodeError, UnicodeDecodeError) as e:
                raise Fail(f"{f.name} is not valid TOML: {e}")
    out = []
    for field, limit in (("name", MAX_NAME_CHARS), ("description", MAX_DESCRIPTION_CHARS)):
        key = m.get(field)
        texts = {}
        if isinstance(key, str) and key.strip():
            for locale, table in strings.items():
                if isinstance(table.get(key), str):
                    texts[locale] = table[key]
            if not texts:
                default = loc.get("default_locale", "en") if isinstance(loc, dict) else "en"
                texts[default] = key
        for locale, text in texts.items():
            if not text.strip() or len(text) > limit:
                raise Fail(f"{field} ({locale}): blank or longer than {limit} characters")
        out.append(texts)
    return out


def collect_files(addon_dir):
    """Regular files of the folder as sorted POSIX paths. Junk is skipped."""
    files = []
    for dirpath, dirnames, filenames in os.walk(addon_dir):
        for name in sorted(dirnames + filenames):
            full = Path(dirpath) / name
            rel = full.relative_to(addon_dir).as_posix()
            if is_junk(name):
                warn(f"{addon_dir.name}: skipping junk {rel}")
                if name in dirnames:
                    dirnames.remove(name)
                continue
            mode = full.lstat().st_mode
            if stat.S_ISLNK(mode):
                raise Fail(f"symlink not allowed: {rel}")
            if stat.S_ISREG(mode):
                files.append(rel)
            elif not stat.S_ISDIR(mode):
                raise Fail(f"special file not allowed: {rel}")
    files.sort()
    if len(files) > MAX_ARCHIVE_ENTRIES:
        raise Fail(f"{len(files)} files, more than {MAX_ARCHIVE_ENTRIES}")
    return files


def build_tar(addon_dir, files):
    """Reproducible uncompressed tar: fixed owner, mtime and modes, no links."""
    buf = io.BytesIO()
    total = 0
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tar:
        for rel in files:
            full = addon_dir / rel
            st = full.lstat()
            total += st.st_size
            if total > MAX_UNPACKED_BYTES:
                raise Fail(f"more than {MAX_UNPACKED_BYTES} bytes once unpacked")
            ti = tarfile.TarInfo(rel)
            ti.type = tarfile.REGTYPE
            ti.size = st.st_size
            ti.mode = 0o755 if st.st_mode & 0o111 else 0o644
            ti.mtime = 0
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = ""
            with open(full, "rb") as f:
                tar.addfile(ti, f)
    return buf.getvalue()


def gzip_bytes(data):
    out = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=out, mtime=0) as gz:
        gz.write(data)
    return out.getvalue()


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def gh(*args):
    env = dict(os.environ)
    if "GITHUB_TOKEN" in env and "GH_TOKEN" not in env:
        env["GH_TOKEN"] = env["GITHUB_TOKEN"]
    return subprocess.run(["gh", *args], capture_output=True, text=True, env=env)


def release_exists(tag):
    """True, False, or None when the check is impossible (no gh, auth, network)."""
    try:
        r = gh("release", "view", tag, "--repo", REPO, "--json", "tagName")
    except FileNotFoundError:
        return None
    if r.returncode == 0:
        return True
    if "release not found" in r.stderr.lower():
        return False
    info(f"gh: {r.stderr.strip()}")
    return None


def published_tar(tag, asset, workdir):
    """Downloads the published asset. Returns (gzip bytes, decompressed tar)."""
    d = Path(workdir) / "published" / tag
    d.mkdir(parents=True, exist_ok=True)
    r = gh("release", "download", tag, "--repo", REPO, "--pattern", asset, "--dir", str(d))
    path = d / asset
    if r.returncode != 0 or not path.is_file():
        raise Fail(f"release {tag} exists but its asset {asset} cannot be downloaded: "
                   f"{r.stderr.strip()}")
    data = path.read_bytes()
    return data, gzip.decompress(data)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--dry-run", action="store_true",
                    help="build and verify, create no Release, print the index to stdout")
    args = ap.parse_args()

    addons_dir = ROOT / "addons"
    manifests = sorted(addons_dir.glob("*/manifest.toml")) if addons_dir.is_dir() else []
    errors = []
    built = []  # (entry, platforms, tar, tgz)
    seen = {}

    with tempfile.TemporaryDirectory() as work:
        # Phase 1: validate and build everything before touching any Release.
        for manifest in manifests:
            addon_dir = manifest.parent
            try:
                entry, platforms = read_addon(addon_dir)
                if entry["id"] in seen:
                    raise Fail(f"id {entry['id']} already declared by addons/{seen[entry['id']]}")
                seen[entry["id"]] = addon_dir.name
                tar = build_tar(addon_dir, collect_files(addon_dir))
                tgz = gzip_bytes(tar)
                if len(tgz) > MAX_ARTIFACT_BYTES:
                    raise Fail(f"archive is {len(tgz)} bytes, more than {MAX_ARTIFACT_BYTES}")
                built.append((entry, platforms, tar, tgz))
            except Fail as e:
                errors.append(f"addons/{addon_dir.name}: {e}")
        if errors:
            for e in errors:
                print(f"error: {e}", file=sys.stderr)
            return 1

        # Phase 2: reuse existing Releases, create missing ones.
        for entry, platforms, tar, tgz in sorted(built, key=lambda b: b[0]["id"]):
            addon_id = entry["id"]
            tag = f"{addon_id}-{entry['version']}"
            asset = f"{tag}.tar.gz"
            try:
                exists = release_exists(tag)
                if exists is None:
                    if not args.dry_run:
                        raise Fail(f"cannot check release {tag} (gh missing, no auth or no network)")
                    info(f"{addon_id}: release check skipped for {tag}, using the local hash")
                    digest = sha256(tgz)
                elif exists:
                    data, published = published_tar(tag, asset, work)
                    if sha256(published) != sha256(tar):
                        raise Fail(f"release {tag} exists with different content: bump the version")
                    digest = sha256(data)
                    info(f"{addon_id}: release {tag} exists, content matches, reused")
                elif args.dry_run:
                    info(f"{addon_id}: release {tag} would be created")
                    digest = sha256(tgz)
                else:
                    path = Path(work) / asset
                    path.write_bytes(tgz)
                    r = gh("release", "create", tag, str(path), "--repo", REPO,
                           "--title", tag, "--notes", f"{addon_id} {entry['version']}")
                    if r.returncode != 0:
                        raise Fail(f"gh release create {tag} failed: {r.stderr.strip()}")
                    digest = sha256(tgz)
                    info(f"{addon_id}: release {tag} created")
            except Fail as e:
                print(f"error: addons/{addon_id}: {e}", file=sys.stderr)
                return 1
            url = f"{REPO_URL}/releases/download/{tag}/{asset}"
            entry["artifacts"] = [{"platform": p, "url": url, "sha256": digest} for p in platforms]

    index = {"index_version": 1, "addons": [b[0] for b in sorted(built, key=lambda b: b[0]["id"])]}
    text = json.dumps(index, indent=2, ensure_ascii=False) + "\n"
    data = text.encode("utf-8")
    if len(data) > MAX_INDEX_BYTES:
        print(f"error: index.json is {len(data)} bytes, more than {MAX_INDEX_BYTES}", file=sys.stderr)
        return 1
    if args.dry_run:
        sys.stdout.write(text)
    else:
        (ROOT / "index.json").write_bytes(data)
        info(f"wrote index.json with {len(index['addons'])} addon(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
