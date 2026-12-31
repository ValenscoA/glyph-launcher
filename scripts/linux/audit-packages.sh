#!/usr/bin/env bash
# Defensive security and supply-chain audit for SigilNest Linux artifacts.
#
# Inspects dist/linux/out (or --dir/--artifact) without executing artifacts:
# verifies SHA-256 checksums, extracts/reads tar.gz, AppImage (7z/squashfs),
# .deb (ar+tar), .rpm (rootfs rpm2cpio/cpio or host rpm tools), Arch
# .pkg.tar.zst (zstd+tar) and Flatpak bundles (flatpak/ostree import+checkout),
# audits ELF properties, permissions, sensitive content, build-path leakage,
# package scriptlets, desktop Exec fields and Flatpak finish-args.
#
# Output uses scripts/linux/common.sh [PASS]/[FAIL]/[SKIP]/[INFO]/[WARN]
# records and ends with linux_summary. Exit status is non-zero on any FAIL.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

CLIENT_ID="5754860b-7eec-470b-9c2f-87a49f5e1160"
MAX_GLIBC="${SIGILNEST_MAX_GLIBC:-2.35}"

usage() {
    cat <<'EOF'
Usage: scripts/linux/audit-packages.sh [options]

Audits Linux release artifacts defensively without executing them.

Options:
  --dir <dir>         Directory to scan for artifacts (repeatable).
                      Default: dist/linux/out
  --artifact <path>   Specific artifact file to audit (repeatable). May also
                      be a directory (equivalent to --dir).
  --no-rootfs         Do not use the bwrap rootfs cache for RPM/Flatpak
                      inspection (host tools only; checks are SKIPped if
                      unavailable).
  --help, -h          Show this help.

Checks:
  * SHA-256 verification of sibling checksum files (format, coverage, stale
    entries, path traversal) and internal checksums (portable SHA256SUMS,
    Debian md5sums, Arch .MTREE).
  * Archive safety: path traversal, duplicate entries, symlinks/hardlinks,
    ownership, setuid/setgid, world-writable modes.
  * Content audit: .git metadata, private keys, GitHub/AWS/Slack/JWT/Bearer
    credentials, token/device-code literals, account/profile files, caches,
    test fixtures, Minecraft jars/assets, JDK redistributions, absolute
    development/build paths.
  * Package metadata and unexpected maintainer scripts/scriptlets.
  * Bundled public OAuth client ID 5754860b-7eec-470b-9c2f-87a49f5e1160
    presence in release binaries (intentional public client ID).
  * ELF audit: architecture, PIE, NX, RELRO, RPATH/RUNPATH, NEEDED, max GLIBC.
  * Desktop Exec fields and Flatpak finish-args least privilege.
EOF
}

declare -a discover_dirs=()
declare -a sum_dirs=()
declare -a artifacts=()
use_rootfs=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)
            [[ $# -ge 2 ]] || linux_die "usage" "--dir requires a value"
            discover_dirs+=("$2")
            sum_dirs+=("$2")
            shift 2
            ;;
        --dir=*)
            discover_dirs+=("${1#*=}")
            sum_dirs+=("${1#*=}")
            shift
            ;;
        --artifact)
            [[ $# -ge 2 ]] || linux_die "usage" "--artifact requires a value"
            if [[ -d "$2" ]]; then
                discover_dirs+=("$2")
                sum_dirs+=("$2")
            else
                artifacts+=("$2")
                sum_dirs+=("$(dirname "$2")")
            fi
            shift 2
            ;;
        --artifact=*)
            val="${1#*=}"
            if [[ -d "$val" ]]; then
                discover_dirs+=("$val")
                sum_dirs+=("$val")
            else
                artifacts+=("$val")
                sum_dirs+=("$(dirname "$val")")
            fi
            shift
            ;;
        --no-rootfs)
            use_rootfs=0
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            linux_die "unknown argument" "$1 (use --help)"
            ;;
    esac
done

if [[ "${#discover_dirs[@]}" -eq 0 && "${#artifacts[@]}" -eq 0 ]]; then
    discover_dirs+=("$(linux_out_dir)")
    sum_dirs+=("$(linux_out_dir)")
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-audit.XXXXXX")"
linux_cleanup_register "$work"
mkdir -p "$work/lib" "$work/items"
item_index=0
item_work="$work"

display_path() {
    local p="$1"
    local repo
    repo="$(linux_repo_root)"
    if [[ "$p" == "$repo" ]]; then
        printf '.\n'
    elif [[ "$p" == "$repo"/* ]]; then
        printf '%s\n' "${p#"$repo"/}"
    else
        linux_redact "$p"
    fi
}

consume_results() {
    local file="$1"
    local status name detail
    while IFS='|' read -r status name detail; do
        [[ -z "$status" ]] && continue
        case "$status" in
            PASS) linux_pass "$name" "$detail" ;;
            FAIL) linux_fail "$name" "$detail" ;;
            SKIP) linux_skip "$name" "$detail" ;;
            INFO) linux_info "$name" "$detail" ;;
            WARN) linux_warn "$name" "$detail" ;;
            *) linux_warn "audit-parser" "unrecognized result line: $status|$name|$detail" ;;
        esac
    done < "$file"
}

# ---------------------------------------------------------------------------
# Embedded Python helpers (written to the temporary work directory)
# ---------------------------------------------------------------------------
write_helpers() {
    cat > "$work/lib/tar_inspect.py" <<'PY'
import os
import sys
import tarfile

archive, dest, manifest, label = sys.argv[1:5]
os.makedirs(dest, exist_ok=True)
rows = []
seen = set()
errors = []


def emit_fail(detail):
    detail = str(detail).replace("|", "/").replace("\n", " ")[:300]
    print(f"FAIL|{label}:archive|{detail}")


def norm(name):
    while name.startswith("./"):
        name = name[2:]
    return name.rstrip("/")


def safe_name(name):
    if not name or name.startswith("/") or "\\" in name:
        return False
    if "\n" in name or "\r" in name or "\t" in name:
        return False
    if any(part == ".." for part in name.split("/")):
        return False
    return True


try:
    tf = tarfile.open(archive, "r:*")
except Exception as exc:
    emit_fail(f"cannot open archive: {exc}")
    open(manifest, "w", encoding="utf-8").close()
    sys.exit(0)

with tf:
    for member in tf.getmembers():
        raw = member.name
        name = norm(raw)
        if name in ("", "."):
            continue
        if not safe_name(raw):
            emit_fail(f"unsafe path {raw!r}")
            continue
        if name in seen:
            emit_fail(f"duplicate entry {name}")
        seen.add(name)
        if member.isfile():
            typ = "f"
        elif member.isdir():
            typ = "d"
        elif member.issym():
            typ = "l"
        elif member.islnk():
            typ = "h"
        else:
            typ = "o"
        rows.append((
            typ,
            format(member.mode & 0o7777, "04o"),
            member.uid,
            member.gid,
            member.uname or "",
            member.gname or "",
            member.size,
            name,
            member.linkname or "",
        ))
        if typ == "d":
            os.makedirs(os.path.join(dest, name), exist_ok=True)
        elif typ == "f":
            target = os.path.join(dest, name)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            try:
                src = tf.extractfile(member)
                with open(target, "wb") as out:
                    if src is not None:
                        while True:
                            chunk = src.read(1024 * 1024)
                            if not chunk:
                                break
                            out.write(chunk)
                os.chmod(target, member.mode & 0o7777)
            except Exception as exc:
                emit_fail(f"extract failed for {name}: {exc}")

with open(manifest, "w", encoding="utf-8") as fh:
    for row in rows:
        fh.write("\t".join(str(x) for x in row) + "\n")
PY

    cat > "$work/lib/manifest_scan.py" <<'PY'
import sys

manifest, label, atype = sys.argv[1:4]
expected_prefix = sys.argv[4] if len(sys.argv) > 4 else ""


def emit(status, name, detail):
    detail = str(detail).replace("|", "/").replace("\n", " ")[:300]
    print(f"{status}|{label}:{name}|{detail}")


rows = []
with open(manifest, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) != 9:
            emit("FAIL", "manifest", f"malformed manifest row: {line[:120]}")
            continue
        rows.append(parts)

if not rows:
    emit("FAIL", "manifest", "archive contained no file entries")
    sys.exit(0)

bad_owner = []
bad_setid = []
bad_world = []
links = []
for typ, mode_s, uid_s, gid_s, uname, gname, size_s, name, linkname in rows:
    try:
        mode = int(mode_s, 8)
        uid = int(uid_s)
        gid = int(gid_s)
    except ValueError:
        emit("FAIL", "manifest", f"unparsable mode/owner for {name}")
        continue
    if uid != 0 or gid != 0:
        bad_owner.append(f"{name}({uid}:{gid})")
    if mode & 0o6000:
        bad_setid.append(f"{name}({mode_s})")
    if mode & 0o002:
        bad_world.append(f"{name}({mode_s})")
    if typ in ("l", "h"):
        links.append(f"{name}->{linkname}")

if bad_owner:
    emit("FAIL", "ownership", f"non-root ownership: {', '.join(bad_owner[:5])}")
else:
    emit("PASS", "ownership", "all archive entries owned 0:0 (root/root)")

if bad_setid:
    emit("FAIL", "setuid-setgid", f"setuid/setgid entries: {', '.join(bad_setid[:5])}")
else:
    emit("PASS", "setuid-setgid", "no setuid/setgid entries in archive metadata")

if bad_world:
    emit("FAIL", "world-writable", f"world-writable entries: {', '.join(bad_world[:5])}")
else:
    emit("PASS", "world-writable", "no world-writable entries in archive metadata")

if links:
    emit("FAIL", "links", f"unexpected symlink/hardlink entries: {', '.join(links[:5])}")
else:
    emit("PASS", "links", "no symlink/hardlink entries")

if expected_prefix:
    root_name = expected_prefix.rstrip("/")
    bad_prefix = [r[7] for r in rows if r[7] != root_name and not r[7].startswith(expected_prefix)]
    if bad_prefix:
        emit("FAIL", "archive-root", f"entries outside {expected_prefix}: {', '.join(bad_prefix[:5])}")
    else:
        emit("PASS", "archive-root", f"all entries under {expected_prefix}")
PY

    cat > "$work/lib/audit_sums.py" <<'PY'
import hashlib
import os
import re
import stat
import sys

mode = sys.argv[1]
ARTIFACT_SUFFIXES = (".tar.gz", ".tgz", ".AppImage", ".deb", ".rpm", ".pkg.tar.zst", ".flatpak")
LINE_RE = re.compile(r"^([0-9a-f]{64})  (.+)$")


def emit(status, name, detail):
    detail = str(detail).replace("|", "/").replace("\n", " ")[:300]
    print(f"{status}|{name}|{detail}")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def safe_rel(name):
    if not name or name.startswith("/") or "\\" in name:
        return False
    if any(part == ".." for part in name.split("/")):
        return False
    return True


def is_artifact(name):
    return name.endswith(ARTIFACT_SUFFIXES)


def parse_sums(path):
    entries = []
    errors = []
    with open(path, encoding="utf-8", errors="replace") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n")
            if not line:
                continue
            m = LINE_RE.match(line)
            if not m:
                errors.append(f"line {lineno}: malformed checksum line")
                continue
            digest, name = m.group(1), m.group(2)
            if not safe_rel(name):
                errors.append(f"line {lineno}: unsafe path {name!r}")
                continue
            entries.append((digest, name))
    return entries, errors


if mode == "dir":
    directory, label = sys.argv[2], sys.argv[3]
    try:
        names = sorted(os.listdir(directory))
    except OSError as exc:
        emit("FAIL", f"{label}:checksum-dir", f"cannot list directory: {exc}")
        sys.exit(0)
    checksum_files = []
    artifact_files = []
    for name in names:
        path = os.path.join(directory, name)
        if not os.path.isfile(path):
            continue
        if name == "SHA256SUMS" or name.startswith("SHA256SUMS.") or name.endswith("-SHA256SUMS.txt"):
            checksum_files.append(name)
        elif is_artifact(name):
            artifact_files.append(name)
    if not checksum_files:
        if artifact_files:
            emit("FAIL", f"{label}:checksum-files", "no SHA256SUMS file found for artifacts")
        else:
            emit("SKIP", f"{label}:checksum-files", "no checksum files or artifacts in directory")
        sys.exit(0)
    covered = set()
    any_fail = False
    for cname in checksum_files:
        cpath = os.path.join(directory, cname)
        st = os.stat(cpath)
        if st.st_mode & 0o022:
            emit("FAIL", f"{label}:{cname}:mode", f"checksum file is group/world writable ({oct(st.st_mode & 0o777)})")
            any_fail = True
        elif not (st.st_mode & 0o004):
            emit("WARN", f"{label}:{cname}:mode", f"checksum file is not world-readable ({oct(st.st_mode & 0o777)})")
        entries, errors = parse_sums(cpath)
        for err in errors:
            emit("FAIL", f"{label}:{cname}:format", err)
            any_fail = True
        seen = {}
        dup_conflict = []
        dup_same = []
        missing = []
        mismatch = []
        ok = 0
        for digest, name in entries:
            if name in seen:
                if seen[name] != digest:
                    dup_conflict.append(name)
                else:
                    dup_same.append(name)
            seen[name] = digest
            covered.add(name)
            target = os.path.join(directory, name)
            if not os.path.isfile(target):
                missing.append(name)
                continue
            actual = sha256(target)
            if actual != digest:
                mismatch.append(f"{name} (expected {digest[:12]}..., got {actual[:12]}...)")
            else:
                ok += 1
        if dup_conflict:
            emit("FAIL", f"{label}:{cname}:duplicates", f"conflicting duplicate entries: {', '.join(dup_conflict[:5])}")
            any_fail = True
        if dup_same:
            emit("WARN", f"{label}:{cname}:duplicates", f"duplicate identical entries: {', '.join(dup_same[:5])}")
        if missing:
            emit("FAIL", f"{label}:{cname}:stale", f"entries reference missing files: {', '.join(missing[:5])}")
            any_fail = True
        if mismatch:
            emit("FAIL", f"{label}:{cname}:mismatch", f"SHA-256 mismatch: {', '.join(mismatch[:5])}")
            any_fail = True
        if not errors and not missing and not mismatch and not dup_conflict:
            emit("PASS", f"{label}:{cname}", f"{ok} entry/entries verified")
    uncovered = [a for a in artifact_files if a not in covered]
    if uncovered:
        emit("FAIL", f"{label}:checksum-coverage", f"artifacts without any checksum entry: {', '.join(uncovered[:5])}")
    elif artifact_files:
        emit("PASS", f"{label}:checksum-coverage", f"all {len(artifact_files)} artifact(s) covered by checksum files")
    sys.exit(0)

if mode == "internal":
    sums_path, base_dir, label = sys.argv[2], sys.argv[3], sys.argv[4]
    entries, errors = parse_sums(sums_path)
    any_fail = False
    for err in errors:
        emit("FAIL", f"{label}:internal-sums:format", err)
        any_fail = True
    seen = set()
    missing = []
    mismatch = []
    ok = 0
    for digest, name in entries:
        if name in ("SHA256SUMS", "./SHA256SUMS") or name.endswith("/SHA256SUMS"):
            emit("FAIL", f"{label}:internal-sums", "checksum file lists itself")
            any_fail = True
            continue
        seen.add(name)
        target = os.path.join(base_dir, name)
        if not os.path.isfile(target):
            missing.append(name)
            continue
        actual = sha256(target)
        if actual != digest:
            mismatch.append(f"{name} (expected {digest[:12]}..., got {actual[:12]}...)")
        else:
            ok += 1
    all_files = set()
    for dirpath, _dirnames, filenames in os.walk(base_dir):
        for fn in filenames:
            rel = os.path.relpath(os.path.join(dirpath, fn), base_dir).replace(os.sep, "/")
            if rel == "SHA256SUMS":
                continue
            all_files.add(rel)
    uncovered = sorted(all_files - seen)
    if missing:
        emit("FAIL", f"{label}:internal-sums:stale", f"missing files: {', '.join(missing[:5])}")
        any_fail = True
    if mismatch:
        emit("FAIL", f"{label}:internal-sums:mismatch", f"SHA-256 mismatch: {', '.join(mismatch[:5])}")
        any_fail = True
    if uncovered:
        emit("FAIL", f"{label}:internal-sums:coverage", f"files not covered: {', '.join(uncovered[:5])}")
        any_fail = True
    if not any_fail:
        emit("PASS", f"{label}:internal-sums", f"{ok} internal checksum(s) verified; all files covered")
    sys.exit(0)

emit("FAIL", "audit-sums", f"unknown mode {mode}")
PY

    cat > "$work/lib/mtree_check.py" <<'PY'
import gzip
import hashlib
import os
import sys

mtree_path, root, label = sys.argv[1:4]


def emit(status, name, detail):
    detail = str(detail).replace("|", "/").replace("\n", " ")[:300]
    print(f"{status}|{label}:{name}|{detail}")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


checked = 0
bad = []
missing = []
try:
    with gzip.open(mtree_path, "rt", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#") or line.startswith("/set"):
                continue
            fields = line.split()
            path = fields[0]
            if not path.startswith("./"):
                continue
            rel = path[2:]
            attrs = {}
            for token in fields[1:]:
                if "=" in token:
                    k, v = token.split("=", 1)
                    attrs[k] = v
            if attrs.get("type") == "dir":
                continue
            if "sha256digest" not in attrs:
                continue
            target = os.path.join(root, rel)
            if not os.path.isfile(target):
                missing.append(rel)
                continue
            checked += 1
            actual = sha256(target)
            if actual != attrs["sha256digest"]:
                bad.append(rel)
            elif "size" in attrs and os.path.getsize(target) != int(attrs["size"]):
                bad.append(f"{rel}(size)")
except Exception as exc:
    emit("FAIL", "mtree", f"could not parse .MTREE: {exc}")
    sys.exit(0)

if missing:
    emit("FAIL", "mtree", f".MTREE lists missing files: {', '.join(missing[:5])}")
elif bad:
    emit("FAIL", "mtree", f".MTREE digest/size mismatch: {', '.join(bad[:5])}")
elif checked == 0:
    emit("SKIP", "mtree", "no sha256digest entries found in .MTREE")
else:
    emit("PASS", "mtree", f"{checked} .MTREE sha256digest entries verified")
PY

    cat > "$work/lib/flatpak_check.py" <<'PY'
import configparser
import json
import os
import sys

metadata_path, manifest_path, expected_arch, label = sys.argv[1:5]
files_path = sys.argv[5] if len(sys.argv) > 5 else ""


def emit(status, name, detail):
    detail = str(detail).replace("|", "/").replace("\n", " ")[:300]
    print(f"{status}|{label}:{name}|{detail}")


def split_list(value):
    if not value:
        return []
    return [x.strip() for x in value.split(";") if x.strip()]


cp = configparser.ConfigParser(interpolation=None, strict=False)
try:
    cp.read(metadata_path, encoding="utf-8")
except Exception as exc:
    emit("FAIL", "metadata", f"cannot parse metadata: {exc}")
    sys.exit(0)

app = cp["Application"] if cp.has_section("Application") else {}
ctx = cp["Context"] if cp.has_section("Context") else {}
sbus = cp["Session Bus Policy"] if cp.has_section("Session Bus Policy") else {}
gbus = cp["System Bus Policy"] if cp.has_section("System Bus Policy") else {}

app_id = app.get("name", "")
command = app.get("command", "")
runtime = app.get("runtime", "")
sdk = app.get("sdk", "")
if app_id == "com.sigilnest.launcher":
    emit("PASS", "app-id", app_id)
else:
    emit("FAIL", "app-id", f"unexpected app id {app_id!r}")
if command == "sigilnest":
    emit("PASS", "command", command)
else:
    emit("FAIL", "command", f"unexpected command {command!r}")
if runtime.startswith("org.freedesktop.Platform/") and expected_arch in runtime:
    emit("PASS", "runtime", runtime)
else:
    emit("FAIL", "runtime", f"unexpected runtime {runtime!r} for {expected_arch}")
if sdk.startswith("org.freedesktop.Sdk/") and expected_arch in sdk:
    emit("PASS", "sdk", sdk)
else:
    emit("FAIL", "sdk", f"unexpected sdk {sdk!r} for {expected_arch}")

shared = split_list(ctx.get("shared", ""))
sockets = split_list(ctx.get("sockets", ""))
devices = split_list(ctx.get("devices", ""))
filesystems = split_list(ctx.get("filesystems", ""))
persistent = split_list(ctx.get("persistent", ""))

allowed_shared = {"network", "ipc"}
allowed_sockets = {"wayland", "fallback-x11", "x11", "pulseaudio"}
allowed_devices = {"dri"}
bad = []
bad += [f"shared={x}" for x in shared if x not in allowed_shared]
bad += [f"socket={x}" for x in sockets if x not in allowed_sockets]
bad += [f"device={x}" for x in devices if x not in allowed_devices]
bad += [f"filesystem={x}" for x in filesystems]
bad += [f"persistent={x}" for x in persistent]
if bad:
    emit("FAIL", "finish-args", f"non-least-privilege permissions: {', '.join(bad[:8])}")
else:
    emit("PASS", "finish-args", f"shared={';'.join(shared)} sockets={';'.join(sockets)} devices={';'.join(devices)} filesystems=none")

required_shared = {"network"}
if not required_shared.issubset(set(shared)):
    emit("FAIL", "finish-args-required", f"missing required shared permissions: {sorted(required_shared - set(shared))}")
elif "wayland" not in sockets or not ({"fallback-x11", "x11"} & set(sockets)) or "dri" not in devices:
    emit("FAIL", "finish-args-required", "missing wayland/fallback-x11/dri permissions")
else:
    emit("PASS", "finish-args-required", "network, wayland, x11 fallback and dri present")

allowed_sbus = {"org.freedesktop.secrets": "talk"}
bad_bus = []
for key, val in sbus.items():
    if key not in allowed_sbus or val != allowed_sbus[key]:
        bad_bus.append(f"{key}={val}")
if gbus:
    bad_bus += [f"system:{k}={v}" for k, v in gbus.items()]
if bad_bus:
    emit("FAIL", "bus-policy", f"unexpected bus policy: {', '.join(bad_bus[:8])}")
else:
    emit("PASS", "bus-policy", "only org.freedesktop.secrets=talk on the session bus")
if sbus.get("org.freedesktop.secrets") != "talk":
    emit("FAIL", "secrets-policy", "missing org.freedesktop.secrets=talk")

if os.path.isfile(manifest_path):
    try:
        with open(manifest_path, encoding="utf-8") as fh:
            manifest = json.load(fh)
    except Exception as exc:
        emit("FAIL", "manifest-json", f"cannot parse manifest.json: {exc}")
        manifest = {}
    if manifest:
        finish = manifest.get("finish-args") or []
        allowed_finish = {
            "--share=network",
            "--share=ipc",
            "--socket=wayland",
            "--socket=fallback-x11",
            "--socket=x11",
            "--socket=pulseaudio",
            "--device=dri",
            "--talk-name=org.freedesktop.secrets",
        }
        bad_finish = [a for a in finish if a not in allowed_finish]
        if bad_finish:
            emit("FAIL", "manifest-finish-args", f"non-allowlisted finish-args: {', '.join(bad_finish[:8])}")
        else:
            emit("PASS", "manifest-finish-args", f"{len(finish)} finish-args match least-privilege allowlist")
        modules = manifest.get("modules") or []
        remote_sources = []
        for mod in modules:
            for src in mod.get("sources") or []:
                if src.get("type") not in ("dir", "file") or "path" not in src:
                    remote_sources.append(str(src)[:80])
        if remote_sources:
            emit("FAIL", "manifest-sources", f"non-local sources: {', '.join(remote_sources[:4])}")
        else:
            emit("PASS", "manifest-sources", "all sources are local dir/file paths")
        info = []
        for key in ("runtime-version", "runtime-commit", "sdk-commit", "source-date-epoch"):
            if key in manifest:
                info.append(f"{key}={manifest[key]}")
        if info:
            emit("INFO", "manifest-build", ", ".join(info))
else:
    emit("FAIL", "manifest-json", "manifest.json missing from bundle")

if files_path and os.path.isfile(files_path):
    bad_owner = []
    bad_mode = []
    links = []
    with open(files_path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            fields = line.strip().split(None, 4)
            if len(fields) < 5:
                continue
            mode_field, uid_s, gid_s, _size, path = fields
            try:
                uid = int(uid_s)
                gid = int(gid_s)
            except ValueError:
                continue
            if uid != 0 or gid != 0:
                bad_owner.append(f"{path}({uid}:{gid})")
            typ = mode_field[0] if mode_field else ""
            m = mode_field[1:] if len(mode_field) > 1 else ""
            try:
                mode = int(m, 8)
            except ValueError:
                mode = 0
            if mode & 0o6000:
                bad_mode.append(f"{path}(setid)")
            if mode & 0o002:
                bad_mode.append(f"{path}(world)")
            if typ == "l":
                links.append(path)
    if bad_owner:
        emit("FAIL", "ostree-ownership", f"non-root ownership: {', '.join(bad_owner[:5])}")
    else:
        emit("PASS", "ostree-ownership", "all ostree entries owned 0:0")
    if bad_mode:
        emit("FAIL", "ostree-modes", f"setuid/setgid/world-writable: {', '.join(bad_mode[:5])}")
    else:
        emit("PASS", "ostree-modes", "no setuid/setgid/world-writable ostree entries")
    if links:
        emit("FAIL", "ostree-links", f"symlink entries: {', '.join(links[:5])}")
    else:
        emit("PASS", "ostree-links", "no symlink entries")
PY

    cat > "$work/lib/tree_scan.py" <<'PY'
import os
import re
import stat
import sys

root, atype, expected_arch, label = sys.argv[1:5]

CLIENT_ID = "5754860b-7eec-470b-9c2f-87a49f5e1160"

if atype == "appimage":
    expected_exec = {"AppRun", "usr/bin/sigilnest", "usr/bin/sigilnest-gui"}
elif atype == "flatpak":
    expected_exec = {"files/bin/sigilnest", "files/bin/sigilnest-gui"}
else:
    expected_exec = {"usr/bin/sigilnest", "usr/bin/sigilnest-gui"}


def emit(status, name, detail):
    detail = str(detail).replace("|", "/").replace("\n", " ")[:300]
    print(f"{status}|{label}:{name}|{detail}")


setid = []
world = []
symlinks = []
bad_exec = []
git_hits = []
key_hits = []
cred_hits = []
cache_hits = []
fixture_hits = []
mc_hits = []
jdk_hits = []
secret_hits = {}
dev_hits = {}
tmp_examples = []
auth_ident_files = []
account_hits = []
uuid_examples = []
files = []

for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    dirnames.sort()
    for name in sorted(dirnames + filenames):
        path = os.path.join(dirpath, name)
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        try:
            st = os.lstat(path)
        except OSError:
            continue
        mode = st.st_mode
        comps = rel.split("/")
        base = comps[-1]
        lower = base.lower()

        if stat.S_ISLNK(mode):
            target = os.readlink(path)
            allowed = atype == "appimage" and rel == ".DirIcon" and target == "com.sigilnest.launcher.png"
            if not allowed or target.startswith("/") or ".." in target.split("/"):
                symlinks.append(f"{rel}->{target}")
            continue

        if stat.S_ISREG(mode):
            files.append(rel)
        if mode & 0o6000:
            setid.append(f"{rel}({oct(mode & 0o7777)})")
        if mode & 0o002:
            world.append(f"{rel}({oct(mode & 0o7777)})")

        if stat.S_ISREG(mode) and (mode & 0o111) and rel not in expected_exec:
            bad_exec.append(rel)

        if ".git" in comps:
            git_hits.append(rel)
        if re.search(r"(^|/)(id_(rsa|dsa|ecdsa|ed25519)(\.pub)?|.*\.(pem|key|p12|pfx|jks|keystore|ppk|secret)|authorized_keys|known_hosts)$", rel, re.I):
            key_hits.append(rel)
        if lower in {
            "accounts.json", "launcher_accounts.json", "launcher_profiles.json",
            "usercache.json", "auth.json", "secrets.json", ".netrc",
            ".git-credentials", ".npmrc", ".pypirc", "credentials", "hosts.yml",
        } or any(c in ("profiles", "instances", ".minecraft") for c in comps):
            cred_hits.append(rel)
        if any(c in (".cache", "__pycache__", ".pytest_cache", ".mypy_cache",
                     "node_modules", ".cargo", ".rustup", ".npm", ".gradle",
                     "target") for c in comps) or lower.endswith(
                         (".pyc", ".pyo", ".rlib", ".rmeta", ".o", ".a", ".ds_store")
                     ) or lower in ("thumbs.db",):
            cache_hits.append(rel)
        if any(c in ("fixtures", "fixture", "testdata", "test-data", "tests",
                     "__tests__", "test-fixtures") for c in comps) or "fixture" in lower:
            fixture_hits.append(rel)
        if lower.endswith((".jar", ".class", ".lwjgl", ".natives", ".mcpack", ".mcworld")) \
                or lower in ("client.jar", "server.jar", "usercache.json", "launcher_profiles.json") \
                or any(c in ("minecraft", ".minecraft", "versions", "libraries") for c in comps):
            mc_hits.append(rel)
        if any(c in ("jdk", "jre", "jmods", "jvm") for c in comps) \
                or lower in ("java", "javac", "javaw", "libjvm.so", "libjava.so",
                             "modules", "rt.jar", "jrt-fs.jar") \
                or lower.endswith(".jmod"):
            jdk_hits.append(rel)

        if not stat.S_ISREG(mode):
            continue
        try:
            size = st.st_size
            if size > 256 * 1024 * 1024:
                continue
            with open(path, "rb") as fh:
                data = fh.read()
        except OSError:
            continue
        is_binary = b"\x00" in data[:8192]

        if lower == "release" and b"JAVA_VERSION=" in data:
            jdk_hits.append(rel)

        patterns = {
            "private-key": rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----",
            "github-token": rb"gh[pousr]_[A-Za-z0-9]{20,}",
            "github-pat": rb"github_pat_[A-Za-z0-9_]{20,}",
            "aws-key": rb"AKIA[0-9A-Z]{16}",
            "slack-token": rb"xox[baprs]-[A-Za-z0-9-]{10,}",
            "jwt": rb"eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}",
            "bearer": rb"Bearer [A-Za-z0-9._~+/-]{20,}",
        }
        for pname, pat in patterns.items():
            m = re.search(pat, data)
            if m:
                snippet = m.group(0)[:60].decode("ascii", "replace")
                secret_hits.setdefault(pname, []).append(f"{rel}:{snippet}")

        for m in re.finditer(
            rb'"(access_token|refresh_token|minecraft_access_token|client_secret|device_code|user_code|id_token)"\s*:\s*"([^"\r\n]{8,})"',
            data,
        ):
            key = m.group(1).decode("ascii", "replace")
            val = m.group(2)
            if val.startswith((b"http://", b"https://", b"<", b"$", b"{", b"%")) or b"microsoftonline" in val or b"example.invalid" in val:
                continue
            snippet = val[:24].decode("ascii", "replace")
            secret_hits.setdefault("token-literal", []).append(f"{rel}:{key}={snippet}")

        if re.search(rb"\b(access_token|refresh_token|minecraft_access_token|client_secret|device_code|user_code|id_token)\b", data):
            auth_ident_files.append(f"{rel}({'binary' if is_binary else 'text'})")

        for pname, pat in {
            "home-path": rb"/home/[A-Za-z0-9._-]+",
            "users-path": rb"/Users/[A-Za-z0-9._-]+",
            "root-path": rb"/root/[A-Za-z0-9._-]+",
            # Match filesystem paths, not URL segments such as
            # https://flathub.org/repo/flathub.flatpakrepo.
            "repo-path": rb"(?:^|[^A-Za-z0-9:])/repo/",
            "work-path": rb"(?:^|[^A-Za-z0-9:])/work/",
        }.items():
            m = re.search(pat, data)
            if m:
                count = len(re.findall(pat, data))
                snippet = m.group(0)[:80].decode("ascii", "replace")
                dev_hits.setdefault(pname, []).append(f"{rel}(x{count}):{snippet}")
        if b"/tmp/sigilnest-" in data:
            tmp_examples.append(rel)

        if lower.endswith((".json", ".toml", ".properties", ".conf", ".ini")):
            if re.search(rb"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", data) \
                    or re.search(rb'"(accessToken|clientToken|refreshToken)"\s*:', data):
                account_hits.append(rel)
        else:
            for m in re.finditer(rb"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}", data):
                u = m.group(0).decode("ascii", "replace")
                if u.lower() != CLIENT_ID:
                    if u not in uuid_examples:
                        uuid_examples.append(u)


def report_list(name, items, empty_detail):
    if items:
        emit("FAIL", name, f"{len(items)} hit(s): {', '.join(items[:6])}")
    else:
        emit("PASS", name, empty_detail)


report_list("setuid-setgid", setid, "no setuid/setgid files or directories")
report_list("world-writable", world, "no world-writable files or directories")
report_list("symlinks", symlinks, "no unexpected symlinks")
report_list("unexpected-executables", bad_exec, "only expected executables are executable")
report_list("git-metadata", git_hits, "no .git metadata")
report_list("private-keys", key_hits, "no private key files")
report_list("credential-profiles", cred_hits, "no account/profile/credential files")
report_list("caches", cache_hits, "no build/package caches")
report_list("test-fixtures", fixture_hits, "no test fixture files")
report_list("minecraft-assets", mc_hits, "no Minecraft jars/assets")
report_list("jdk-redistributions", jdk_hits, "no JDK/JRE files")

for pname, hits in sorted(secret_hits.items()):
    emit("FAIL", f"secrets:{pname}", f"{len(hits)} hit(s): {', '.join(hits[:5])}")
if not secret_hits:
    emit("PASS", "secrets", "no private keys, GitHub/AWS/Slack/JWT/Bearer tokens or literal token values")

for pname, hits in sorted(dev_hits.items()):
    emit("FAIL", f"dev-paths:{pname}", f"{len(hits)} file(s): {', '.join(hits[:5])}")
if not dev_hits:
    emit("PASS", "dev-paths", "no absolute /home, /Users, /root, /repo or /work paths")

if tmp_examples:
    emit("INFO", "dev-tmp-examples", f"non-sensitive /tmp/sigilnest-* references in: {', '.join(sorted(set(tmp_examples))[:6])}")
if auth_ident_files:
    emit("INFO", "auth-identifiers", f"auth field identifiers (no literal values): {', '.join(sorted(set(auth_ident_files))[:6])}")
if uuid_examples:
    emit("INFO", "uuid-literals", f"non-client-ID UUID literals (fixtures/self-test): {', '.join(uuid_examples[:6])}")
if account_hits:
    emit("FAIL", "account-data", f"JSON/config with account UUID or token fields: {', '.join(account_hits[:6])}")
else:
    emit("PASS", "account-data", "no account/profile data files with UUID or token fields")

# Required files per artifact layout.
def has(rel):
    return rel in files


def has_suffix(suffix):
    return any(f.endswith(suffix) for f in files)


missing = []
if atype == "flatpak":
    base = "files/"
else:
    base = ""
bins = [base + "bin/sigilnest"] if atype == "flatpak" else ["usr/bin/sigilnest"]
if atype not in ("arch-source",):
    bins.append(base + "bin/sigilnest-gui" if atype == "flatpak" else "usr/bin/sigilnest-gui")
for b in bins:
    if not has(b):
        missing.append(b)
    elif not any(f == b for f in files):
        missing.append(b + "(not regular file)")
desktop_candidates = [
    "usr/share/applications/com.sigilnest.launcher.desktop",
    "files/share/applications/com.sigilnest.launcher.desktop",
    "com.sigilnest.launcher.desktop",
]
if not any(has(c) for c in desktop_candidates):
    missing.append("desktop entry")
metainfo_candidates = [
    "usr/share/metainfo/com.sigilnest.launcher.metainfo.xml",
    "files/share/metainfo/com.sigilnest.launcher.metainfo.xml",
]
if not any(has(c) for c in metainfo_candidates):
    missing.append("metainfo")
svg_candidates = [
    "usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg",
    "files/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg",
]
if not any(has(c) for c in svg_candidates):
    missing.append("scalable svg icon")
if not any(f == "LICENSE" or f.endswith("/LICENSE") for f in files):
    missing.append("LICENSE")
if atype != "arch-source" and not any(f.endswith("THIRD-PARTY.md") for f in files):
    missing.append("THIRD-PARTY.md")
if not any(f.endswith("README.md") for f in files):
    missing.append("README.md")
if atype == "flatpak":
    if not has("metadata"):
        missing.append("metadata")
    if not has("files/manifest.json"):
        missing.append("files/manifest.json")
if missing:
    emit("FAIL", "required-files", f"missing: {', '.join(missing[:8])}")
else:
    emit("PASS", "required-files", "binaries, desktop, metainfo, icons, license and docs present")

# Executable expected paths must actually be executable.
not_exec = []
for rel in expected_exec:
    if rel in files:
        st = os.lstat(os.path.join(root, rel))
        if not (st.st_mode & 0o111):
            not_exec.append(rel)
if not_exec:
    emit("FAIL", "expected-executable", f"expected executable lacks exec bit: {', '.join(not_exec)}")
else:
    emit("PASS", "expected-executable", "expected binaries/AppRun are executable")
PY
}

write_helpers

# ---------------------------------------------------------------------------
# Checksum directory audit
# ---------------------------------------------------------------------------
audit_checksum_dir() {
    local dir="$1"
    local label out
    label="checksum:$(basename "$dir")"
    out="$work/sums-$(printf '%s' "$dir" | sha256sum | cut -c1-12).txt"
    python3 "$work/lib/audit_sums.py" dir "$dir" "$label" > "$out" 2>&1 || true
    consume_results "$out"
}

# ---------------------------------------------------------------------------
# ELF audit
# ---------------------------------------------------------------------------
audit_elf() {
    local path="$1"
    local label="$2"
    local expected_arch="$3"
    local allow_static="${4:-0}"
    local check_client="${5:-0}"
    local legacy="${6:-0}"
    if ! linux_have readelf; then
        linux_skip "$label:elf" "readelf unavailable"
        return 0
    fi
    local hdr type machine mapped
    hdr="$(readelf -h "$path" 2>/dev/null || true)"
    type="$(awk -F: '/^[[:space:]]*Type:/{gsub(/^[[:space:]]+/,"",$2); print $2; exit}' <<<"$hdr")"
    machine="$(awk -F: '/^[[:space:]]*Machine:/{gsub(/^[[:space:]]+/,"",$2); print $2; exit}' <<<"$hdr")"
    case "$machine" in
        *X86-64*) mapped="x86_64" ;;
        *AArch64*) mapped="aarch64" ;;
        *) mapped="unknown" ;;
    esac
    if [[ "$mapped" == "$expected_arch" ]]; then
        linux_pass "$label:arch" "$mapped ($machine)"
    else
        linux_fail "$label:arch" "expected $expected_arch, got $mapped ($machine)"
    fi

    local file_out
    file_out="$(file "$path" 2>/dev/null || true)"
    if [[ "$type" == *DYN* ]] && { [[ "$file_out" == *"pie executable"* ]] || readelf -dW "$path" 2>/dev/null | grep -q 'PIE'; }; then
        linux_pass "$label:pie" "position-independent executable (PIE)"
    else
        linux_fail "$label:pie" "not a PIE binary (Type: ${type:-unknown})"
    fi

    local stack_flags
    stack_flags="$(readelf -lW "$path" 2>/dev/null | awk '/GNU_STACK/{print $7; exit}')"
    if [[ -z "$stack_flags" ]]; then
        linux_warn "$label:nx" "no GNU_STACK program header"
    elif [[ "$stack_flags" == *E* ]]; then
        linux_fail "$label:nx" "GNU_STACK is executable ($stack_flags)"
    else
        linux_pass "$label:nx" "GNU_STACK non-executable ($stack_flags)"
    fi

    local relro bind_now
    relro="$(readelf -lW "$path" 2>/dev/null | awk '/GNU_RELRO/{print $1; exit}')"
    bind_now="$(readelf -dW "$path" 2>/dev/null | grep -cE 'BIND_NOW|FLAGS_1.*NOW' || true)"
    if [[ -n "$relro" && "$bind_now" -gt 0 ]]; then
        linux_pass "$label:relro" "full RELRO (GNU_RELRO + BIND_NOW)"
    elif [[ -n "$relro" ]]; then
        linux_warn "$label:relro" "partial RELRO (GNU_RELRO without BIND_NOW)"
    else
        linux_fail "$label:relro" "no GNU_RELRO segment"
    fi

    local rpath
    rpath="$(readelf -dW "$path" 2>/dev/null | grep -E 'RPATH|RUNPATH' || true)"
    if [[ -n "$rpath" ]]; then
        linux_fail "$label:rpath" "RPATH/RUNPATH present: $(tr '\n' ' ' <<<"$rpath" | cut -c1-200)"
    else
        linux_pass "$label:rpath" "no RPATH/RUNPATH"
    fi

    local line bad_needed=() needed_list=()
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        needed_list+=("$line")
        case "$line" in
            libc.so.6|libm.so.6|libgcc_s.so.1|libfontconfig.so.1|libpthread.so.0|libdl.so.2|librt.so.1|ld-linux-*.so.*) ;;
            *) bad_needed+=("$line") ;;
        esac
    done < <(readelf -dW "$path" 2>/dev/null | awk -F'[][]' '/NEEDED/{print $2}')
    if [[ "${#needed_list[@]}" -eq 0 ]]; then
        if [[ "$allow_static" -eq 1 ]]; then
            linux_pass "$label:needed" "no NEEDED entries (static-pie runtime)"
        else
            linux_warn "$label:needed" "no NEEDED entries"
        fi
    elif [[ "${#bad_needed[@]}" -gt 0 ]]; then
        linux_fail "$label:needed" "unexpected NEEDED libraries: ${bad_needed[*]} (all: ${needed_list[*]})"
    else
        linux_pass "$label:needed" "NEEDED: ${needed_list[*]}"
    fi

    local max_glibc
    max_glibc="$(readelf -V "$path" 2>/dev/null | grep -oE 'GLIBC_[0-9.]+' | sed 's/^GLIBC_//' | sort -Vu | tail -n 1 || true)"
    if [[ -z "$max_glibc" ]]; then
        if [[ "$allow_static" -eq 1 ]]; then
            linux_pass "$label:glibc" "no dynamic GLIBC symbol requirements (static-pie)"
        else
            linux_skip "$label:glibc" "no GLIBC symbol versions found"
        fi
    elif [[ "$max_glibc" == "$MAX_GLIBC" || "$(printf '%s\n%s\n' "$max_glibc" "$MAX_GLIBC" | sort -V | tail -n 1)" == "$MAX_GLIBC" ]]; then
        linux_pass "$label:glibc" "max GLIBC_$max_glibc <= baseline $MAX_GLIBC"
    else
        linux_fail "$label:glibc" "max GLIBC_$max_glibc exceeds baseline $MAX_GLIBC"
    fi

    if [[ "$check_client" -eq 1 ]]; then
        local count
        count="$(grep -aoF "$CLIENT_ID" "$path" 2>/dev/null | wc -l | tr -d '[:space:]' || true)"
        if [[ "$count" -gt 0 ]]; then
            linux_pass "$label:client-id" "bundled public OAuth client ID $CLIENT_ID present ($count occurrence(s); intentional public client ID)"
        elif [[ "$legacy" -eq 1 ]]; then
            linux_skip "$label:client-id" "legacy pinned source tag predates bundled public client ID"
        else
            linux_fail "$label:client-id" "bundled public client ID $CLIENT_ID not found in release binary"
        fi
    fi
}

audit_elfs_in_tree() {
    local root="$1" label="$2" expected_arch="$3" atype="$4" legacy="$5"
    local f magic rel
    while IFS= read -r -d '' f; do
        magic="$(od -An -tx1 -N4 "$f" 2>/dev/null | tr -d ' \n' || true)"
        [[ "$magic" == "7f454c46" ]] || continue
        rel="${f#"$root"/}"
        local check_client=0
        case "$(basename "$rel")" in
            sigilnest|sigilnest-gui) check_client=1 ;;
        esac
        audit_elf "$f" "$label:$rel" "$expected_arch" 0 "$check_client" "$legacy"
    done < <(find "$root" -type f -print0 2>/dev/null)
}

# ---------------------------------------------------------------------------
# Common tree scan
# ---------------------------------------------------------------------------
scan_tree() {
    local root="$1" atype="$2" expected_arch="$3" label="$4"
    local out="$item_work/tree.txt"
    python3 "$work/lib/tree_scan.py" "$root" "$atype" "$expected_arch" "$label" > "$out" 2>&1 || true
    consume_results "$out"
}

scan_manifest() {
    local manifest="$1" label="$2" atype="$3" prefix="${4:-}"
    local out="$item_work/manifest.txt"
    if [[ -n "$prefix" ]]; then
        python3 "$work/lib/manifest_scan.py" "$manifest" "$label" "$atype" "$prefix" > "$out" 2>&1 || true
    else
        python3 "$work/lib/manifest_scan.py" "$manifest" "$label" "$atype" > "$out" 2>&1 || true
    fi
    consume_results "$out"
}

check_desktop_exec() {
    local root="$1" label="$2"
    local desktop=""
    local candidates=(
        "$root/usr/share/applications/com.sigilnest.launcher.desktop"
        "$root/files/share/applications/com.sigilnest.launcher.desktop"
        "$root/com.sigilnest.launcher.desktop"
    )
    local c
    for c in "${candidates[@]}"; do
        if [[ -f "$c" ]]; then
            desktop="$c"
            break
        fi
    done
    if [[ -z "$desktop" ]]; then
        linux_fail "$label:desktop-exec" "desktop entry missing"
        return 0
    fi
    local exec_line tryexec_line icon_line type_line
    exec_line="$(awk -F= '/^Exec=/{sub(/^Exec=/,""); print; exit}' "$desktop")"
    tryexec_line="$(awk -F= '/^TryExec=/{sub(/^TryExec=/,""); print; exit}' "$desktop")"
    icon_line="$(awk -F= '/^Icon=/{sub(/^Icon=/,""); print; exit}' "$desktop")"
    type_line="$(awk -F= '/^Type=/{sub(/^Type=/,""); print; exit}' "$desktop")"
    local bad=""
    case "$exec_line" in
        "sigilnest gui"|"sigilnest") ;;
        *) bad+="unexpected Exec='$exec_line'; " ;;
    esac
    if [[ "$exec_line" == */* || "$exec_line" == *[\;\|\&\$\`]* ]]; then
        bad+="unsafe Exec characters; "
    fi
    if [[ -n "$tryexec_line" && "$tryexec_line" != "sigilnest" ]]; then
        bad+="unexpected TryExec='$tryexec_line'; "
    fi
    if [[ "$icon_line" != "com.sigilnest.launcher" ]]; then
        bad+="unexpected Icon='$icon_line'; "
    fi
    if [[ "$type_line" != "Application" ]]; then
        bad+="unexpected Type='$type_line'; "
    fi
    if [[ -n "$bad" ]]; then
        linux_fail "$label:desktop-exec" "$bad"
    else
        linux_pass "$label:desktop-exec" "Exec='$exec_line' TryExec='${tryexec_line:-none}' Icon='$icon_line'"
    fi
}

check_build_info() {
    local info="$1" binary="$2" label="$3" expected_version="$4" expected_arch="$5"
    if [[ ! -f "$info" ]]; then
        linux_fail "$label:build-info" "build-info.txt missing"
        return 0
    fi
    local rec_version rec_arch rec_sha actual_sha bad=""
    rec_version="$(awk -F= '$1=="version"{print $2; exit}' "$info")"
    rec_arch="$(awk -F= '$1=="arch"{print $2; exit}' "$info")"
    rec_sha="$(awk -F= '$1=="binary_sha256"{print $2; exit}' "$info")"
    if [[ -f "$binary" ]]; then
        actual_sha="$(linux_sha256 "$binary")"
    else
        actual_sha=""
    fi
    if [[ -n "$expected_version" && -n "$rec_version" && "$rec_version" != "$expected_version" ]]; then
        bad+="version recorded $rec_version != filename $expected_version; "
    fi
    if [[ -n "$rec_arch" && "$rec_arch" != "$expected_arch" ]]; then
        bad+="arch recorded $rec_arch != $expected_arch; "
    fi
    if [[ -n "$rec_sha" && -n "$actual_sha" && "$rec_sha" != "$actual_sha" ]]; then
        bad+="binary_sha256 recorded ${rec_sha:0:12}... != packaged ${actual_sha:0:12}...; "
    fi
    if [[ -n "$bad" ]]; then
        linux_fail "$label:build-info" "$bad"
    else
        linux_pass "$label:build-info" "version=$rec_version arch=$rec_arch binary_sha256 matches packaged binary"
    fi
}

check_internal_sums() {
    local root="$1" sums="$2" label="$3"
    local out="$item_work/internal-sums.txt"
    python3 "$work/lib/audit_sums.py" internal "$sums" "$root" "$label" > "$out" 2>&1 || true
    consume_results "$out"
}

# ---------------------------------------------------------------------------
# Per-format auditors
# ---------------------------------------------------------------------------
audit_portable() {
    local artifact="$1" root="$2" label="$3" expected_arch="$4" expected_version="$5"
    local item="$item_work"
    local manifest="$item/manifest.tsv"
    local unsafe="$item/unsafe.txt"
    python3 "$work/lib/tar_inspect.py" "$artifact" "$root" "$manifest" "$label" > "$unsafe" 2>&1 || true
    if [[ -s "$unsafe" ]]; then
        consume_results "$unsafe"
    else
        linux_pass "$label:archive" "no path traversal, duplicate entries or unsafe names"
    fi
    local prefix="SigilNest-${expected_version}-linux-${expected_arch}"
    scan_manifest "$manifest" "$label" portable "$prefix/"
    local sums_file
    sums_file="$(find "$root" -maxdepth 2 -type f -name 'SHA256SUMS' | head -n 1 || true)"
    if [[ -n "$sums_file" ]]; then
        check_internal_sums "$(dirname "$sums_file")" "$sums_file" "$label"
    else
        linux_fail "$label:internal-sums" "portable SHA256SUMS missing"
    fi
    local info
    info="$(find "$root" -maxdepth 2 -type f -name 'build-info.txt' | head -n 1 || true)"
    check_build_info "${info:-$root/missing-build-info.txt}" "$root/$prefix/usr/bin/sigilnest" "$label" "$expected_version" "$expected_arch"
    scan_tree "$root/$prefix" portable "$expected_arch" "$label"
    check_desktop_exec "$root/$prefix" "$label"
    audit_elfs_in_tree "$root/$prefix" "$label" "$expected_arch" portable 0
}

audit_appimage() {
    local artifact="$1" root="$2" label="$3" expected_arch="$4" expected_version="$5"
    audit_elf "$artifact" "$label:runtime" "$expected_arch" 1 0 0
    local offset=""
    if linux_have unsquashfs && linux_have python3; then
        offset="$(python3 - "$artifact" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
pos = 0
while True:
    i = data.find(b"hsqs", pos)
    if i < 0 or i + 32 > len(data):
        break
    block_size = struct.unpack_from("<I", data, i + 12)[0]
    comp, block_log, flags, no_ids, major, minor = struct.unpack_from("<HHHHHH", data, i + 20)
    if (block_size and block_size & (block_size - 1) == 0 and block_size <= 1 << 20
            and comp in range(1, 7) and major == 4 and minor == 0):
        print(i)
        break
    pos = i + 4
PY
)"
    fi
    if [[ -n "$offset" ]] && linux_have unsquashfs; then
        # `unsquashfs -o` is unreliable on regular files; slice from the
        # validated squashfs superblock offset and extract the slice.
        tail -c "+$((offset + 1))" "$artifact" > "$item_work/appimage.sqfs"
        if ! unsquashfs -no-progress -d "$root" "$item_work/appimage.sqfs" > "$item_work/unsquashfs.log" 2>&1; then
            rm -f -- "$item_work/appimage.sqfs"
            linux_fail "$label:extract" "unsquashfs extraction failed (see unsquashfs.log)"
            return 0
        fi
        rm -f -- "$item_work/appimage.sqfs"
        linux_pass "$label:extract" "AppImage squashfs extracted with unsquashfs (offset $offset, no execution)"
    elif linux_have 7z; then
        if ! 7z x -y -o"$root" "$artifact" > "$item_work/7z.log" 2>&1; then
            linux_skip "$label:extract" "unsquashfs unavailable and 7z cannot extract AppImage squashfs; install squashfs-tools"
            return 0
        fi
        linux_pass "$label:extract" "AppImage squashfs extracted with 7z (no execution)"
    else
        linux_skip "$label:extract" "unsquashfs/7z unavailable; cannot inspect AppImage squashfs without executing it"
        return 0
    fi
    check_build_info "$root/build-info.txt" "$root/usr/bin/sigilnest" "$label" "$expected_version" "$expected_arch"
    scan_tree "$root" appimage "$expected_arch" "$label"
    check_desktop_exec "$root" "$label"
    audit_elfs_in_tree "$root" "$label" "$expected_arch" appimage 0
}

decompress_tar_member() {
    local archive="$1" member="$2" dest="$3"
    case "$member" in
        *.zst) ar p "$archive" "$member" | zstd -dc > "$dest" ;;
        *.xz) ar p "$archive" "$member" | xz -dc > "$dest" ;;
        *.gz) ar p "$archive" "$member" | gzip -dc > "$dest" ;;
        *.bz2) ar p "$archive" "$member" | bzip2 -dc > "$dest" ;;
        *.tar) ar p "$archive" "$member" > "$dest" ;;
        *) return 1 ;;
    esac
}

audit_deb() {
    local artifact="$1" root="$2" label="$3" expected_arch="$4" expected_version="$5"
    local item="$item_work"
    if ! linux_have ar; then
        linux_skip "$label:deb-inspect" "ar unavailable"
        return 0
    fi
    local members control_member data_member
    members="$(ar t "$artifact" 2>/dev/null || true)"
    control_member="$(grep -E '^control\.tar(\.(gz|xz|zst|bz2))?$' <<<"$members" | head -n 1 || true)"
    data_member="$(grep -E '^data\.tar(\.(gz|xz|zst|bz2))?$' <<<"$members" | head -n 1 || true)"
    local unexpected
    unexpected="$(grep -vxE 'debian-binary|control\.tar(\.(gz|xz|zst|bz2))?|data\.tar(\.(gz|xz|zst|bz2))?' <<<"$members" || true)"
    if [[ -n "$unexpected" ]]; then
        linux_fail "$label:deb-members" "unexpected ar members: $(tr '\n' ' ' <<<"$unexpected")"
    elif [[ -z "$control_member" || -z "$data_member" ]]; then
        linux_fail "$label:deb-members" "missing control/data tar member"
    else
        linux_pass "$label:deb-members" "debian-binary, $control_member, $data_member"
    fi
    if [[ -z "$control_member" || -z "$data_member" ]]; then
        return 0
    fi
    local control_tar="$item/control.tar" data_tar="$item/data.tar"
    if ! decompress_tar_member "$artifact" "$control_member" "$control_tar" || ! decompress_tar_member "$artifact" "$data_member" "$data_tar"; then
        linux_fail "$label:deb-decompress" "could not decompress $control_member/$data_member"
        return 0
    fi
    local croot="$item/control" cmanifest="$item/control.tsv" dmanifest="$item/data.tsv"
    local cunsafe="$item/control-unsafe.txt" dunsafe="$item/data-unsafe.txt"
    python3 "$work/lib/tar_inspect.py" "$control_tar" "$croot" "$cmanifest" "$label:control" > "$cunsafe" 2>&1 || true
    if [[ -s "$cunsafe" ]]; then consume_results "$cunsafe"; else linux_pass "$label:control-archive" "safe control archive"; fi
    python3 "$work/lib/tar_inspect.py" "$data_tar" "$root" "$dmanifest" "$label:data" > "$dunsafe" 2>&1 || true
    if [[ -s "$dunsafe" ]]; then consume_results "$dunsafe"; else linux_pass "$label:data-archive" "safe data archive"; fi
    scan_manifest "$cmanifest" "$label:control" deb
    scan_manifest "$dmanifest" "$label:data" deb

    local ctrl_files
    ctrl_files="$(find "$croot" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    if [[ "$ctrl_files" == "control md5sums" ]]; then
        linux_pass "$label:control-files" "control archive contains only control and md5sums"
    else
        linux_fail "$label:control-files" "unexpected control files: ${ctrl_files:-empty}"
    fi
    local bad_script=""
    local f
    for f in conffiles preinst postinst prerm postrm config triggers shlibs templates; do
        if [[ -e "$croot/$f" ]]; then
            bad_script+="$f "
        fi
    done
    if [[ -n "$bad_script" ]]; then
        linux_fail "$label:maintainer-scripts" "unexpected maintainer scripts: $bad_script"
    else
        linux_pass "$label:maintainer-scripts" "no maintainer scripts/scriptlets"
    fi
    local control="$croot/control"
    if [[ -f "$control" ]]; then
        local pkg ver arch
        pkg="$(awk -F': ' '$1=="Package"{print $2; exit}' "$control")"
        ver="$(awk -F': ' '$1=="Version"{print $2; exit}' "$control")"
        arch="$(awk -F': ' '$1=="Architecture"{print $2; exit}' "$control")"
        local deb_arch="amd64"
        [[ "$expected_arch" == "aarch64" ]] && deb_arch="arm64"
        if [[ "$pkg" == "sigilnest" && "$ver" == "$expected_version" && "$arch" == "$deb_arch" ]]; then
            linux_pass "$label:control-fields" "Package=$pkg Version=$ver Architecture=$arch"
        else
            linux_fail "$label:control-fields" "Package=$pkg Version=$ver Architecture=$arch (expected sigilnest/$expected_version/$deb_arch)"
        fi
        if grep -q '^Depends:.*libc6 (>= 2.35)' "$control"; then
            linux_pass "$label:depends" "Depends includes libc6 (>= 2.35)"
        else
            linux_fail "$label:depends" "Depends missing libc6 (>= 2.35)"
        fi
        if grep -q '^Maintainer:.*SigilNest' "$control" && grep -q '^Homepage: https://sigilnest.com$' "$control"; then
            linux_pass "$label:maintainer" "Maintainer/Homepage present"
        else
            linux_fail "$label:maintainer" "Maintainer or Homepage missing/unexpected"
        fi
    else
        linux_fail "$label:control" "control file missing"
    fi
    local md5file="$croot/md5sums"
    if [[ -f "$md5file" ]] && linux_have md5sum; then
        local mismatch=() missing=() listed=()
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            local want rel actual
            want="${line%%  *}"
            rel="${line#*  }"
            rel="${rel#./}"
            listed+=("$rel")
            if [[ ! -f "$root/$rel" ]]; then
                missing+=("$rel")
                continue
            fi
            actual="$(md5sum "$root/$rel" | awk '{print $1}')"
            if [[ "$actual" != "$want" ]]; then
                mismatch+=("$rel")
            fi
        done < "$md5file"
        local uncovered=()
        while IFS= read -r rel; do
            [[ -n "$rel" ]] || continue
            local found=0
            for l in "${listed[@]}"; do
                if [[ "$l" == "$rel" ]]; then found=1; break; fi
            done
            [[ "$found" -eq 1 ]] || uncovered+=("$rel")
        done < <(cd "$root" && find . -type f -printf '%P\n' | LC_ALL=C sort)
        if [[ "${#mismatch[@]}" -gt 0 || "${#missing[@]}" -gt 0 || "${#uncovered[@]}" -gt 0 ]]; then
            linux_fail "$label:md5sums" "mismatch=[${mismatch[*]:-}] missing=[${missing[*]:-}] uncovered=[${uncovered[*]:-}]"
        else
            linux_pass "$label:md5sums" "${#listed[@]} md5sums entries verified; all data files covered"
        fi
    else
        linux_skip "$label:md5sums" "md5sums or md5sum unavailable"
    fi
    scan_tree "$root" deb "$expected_arch" "$label"
    check_desktop_exec "$root" "$label"
    audit_elfs_in_tree "$root" "$label" "$expected_arch" deb 0
}

audit_rpm() {
    local artifact="$1" root="$2" label="$3" expected_arch="$4" expected_version="$5" expected_release="$6"
    local item="$item_work"
    local rw="$item/rpm"
    mkdir -p "$rw/x"
    local backend=""
    if linux_have rpm2cpio && linux_have rpm; then
        backend="host"
    elif [[ "$use_rootfs" -eq 1 ]] && linux_have bwrap && [[ -f "$(rootfs_dir fedora45)/.sigilnest-rootfs" ]]; then
        backend="rootfs"
    fi
    if [[ -z "$backend" ]]; then
        linux_skip "$label:rpm-inspect" "host rpm/rpm2cpio unavailable and rootfs inspection disabled or fedora45 rootfs cache absent"
        return 0
    fi
    local rpm_file
    if [[ "$backend" == "rootfs" ]]; then
        cp "$artifact" "$rw/a.rpm"
        if ! rootfs_run fedora45 --work "$rw" --no-repo -- bash -c '
            set -euo pipefail
            rpm -qp --qf "NAME=%{NAME}\nVERSION=%{VERSION}\nRELEASE=%{RELEASE}\nARCH=%{ARCH}\nLICENSE=%{LICENSE}\nURL=%{URL}\nSUMMARY=%{SUMMARY}\n" /work/a.rpm > /work/meta.txt
            rpm -qp --scripts /work/a.rpm > /work/scripts.txt 2>&1 || true
            rpm -qp --qf "SCRIPTLETS=%{PREIN}|%{POSTIN}|%{PREUN}|%{POSTUN}|%{PRETRANS}|%{POSTTRANS}|%{VERIFYSCRIPT}\n" /work/a.rpm > /work/scriptlet-tags.txt 2>&1 || true
            rpm -qp --qf "[%{FILENAMES}\t%{FILEMODES:octal}\t%{FILEUSERNAME}\t%{FILEGROUPNAME}\t%{FILESIZES}\t%{FILELINKTOS}\n]" /work/a.rpm > /work/files.tsv
            mkdir -p /work/x
            (cd /work/x && rpm2cpio /work/a.rpm | cpio -idmu --quiet)
        ' > "$rw/run.log" 2>&1; then
            linux_fail "$label:rpm-inspect" "rpm query/extraction failed in fedora45 rootfs (see run.log)"
            return 0
        fi
        rpm_file="$rw/a.rpm"
    else
        rpm_file="$artifact"
        rpm -qp --qf "NAME=%{NAME}\nVERSION=%{VERSION}\nRELEASE=%{RELEASE}\nARCH=%{ARCH}\nLICENSE=%{LICENSE}\nURL=%{URL}\nSUMMARY=%{SUMMARY}\n" "$rpm_file" > "$rw/meta.txt" 2> "$rw/meta.err" || true
        rpm -qp --scripts "$rpm_file" > "$rw/scripts.txt" 2>&1 || true
        rpm -qp --qf "SCRIPTLETS=%{PREIN}|%{POSTIN}|%{PREUN}|%{POSTUN}|%{PRETRANS}|%{POSTTRANS}|%{VERIFYSCRIPT}\n" "$rpm_file" > "$rw/scriptlet-tags.txt" 2>&1 || true
        rpm -qp --qf "[%{FILENAMES}\t%{FILEMODES:octal}\t%{FILEUSERNAME}\t%{FILEGROUPNAME}\t%{FILESIZES}\t%{FILELINKTOS}\n]" "$rpm_file" > "$rw/files.tsv" 2> "$rw/files.err" || true
        (cd "$rw/x" && rpm2cpio "$rpm_file" | cpio -idmu --quiet) > "$rw/extract.log" 2>&1 || true
    fi
    if [[ ! -s "$rw/meta.txt" ]]; then
        linux_fail "$label:rpm-meta" "rpm metadata query failed"
        return 0
    fi
    local name ver release arch license url
    name="$(awk -F= '$1=="NAME"{print $2; exit}' "$rw/meta.txt")"
    ver="$(awk -F= '$1=="VERSION"{print $2; exit}' "$rw/meta.txt")"
    release="$(awk -F= '$1=="RELEASE"{print $2; exit}' "$rw/meta.txt")"
    arch="$(awk -F= '$1=="ARCH"{print $2; exit}' "$rw/meta.txt")"
    license="$(awk -F= '$1=="LICENSE"{print $2; exit}' "$rw/meta.txt")"
    url="$(awk -F= '$1=="URL"{print $2; exit}' "$rw/meta.txt")"
    if [[ "$name" == "sigilnest" && "$ver" == "$expected_version" && "$release" == "$expected_release" && "$arch" == "$expected_arch" ]]; then
        linux_pass "$label:rpm-fields" "Name=$name Version=$ver Release=$release Arch=$arch"
    else
        linux_fail "$label:rpm-fields" "Name=$name Version=$ver Release=$release Arch=$arch (expected sigilnest/$expected_version/$expected_release/$expected_arch)"
    fi
    if [[ "$license" == "GPL-3.0-only" && "$url" == "https://sigilnest.com" ]]; then
        linux_pass "$label:rpm-license" "License=$license URL=$url"
    else
        linux_fail "$label:rpm-license" "License=$license URL=$url"
    fi
    local scripts_out script_tags
    scripts_out="$(tr -d '[:space:]' < "$rw/scripts.txt" 2>/dev/null || true)"
    script_tags="$(sed -e 's/^SCRIPTLETS=//' -e 's/(none)//g' -e 's/|//g' "$rw/scriptlet-tags.txt" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -z "$scripts_out" && -z "$script_tags" ]]; then
        linux_pass "$label:rpm-scriptlets" "no %pre/%post/%preun/%postun/%pretrans/%posttrans/%verifyscript scriptlets"
    else
        linux_fail "$label:rpm-scriptlets" "unexpected RPM scriptlet content: $(tr '\n' ' ' < "$rw/scripts.txt" | cut -c1-200)"
    fi
    if [[ -s "$rw/files.tsv" ]]; then
        local bad_owner=() bad_mode=() bad_link=() outside=() expected_missing=()
        local rel mode owner group link
        while IFS=$'\t' read -r rel mode owner group size link; do
            [[ -n "$rel" ]] || continue
            if [[ "$owner" != "root" || "$group" != "root" ]]; then
                bad_owner+=("$rel($owner:$group)")
            fi
            local m8="${mode: -4}"
            if [[ "$m8" =~ ^[0-7]+$ ]] && (( (8#$m8 & 8#6000) != 0 )); then
                bad_mode+=("$rel(setid:$m8)")
            fi
            if [[ "$m8" =~ ^[0-7]+$ ]] && (( (8#$m8 & 8#002) != 0 )); then
                bad_mode+=("$rel(world:$m8)")
            fi
            if [[ -n "$link" ]]; then
                bad_link+=("$rel->$link")
            fi
            if [[ "$rel" != /usr/* ]]; then
                outside+=("$rel")
            fi
        done < "$rw/files.tsv"
        for need in /usr/bin/sigilnest /usr/bin/sigilnest-gui \
            /usr/share/applications/com.sigilnest.launcher.desktop \
            /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
            /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg; do
            if ! grep -Fq "$need" "$rw/files.tsv"; then
                expected_missing+=("$need")
            fi
        done
        if [[ "${#bad_owner[@]}" -gt 0 ]]; then
            linux_fail "$label:rpm-ownership" "non-root ownership: ${bad_owner[*]:0:5}"
        else
            linux_pass "$label:rpm-ownership" "all RPM files owned root:root"
        fi
        if [[ "${#bad_mode[@]}" -gt 0 ]]; then
            linux_fail "$label:rpm-modes" "setuid/setgid/world-writable: ${bad_mode[*]:0:5}"
        else
            linux_pass "$label:rpm-modes" "no setuid/setgid/world-writable RPM entries"
        fi
        if [[ "${#bad_link[@]}" -gt 0 ]]; then
            linux_fail "$label:rpm-links" "unexpected links: ${bad_link[*]:0:5}"
        else
            linux_pass "$label:rpm-links" "no symlink/hardlink RPM entries"
        fi
        if [[ "${#outside[@]}" -gt 0 ]]; then
            linux_fail "$label:rpm-fhs" "paths outside /usr: ${outside[*]:0:5}"
        else
            linux_pass "$label:rpm-fhs" "all RPM paths under /usr"
        fi
        if [[ "${#expected_missing[@]}" -gt 0 ]]; then
            linux_fail "$label:rpm-required" "missing: ${expected_missing[*]}"
        else
            linux_pass "$label:rpm-required" "core binaries/desktop/metainfo/icon present"
        fi
    else
        linux_fail "$label:rpm-files" "could not list RPM files"
    fi
    scan_tree "$rw/x" rpm "$expected_arch" "$label"
    check_desktop_exec "$rw/x" "$label"
    audit_elfs_in_tree "$rw/x" "$label" "$expected_arch" rpm 0
}

audit_arch() {
    local artifact="$1" root="$2" label="$3" expected_arch="$4" expected_version="$5" atype="$6"
    local item="$item_work"
    local manifest="$item/manifest.tsv"
    local unsafe="$item/unsafe.txt"
    local pkgtar="$item/pkg.tar"
    if ! zstd -dc "$artifact" > "$pkgtar" 2> "$item/zstd.err"; then
        linux_fail "$label:arch-decompress" "zstd decompression failed"
        return 0
    fi
    python3 "$work/lib/tar_inspect.py" "$pkgtar" "$root" "$manifest" "$label" > "$unsafe" 2>&1 || true
    if [[ -s "$unsafe" ]]; then consume_results "$unsafe"; else linux_pass "$label:archive" "no path traversal, duplicate entries or unsafe names"; fi
    scan_manifest "$manifest" "$label" arch
    if [[ -e "$root/.INSTALL" || -e "$root/.CHANGELOG" ]]; then
        linux_fail "$label:arch-scriptlets" "unexpected .INSTALL or .CHANGELOG scriptlet in package"
    else
        linux_pass "$label:arch-scriptlets" "no .INSTALL/.CHANGELOG scriptlet"
    fi
    if [[ -f "$root/.PKGINFO" ]]; then
        local pkgname pkgver arch license url
        pkgname="$(awk -F' = ' '$1=="pkgname"{print $2; exit}' "$root/.PKGINFO")"
        pkgver="$(awk -F' = ' '$1=="pkgver"{print $2; exit}' "$root/.PKGINFO")"
        arch="$(awk -F' = ' '$1=="arch"{print $2; exit}' "$root/.PKGINFO")"
        license="$(awk -F' = ' '$1=="license"{print $2; exit}' "$root/.PKGINFO")"
        url="$(awk -F' = ' '$1=="url"{print $2; exit}' "$root/.PKGINFO")"
        if [[ "$arch" == "$expected_arch" && "$license" == "GPL-3.0-only" && "$url" == "https://sigilnest.com" ]]; then
            linux_pass "$label:pkginfo" "pkgname=$pkgname pkgver=$pkgver arch=$arch license=$license"
        else
            linux_fail "$label:pkginfo" "pkgname=$pkgname pkgver=$pkgver arch=$arch license=$license url=$url"
        fi
        if grep -q '^install = ' "$root/.PKGINFO"; then
            linux_fail "$label:pkginfo-install" "unexpected install scriptlet reference"
        else
            linux_pass "$label:pkginfo-install" "no install scriptlet reference"
        fi
    else
        linux_fail "$label:pkginfo" ".PKGINFO missing"
    fi
    if [[ -f "$root/.MTREE" ]]; then
        local mout="$item/mtree.txt"
        python3 "$work/lib/mtree_check.py" "$root/.MTREE" "$root" "$label" > "$mout" 2>&1 || true
        consume_results "$mout"
    else
        linux_fail "$label:mtree" ".MTREE missing"
    fi
    if [[ -f "$root/.BUILDINFO" ]]; then
        linux_info "$label:buildinfo" "$(grep -E '^(builddir|startdir|pkgver|pkgbuild_sha256sum) = ' "$root/.BUILDINFO" | tr '\n' ' ' | cut -c1-240 || true)"
    fi
    scan_tree "$root" "$atype" "$expected_arch" "$label"
    check_desktop_exec "$root" "$label"
    audit_elfs_in_tree "$root" "$label" "$expected_arch" "$atype" "$([[ "$atype" == "arch-source" ]] && echo 1 || echo 0)"
}

audit_flatpak() {
    local artifact="$1" root="$2" label="$3" expected_arch="$4" expected_version="$5"
    local item="$item_work"
    local fw="$item/flatpak"
    mkdir -p "$fw/repo"
    local backend=""
    if linux_have flatpak && linux_have ostree; then
        backend="host"
    elif [[ "$use_rootfs" -eq 1 ]] && linux_have bwrap && [[ -f "$(rootfs_dir ubuntu2404)/.sigilnest-rootfs" ]]; then
        backend="rootfs"
    fi
    if [[ -z "$backend" ]]; then
        linux_skip "$label:flatpak-inspect" "host flatpak/ostree unavailable and ubuntu2404 rootfs cache not present"
        return 0
    fi
    cp "$artifact" "$fw/bundle.flatpak"
    local run_script='
set -euo pipefail
rm -rf /work/repo /work/root
mkdir -p /work/repo
ostree --repo=/work/repo init --mode=archive >/dev/null
flatpak build-import-bundle /work/repo /work/bundle.flatpak >/work/import.log 2>&1
ref="$(ostree --repo=/work/repo refs | head -n 1)"
[ -n "$ref" ]
printf "%s\n" "$ref" > /work/ref.txt
ostree --repo=/work/repo cat "$ref" metadata > /work/metadata
ostree --repo=/work/repo ls -R "$ref" > /work/files.txt
ostree --repo=/work/repo checkout --user-mode "$ref" /work/root
'
    if [[ "$backend" == "host" ]]; then
        if ! ( cd "$fw" && sed 's|/work/|./|g' <<<"$run_script" > run.sh && bash run.sh ) > "$fw/run.log" 2>&1; then
            linux_fail "$label:flatpak-inspect" "flatpak/ostree import+checkout failed (see run.log)"
            return 0
        fi
    else
        if ! rootfs_run ubuntu2404 --work "$fw" --no-repo -- bash -c "$run_script" > "$fw/run.log" 2>&1; then
            linux_fail "$label:flatpak-inspect" "flatpak/ostree import+checkout failed in ubuntu2404 rootfs (see run.log)"
            return 0
        fi
    fi
    linux_pass "$label:flatpak-inspect" "bundle imported into temporary ostree repo and checked out ($backend tools)"
    local meta="$fw/metadata" manifest_json="$fw/root/files/manifest.json"
    local fout="$item/flatpak-check.txt"
    python3 "$work/lib/flatpak_check.py" "$meta" "$manifest_json" "$expected_arch" "$label" "$fw/files.txt" > "$fout" 2>&1 || true
    consume_results "$fout"
    if [[ -d "$fw/root/files" ]]; then
        cp -a "$fw/root/files" "$root" 2>/dev/null || true
    fi
    if [[ -f "$root/metadata" ]]; then
        cp "$fw/root/metadata" "$root/metadata" 2>/dev/null || true
    else
        cp "$meta" "$root/metadata" 2>/dev/null || true
    fi
    scan_tree "$root" flatpak "$expected_arch" "$label"
    check_desktop_exec "$root" "$label"
    audit_elfs_in_tree "$root" "$label" "$expected_arch" flatpak 0
}

# ---------------------------------------------------------------------------
# Artifact dispatcher
# ---------------------------------------------------------------------------
audit_artifact() {
    local artifact="$1"
    item_index=$((item_index + 1))
    item_work="$work/items/$item_index"
    mkdir -p "$item_work"
    local base label size sha
    base="$(basename "$artifact")"
    label="$base"
    size="$(linux_file_size "$artifact" 2>/dev/null || echo 0)"
    sha="$(linux_sha256 "$artifact" 2>/dev/null || echo unavailable)"
    linux_info "artifact" "$(display_path "$artifact") ($size bytes, sha256=$sha)"

    local expected_arch="" expected_version="" expected_release="" atype=""
    case "$base" in
        *.tar.gz|*.tgz)
            atype="portable"
            if [[ "$base" =~ ^SigilNest-(.+)-linux-(x86_64|aarch64)\.tar\.gz$ ]]; then
                expected_version="${BASH_REMATCH[1]}"
                expected_arch="${BASH_REMATCH[2]}"
            fi
            ;;
        *.AppImage)
            atype="appimage"
            if [[ "$base" =~ ^SigilNest-(.+)-linux-(x86_64|aarch64)\.AppImage$ ]]; then
                expected_version="${BASH_REMATCH[1]}"
                expected_arch="${BASH_REMATCH[2]}"
            fi
            ;;
        *.deb)
            atype="deb"
            if [[ "$base" =~ ^sigilnest_(.+)_(amd64|arm64)\.deb$ ]]; then
                expected_version="${BASH_REMATCH[1]}"
                [[ "${BASH_REMATCH[2]}" == "amd64" ]] && expected_arch="x86_64" || expected_arch="aarch64"
            fi
            ;;
        *.rpm)
            atype="rpm"
            if [[ "$base" =~ ^sigilnest-(.+)-([^-]+)\.(x86_64|aarch64)\.rpm$ ]]; then
                expected_version="${BASH_REMATCH[1]}"
                expected_release="${BASH_REMATCH[2]}"
                expected_arch="${BASH_REMATCH[3]}"
            fi
            ;;
        *.pkg.tar.zst)
            if [[ "$base" == sigilnest-bin-* ]]; then
                atype="arch"
            else
                atype="arch-source"
            fi
            if [[ "$base" =~ -(x86_64|aarch64)\.pkg\.tar\.zst$ ]]; then
                expected_arch="${BASH_REMATCH[1]}"
            fi
            ;;
        *.flatpak)
            atype="flatpak"
            if [[ "$base" =~ ^com\.sigilnest\.launcher-(.+)-(x86_64|aarch64)\.flatpak$ ]]; then
                expected_version="${BASH_REMATCH[1]}"
                expected_arch="${BASH_REMATCH[2]}"
            fi
            ;;
        *)
            linux_fail "$label:type" "unrecognized artifact type"
            return 0
            ;;
    esac
    if [[ -z "$expected_arch" ]]; then
        expected_arch="$(linux_arch)"
        linux_warn "$label:arch-infer" "could not infer architecture from filename; assuming $expected_arch"
    fi
    local root="$item_work/root"
    mkdir -p "$root"

    case "$atype" in
        portable) audit_portable "$artifact" "$root" "$label" "$expected_arch" "$expected_version" ;;
        appimage) audit_appimage "$artifact" "$root" "$label" "$expected_arch" "$expected_version" ;;
        deb) audit_deb "$artifact" "$root" "$label" "$expected_arch" "$expected_version" ;;
        rpm) audit_rpm "$artifact" "$root" "$label" "$expected_arch" "$expected_version" "$expected_release" ;;
        arch|arch-source) audit_arch "$artifact" "$root" "$label" "$expected_arch" "$expected_version" "$atype" ;;
        flatpak) audit_flatpak "$artifact" "$root" "$label" "$expected_arch" "$expected_version" ;;
    esac
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
declare -A seen_dirs=()
declare -a unique_sum_dirs=()
for d in "${sum_dirs[@]}"; do
    [[ -n "$d" ]] || continue
    if [[ ! -d "$d" ]]; then
        linux_fail "directory" "missing: $(display_path "$d")"
        continue
    fi
    key="$(cd "$d" && pwd -P)"
    if [[ -z "${seen_dirs[$key]:-}" ]]; then
        seen_dirs[$key]=1
        unique_sum_dirs+=("$key")
    fi
done

declare -A seen_artifacts=()
declare -a all_artifacts=()
for a in "${artifacts[@]}"; do
    if [[ ! -f "$a" ]]; then
        linux_fail "artifact" "missing: $(display_path "$a")"
        continue
    fi
    key="$(cd "$(dirname "$a")" && pwd -P)/$(basename "$a")"
    if [[ -z "${seen_artifacts[$key]:-}" ]]; then
        seen_artifacts[$key]=1
        all_artifacts+=("$key")
    fi
done
for d in "${discover_dirs[@]}"; do
    [[ -d "$d" ]] || continue
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        key="$(cd "$(dirname "$f")" && pwd -P)/$(basename "$f")"
        if [[ -z "${seen_artifacts[$key]:-}" ]]; then
            seen_artifacts[$key]=1
            all_artifacts+=("$key")
        fi
    done < <(find "$d" -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tgz' -o -name '*.AppImage' -o -name '*.deb' -o -name '*.rpm' -o -name '*.pkg.tar.zst' -o -name '*.flatpak' \) -print | LC_ALL=C sort)
done

for d in "${unique_sum_dirs[@]}"; do
    audit_checksum_dir "$d"
done

if [[ "${#all_artifacts[@]}" -eq 0 ]]; then
    linux_fail "artifacts" "no artifacts found to audit"
else
    for a in "${all_artifacts[@]}"; do
        audit_artifact "$a"
    done
fi

linux_summary
