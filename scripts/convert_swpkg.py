#!/usr/bin/env python3
"""Convert an original Switch game (or a downloaded update) into a Switchitup package.

Used by the Windows panel (panel/switchitup_panel.py), and usable from a terminal:

  python3 scripts/convert_swpkg.py --input <game.nup | game.nsp | game.xci | folder | cached build> --out <packages dir>

What it does with the selected input:
  * a cached build folder (<title ID>_build with patched_v*/): packaged as it is;
  * an original .nup / .nsp / .xci / .nca file, or a folder holding one game's files:
    identified (title ID, versions, update or base), matched against the cached build in
    ~/gamestopad-builds/<title ID>_build for exactly the version the input packs, and
    otherwise converted with the existing pipeline (scripts/build_ipa_from_nsp.py, which
    extracts, rewrites the code and prepares the shaders), stopped before the per-game IPA
    (SWITCHITUP_PACKAGE_ONLY=1). The build folder is then packaged by scripts/pack_swpkg.py
    into <title ID>.swpkg, or <title ID>_v<version>.swupd for an update.
  * an update (.swupd) is only packaged from a build of that update's own version: an older
    cached build of the base game is never reused for it.

By default the game data (RomFS.img) goes into the package. --reuse-ipad-data leaves it out
when the same game data is already on the iPad.

Runs on Linux / WSL2 (the conversion pipeline and the iOS cross toolchain live there) and macOS.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SPLIT_STAGING: list[Path] = []
SCRIPTS = REPO / "scripts"
LINUX_HOST = REPO / "dm/tools/linux_host"
sys.path.insert(0, str(SCRIPTS))
sys.path.insert(0, str(REPO / "dm/tools"))

TID_RE = re.compile(r"(?<![0-9A-Fa-f])([0-9A-Fa-f]{16})(?![0-9A-Fa-f])")
GAME_SUFFIXES = {".nup", ".nsp", ".xci", ".nca", ".nsz", ".xcz"}
BUILD_ROOT = Path(os.environ.get("SWITCHITUP_BUILD_ROOT") or (Path.home() / "gamestopad-builds"))


class ConvertError(Exception):
    pass


def say(msg: str) -> None:
    print(msg, flush=True)


def build_env() -> dict:
    """Environment with the Linux host toolchain on PATH (as dm/tools/linux_host/env.sh sets it)."""
    env = dict(os.environ)
    if sys.platform != "darwin":
        root = Path(env.get("GAMESTOPAD_HOST_DIR") or Path(env.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "gamestopad")
        parts = [str(LINUX_HOST / "bin"), str(root / "venv/bin"), str(root / "bin")]
        env["PATH"] = os.pathsep.join(parts + [env.get("PATH", "")])
        env.setdefault("GAMESTOPAD_PYTHON", str(root / "venv/bin/python3"))
        env.setdefault("XLATE", str(root / "tools/dmsh_xlate"))
        env.setdefault("SPIRV_CROSS", str(root / "tools/spirv-cross"))
        env.setdefault("NX_EXTRACT", str(root / "tools/nx_extract"))
    return env


def find_keys(explicit: str, near: Path) -> Path | None:
    cands = []
    if explicit:
        cands.append(Path(explicit))
    if os.environ.get("SWITCHITUP_KEYS"):
        cands.append(Path(os.environ["SWITCHITUP_KEYS"]))
    folder = near if near.is_dir() else near.parent
    for d in [folder, *folder.parents][:4]:
        cands.append(d / "prod.keys")
    cands += [Path.home() / ".switch" / "prod.keys", Path.home() / "prod.keys"]
    for c in cands:
        if c.is_file():
            return c
    return None


def is_build_dir(p: Path) -> bool:
    return p.is_dir() and ((p / "extract").is_dir() or any(c.is_dir() and c.name.startswith("patched") for c in p.iterdir()))


def nup_info(path: Path) -> dict:
    import pack_nup
    n = pack_nup.Nup(path)
    try:
        app, base, vers, dlc = pack_nup.scan(n)
    except pack_nup.Error as e:
        raise ConvertError(str(e)) from e
    versions = sorted(vers)
    newest = versions[-1] if versions else (base.version if base else 0)
    # A NUP of an update alone (no base game) is an update; a NUP with its base game is a game.
    update_only = base is None and bool(vers)
    label = ""
    try:
        label = pack_nup.display_label(vers[versions[-1]] if versions else base) or ""
    except Exception:
        label = ""
    return {
        "kind": "nup",
        "title_id": f"{app:016X}",
        "versions": [f"v{v}" for v in versions] + ([f"v{base.version}"] if base else []),
        "newest": f"v{newest}" if versions else None,
        "update_only": update_only,
        "dlc": [f"{d:016X}" for d in dlc],
        "label": label,
        "needs_keys": False,
    }


def nsp_contents(paths: list[Path], keys: Path | None) -> dict:
    """{path: [(type, title ID, version)]} from nx_extract --contents (needs prod.keys)."""
    nx = os.environ.get("NX_EXTRACT") or shutil.which("nx_extract") or str(Path.home() / ".local/share/gamestopad/tools/nx_extract")
    if not Path(nx).exists():
        raise ConvertError("nx_extract not found: run dm/tools/linux_host/setup.sh in WSL2.")
    if keys is None:
        raise ConvertError("prod.keys is needed to read this NSP/XCI. Put prod.keys next to the game, or set SWITCHITUP_KEYS.")
    out = {}
    for p in paths:
        r = subprocess.run([nx, str(keys), "--contents", str(p)], capture_output=True, text=True, env=build_env())
        if r.returncode != 0:
            out[p] = f"unreadable ({(r.stderr or r.stdout).strip().splitlines()[-1] if (r.stderr or r.stdout).strip() else r.returncode})"
            continue
        rows = []
        for line in r.stdout.splitlines():
            parts = line.split("\t") if "\t" in line else line.split()
            if len(parts) >= 3:
                try:
                    rows.append((parts[0], int(parts[1], 16), int(parts[2].lstrip("v"))))
                except ValueError:
                    pass
        out[p] = rows
    return out


def app_of(tid: int) -> tuple[int, str]:
    low = tid & 0xFFF
    if low == 0:
        return tid, "base"
    if low == 0x800:
        return tid & ~0xFFF, "update"
    return (tid & ~0xFFF) - 0x1000, "dlc"


def filename_tid(p: Path) -> tuple[str, str] | None:
    m = TID_RE.search(p.name)
    if not m:
        return None
    app, kind = app_of(int(m.group(1), 16))
    return f"{app:016X}", kind


def folder_packages(folder: Path) -> list[Path]:
    return sorted(p for p in folder.iterdir() if p.is_file() and p.suffix.lower() in GAME_SUFFIXES)


def dump_root(inp: Path) -> Path | None:
    """The extracted dump folder for inp, or None. Accepts the dump itself, or base/, updates/<version>/,
    game_switch1/ or game_switch2/ inside it."""
    import pack_dump
    if not inp.is_dir():
        return None
    if pack_dump.is_dump(inp):
        return inp
    parent = inp.parent
    if inp.name in ("base", "game_switch1", "game_switch2") and pack_dump.is_dump(parent):
        return parent
    if parent.name == "updates" and pack_dump.is_dump(parent.parent):
        return parent.parent
    return None


def dump_info(dump: Path, want_update: bool) -> dict:
    import pack_dump
    try:
        app, vers, dlc = pack_dump.scan(dump)
    except pack_dump.Error as e:
        raise ConvertError(str(e)) from e
    versions = sorted(vers)
    newest = versions[-1] if versions else 0
    update_only = pack_dump.base_of(dump) is None and bool(versions)
    is_update = want_update or update_only
    return {
        "kind": "dump",
        "title_id": f"{app:016X}",
        "versions": [f"v{v}" for v in versions],
        "newest": f"v{newest}" if versions else "v0",
        "update_only": update_only,
        "dlc": [f"{d:016X}" for d in dlc],
        "is_update": is_update,
        "package": f"v{newest}" if (is_update and versions) else None,
        "pipeline_input": str(dump),
        "selected": str(dump),
        "needs_keys": False,
    }


def split_parts(inp: Path) -> tuple[Path, list[Path]] | None:
    """A FAT32 split package: a folder named *.nsp / *.xci / *.nsz / *.xcz / *.nup holding 00, 01, ...
    or a file named *.nsp.00 with its following parts beside it. Returns (joined name, parts)."""
    suffixes = {".nsp", ".xci", ".nsz", ".xcz", ".nup"}
    if inp.is_dir() and inp.suffix.lower() in suffixes:
        parts = sorted((p for p in inp.iterdir() if p.is_file() and p.name.isdigit()), key=lambda p: int(p.name))
        if parts and parts[0].name in ("00", "0"):
            return inp, parts
    if inp.is_file():
        m = re.fullmatch(r"(.+\.(?:nsp|xci|nsz|xcz|nup))\.(\d+)", inp.name, re.I)
        if m and int(m.group(2)) == 0:
            stem = m.group(1)
            parts = []
            for p in inp.parent.iterdir():
                mm = re.fullmatch(re.escape(stem) + r"\.(\d+)", p.name, re.I)
                if p.is_file() and mm:
                    parts.append((int(mm.group(1)), p))
            parts = [p for _, p in sorted(parts)]
            if parts:
                return inp.parent / stem, parts
    if inp.is_file() and inp.name.isdigit() and inp.parent.suffix.lower() in suffixes:
        return split_parts(inp.parent)
    if inp.is_dir():
        # The folder holding the parts, when the user picked the folder rather than the first part.
        for child in sorted(inp.iterdir()):
            if child.is_dir() and child.suffix.lower() in suffixes:
                got = split_parts(child)
                if got:
                    return got
    return None


def join_split(name: Path, parts: list[Path]) -> Path:
    staging = Path(tempfile.mkdtemp(prefix="switchitup_split_"))
    dest = staging / name.name
    with dest.open("wb") as out:
        for part in parts:
            with part.open("rb") as src:
                shutil.copyfileobj(src, out, 8 * 1024 * 1024)
    say(f"joined {len(parts)} split parts into {dest.name}")
    return dest


def identify(inp: Path, keys_arg: str, want_update: bool) -> dict:
    """Describe the selection: kind, title ID, whether it is an update, pipeline input."""
    split = split_parts(inp)
    if split:
        joined = join_split(*split)
        SPLIT_STAGING.append(joined.parent)
        info = identify(joined, keys_arg, want_update)
        info["split_staging"] = str(joined.parent)
        info["selected"] = str(inp)
        return info

    dump = dump_root(inp)
    if dump is not None and not is_build_dir(inp):
        return dump_info(dump, want_update)

    if is_build_dir(inp):
        import pack_swpkg
        info = pack_swpkg.inspect_build_dir(inp)
        return {"kind": "build", "title_id": info.get("title_id", ""), "name": info.get("name", ""),
                "version": info.get("version", ""), "is_update": want_update, "build_dir": str(inp)}

    if inp.is_file() and inp.suffix.lower() == ".nup":
        info = nup_info(inp)
        info["is_update"] = want_update or info["update_only"]
        info["pipeline_input"] = str(inp)
        info["package"] = info["newest"] if info["is_update"] else None
        return info

    if inp.is_file() and inp.suffix.lower() in GAME_SUFFIXES:
        keys = find_keys(keys_arg, inp)
        guess = filename_tid(inp)
        selected_kind = guess[1] if guess else "base"
        folder = inp.parent
        siblings = folder_packages(folder)
        contents = {}
        try:
            contents = nsp_contents(siblings, keys)
        except ConvertError as e:
            if keys is None and guess is None:
                raise
            say(f"note: {e}")
        title_id, version, kind = None, None, selected_kind
        rows = contents.get(inp)
        if isinstance(rows, list) and rows:
            kinds = {t: (i, v) for t, i, v in rows}
            if "Patch" in kinds and "Application" not in kinds:
                kind = "update"
            elif "AddOnContent" in kinds and len(kinds) == 1:
                kind = "dlc"
            tid, version = (kinds.get("Patch") or kinds.get("Application") or next(iter(kinds.values())))
            title_id = f"{app_of(tid)[0]:016X}"
        elif guess:
            title_id = guess[0]
        if version is None:
            vm = re.search(r"\[v(\d+)\]", inp.name)
            if vm and kind == "update":
                version = int(vm.group(1))
        if not title_id:
            raise ConvertError(f"could not tell which game {inp.name} is: its title ID is not in the file name and its contents could not be read.")
        is_update = want_update or kind == "update"
        # Pipeline input: the folder when it holds this game's base, else a staging folder.
        base_here = False
        for s in siblings:
            r = contents.get(s)
            if isinstance(r, list) and any(t == "Application" and app_of(i)[0] == int(title_id, 16) for t, i, _ in r):
                base_here = True
            elif not isinstance(r, list):
                g = filename_tid(s)
                if g and g[0] == title_id and g[1] == "base":
                    base_here = True
        if kind == "base":
            base_here = True
        return {"kind": "nsp", "title_id": title_id, "is_update": is_update, "content_kind": kind,
                "version_number": version, "package": f"v{version}" if (is_update and version is not None) else None,
                "pipeline_input": str(folder), "selected": str(inp), "base_here": base_here,
                "needs_keys": True, "keys": str(keys) if keys else ""}

    if inp.is_dir():
        nups = [p for p in folder_packages(inp) if p.suffix.lower() == ".nup"]
        if len(nups) == 1:
            info = identify(nups[0], keys_arg, want_update)
            info["pipeline_input"] = str(inp)
            return info
        pkgs = folder_packages(inp)
        if pkgs:
            # Identify from the base package if present, else the first package.
            chosen = pkgs[0]
            for p in pkgs:
                g = filename_tid(p)
                if g and g[1] == "base":
                    chosen = p
                    break
            info = identify(chosen, keys_arg, want_update)
            info["pipeline_input"] = str(inp)
            if not want_update:
                info["is_update"] = False
            return info
        raise ConvertError(f"{inp} is neither a cached build folder nor a folder holding a Switch game (.nup/.nsp/.xci).")
    raise ConvertError(f"not found: {inp}")


def profile_name(tid: str, build: Path | None) -> str:
    cands = []
    if build:
        cands.append(build / "profile" / tid / "game.tsv")
    cands.append(REPO / "dm/games" / tid / "game.tsv")
    for c in cands:
        if c.is_file():
            for line in c.read_text(encoding="utf-8", errors="ignore").splitlines():
                if line.startswith("name\t"):
                    return line.split("\t", 1)[1].strip()
    return ""


def cached_versions(build: Path) -> list[str]:
    if not build.is_dir():
        return []
    return sorted(p.name.removeprefix("patched_") for p in build.iterdir()
                  if p.is_dir() and p.name.startswith("patched_") and any(p.glob("*.fixups.tsv")))


def cache_complete(build: Path, ver: str) -> tuple[bool, str]:
    patched = build / f"patched_{ver}"
    if not patched.is_dir() or not any(patched.glob("*.fixups.tsv")):
        return False, f"no rewritten modules patched_{ver}"
    ext = build / "extract" / ver
    if not ext.is_dir():
        return False, f"no extracted files extract/{ver}"
    return True, ""


def wanted_version(info: dict, build: Path) -> str | None:
    """The extract/patched version the selection must be packaged from, when known."""
    if info.get("package"):
        return info["package"]
    if info["kind"] == "nup":
        # The pipeline packs the newest version in the NUP.
        vs = info.get("versions") or []
        if vs:
            return max(vs, key=lambda v: int(v[1:] or 0))
    if info["kind"] == "nsp" and not info.get("is_update"):
        vs = cached_versions(build)
        # Without content versions, accept the cache only if it holds exactly one version.
        return vs[0] if len(vs) == 1 else None
    return None


def run_pipeline(info: dict, keys_arg: str, append=say) -> Path:
    src = Path(info["pipeline_input"])
    staging = None
    if info["kind"] == "nsp" and info.get("is_update") and not info.get("base_here"):
        cached = BUILD_ROOT / f"{info['title_id']}_build"
        if not (cached / "extract").is_dir():
            raise ConvertError(f"{Path(info['selected']).name} is an update, and the base game is neither beside it nor in a cached build. "
                               "Put the base game in the same folder as the update and try again.")
        # Stage the update beside a link to the cached extraction? The pipeline needs the base package.
        raise ConvertError(f"{Path(info['selected']).name} is an update: put the base game file in the same folder as the update, then convert it again.")
    if info["kind"] == "nsp":
        folder = src
        pkgs = folder_packages(folder)
        others = [p for p in pkgs if (g := filename_tid(p)) and g[0] != info["title_id"]]
        if others:
            staging = Path(tempfile.mkdtemp(prefix="switchitup_stage_"))
            for p in pkgs:
                g = filename_tid(p)
                if g is None or g[0] == info["title_id"]:
                    os.symlink(p, staging / p.name)
            src = staging
    cmd_py = sys.executable
    cmd = [cmd_py, str(SCRIPTS / "build_ipa_from_nsp.py"), str(src), "--build-root", str(BUILD_ROOT),
           "--romfs", "separate", "--progress", "lines", "--no-heap-check"]
    if sys.platform != "darwin":
        cmd.append("--allow-other-metal")
    if info.get("package"):
        cmd += ["--package", info["package"]]
    if info.get("title_id"):
        cmd += ["--title-id", info["title_id"]]
    keys = find_keys(keys_arg, Path(info.get("selected") or src))
    if keys:
        cmd += ["--keys", str(keys)]
    env = build_env()
    env["SWITCHITUP_PACKAGE_ONLY"] = "1"
    append("$ " + " ".join(cmd))
    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env, cwd=str(REPO))
        assert proc.stdout is not None
        build_dir = None
        for line in proc.stdout:
            line = line.rstrip()
            if line.startswith("SWITCHITUP_BUILD_DIR="):
                build_dir = Path(line.split("=", 1)[1])
            append(line)
        rc = proc.wait()
    finally:
        if staging:
            shutil.rmtree(staging, ignore_errors=True)
    if rc != 0:
        raise ConvertError(f"conversion pipeline failed (exit code {rc}). See the log above.")
    if build_dir is None:
        build_dir = BUILD_ROOT / f"{info['title_id']}_build"
    return build_dir


def icon_from_nup(path: Path, dest: Path) -> Path | None:
    """Write the icon stored in a NUP's control metadata, if the container has one."""
    try:
        import pack_nup
        n = pack_nup.Nup(path)
        app, base, vers, _dlc = pack_nup.scan(n)
    except Exception:
        return None
    order = []
    if vers:
        order.append(vers[max(vers)])
    if base is not None:
        order.append(base)
    order += [k for k in n.packages if k not in order]
    for k in order:
        try:
            data = pack_nup.icon_of(k.meta())
        except Exception:
            data = None
        if data and pack_nup.image(data):
            dest.write_bytes(data)
            return dest
    return None


def find_icon(info: dict, build: Path, extract: Path | None, explicit: str) -> Path | None:
    if explicit:
        p = Path(explicit)
        return p if p.is_file() else None
    if extract:
        for name in ("icon.jpg", "icon.png", "icon_AmericanEnglish.dat"):
            if (extract / name).is_file():
                return extract / name
    src = Path(info.get("pipeline_input") or info.get("selected") or "")
    candidates = []
    if src.is_file() and src.suffix.lower() == ".nup":
        candidates.append(src)
    elif src.is_dir():
        candidates += sorted(x for x in src.iterdir() if x.is_file() and x.suffix.lower() == ".nup")
    for c in candidates:
        got = icon_from_nup(c, build / "switchitup_icon.bin")
        if got:
            return got
    return None


def package(build: Path, out: Path, info: dict, args, ver: str | None) -> int:
    import pack_swpkg
    binfo = pack_swpkg.inspect_build_dir(build)
    if ver:
        patched = build / f"patched_{ver}"
        if patched.is_dir():
            binfo_patched = str(patched)
        else:
            raise ConvertError(f"the build folder {build} has no rewritten modules for {ver}.")
    else:
        binfo_patched = binfo.get("patched")
    if not binfo_patched:
        raise ConvertError(f"no rewritten modules in {build}.")
    patched = Path(binfo_patched)
    pver = patched.name.removeprefix("patched_")
    extract = build / "extract" / pver
    if not extract.is_dir():
        extract = Path(binfo["extract"]) if binfo.get("extract") else None
    # The title ID comes from the selection itself; a form value is only a fallback.
    tid = (info.get("title_id") or binfo.get("title_id") or args.title_id or "").upper()
    name = binfo.get("name") or ""
    if name.startswith("Switch Title "):
        name = ""
    name = name or profile_name(tid, build) or args.name or ""
    version = ""   # detected from the build; a stale form value must not rename the package
    if not version:
        # display version for this package version from the profile build rows
        prof = build / "profile" / tid / "game.tsv"
        for gtsv in (prof, REPO / "dm/games" / tid / "game.tsv"):
            if gtsv.is_file():
                for line in gtsv.read_text(encoding="utf-8", errors="ignore").splitlines():
                    parts = line.split("\t")
                    if len(parts) >= 3 and parts[0] == "build" and parts[1] == pver:
                        version = parts[2].strip()
                        break
            if version:
                break
        version = version or binfo.get("version") or "1.0.0"
    # --build-dir lets pack_swpkg.py find <build>/profile/<TitleID>/ (shader_map.tsv and the other
    # profile tables); --patched still selects this version's rewritten modules explicitly.
    cmd = [sys.executable, str(SCRIPTS / "pack_swpkg.py"), "--out", str(out), "--title-id", tid,
           "--build-dir", str(build), "--patched", str(patched), "--version", version]
    if name:
        cmd += ["--name", name]
    if extract:
        cmd += ["--extract", str(extract)]
    msl = None
    if (build / "shader/ios").is_dir():
        msl = build / "shader/ios"
    elif binfo.get("msl"):
        msl = Path(binfo["msl"])
    if args.include_msl and msl:
        cmd += ["--msl", str(msl)]
    else:
        cmd.append("--no-msl")
    romfs = (extract / "RomFS.img") if extract else None
    if args.reuse_ipad_data:
        cmd.append("--no-romfs")
        say("Game data left out: reusing the game data already on the iPad.")
    elif romfs and romfs.exists():
        cmd += ["--romfs", str(romfs)]
    elif not info.get("is_update"):
        raise ConvertError(f"game data (RomFS.img) not found for {pver} in {build}. Tick 'game data already on the iPad' only if it is.")
    icon = find_icon(info, build, extract, args.icon or "")
    if icon:
        cmd += ["--icon", str(icon)]
        say(f"Icon: {icon}")
    else:
        say("No icon in this game's files (this NUP carries none). The app shows its fallback tile; "
            "a custom icon can be given in Advanced.")
    if info.get("is_update"):
        cmd.append("--update")
    if args.link_large:
        cmd.append("--link-large")
    say("$ " + " ".join(cmd))
    return subprocess.run(cmd, env=build_env()).returncode


def convert(args) -> int:
    inp = Path(args.input).expanduser()
    if not inp.exists():
        raise ConvertError(f"not found: {inp}")
    info = identify(inp, args.keys, args.update)
    if args.inspect:
        print(json.dumps(info, indent=2))
        return 0
    detected = (info.get("title_id") or "").upper()
    tid = detected or (args.title_id or "").upper()
    if detected and args.title_id and args.title_id.upper() != detected:
        say(f"Ignoring title ID {args.title_id.upper()} from the form: the selected file is {detected}.")
    if not tid:
        raise ConvertError("could not determine the title ID.")
    info["title_id"] = tid
    kind = "update (.swupd)" if info.get("is_update") else "game (.swpkg)"
    say(f"Selected: {inp.name} -> {tid} {kind}")
    out = Path(args.out).expanduser().resolve() if args.out else Path(".")
    if not args.plan:
        out.mkdir(parents=True, exist_ok=True)

    if info["kind"] == "build":
        build = Path(info["build_dir"])
        say(f"Packaging cached build {build}")
        return package(build, out, info, args, None)

    build = BUILD_ROOT / f"{tid}_build"
    ver = wanted_version(info, build)
    use_cache = False
    if not args.rebuild and ver:
        ok, why = cache_complete(build, ver)
        if ok:
            use_cache = True
            say(f"Reusing cached build {build} ({ver}: same version as the selected {'update' if info.get('is_update') else 'game'}).")
        else:
            have = cached_versions(build)
            say(f"Cached build not reused for {ver}: {why}." + (f" Cache holds {', '.join(have)}." if have else ""))
    elif not ver:
        say("The selected file's version is not known in advance; converting so the right version is packaged.")
    if args.plan:
        say(f"PLAN: {'reuse ' + str(build) + ' ' + str(ver) if use_cache else 'convert with the pipeline'}")
        return 0
    if use_cache:
        return package(build, out, info, args, ver)
    say("Converting with the game pipeline (extract, rewrite code, prepare shaders)...")
    build = run_pipeline(info, args.keys)
    if ver:
        ok, why = cache_complete(build, ver)
        if not ok:
            raise ConvertError(f"after conversion, {why} in {build}.")
    return package(build, out, info, args, ver)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--input", required=True, help="original game/update file, game folder, or cached build folder")
    ap.add_argument("--out", help="packages folder")
    ap.add_argument("--update", action="store_true", help="package as an update (.swupd)")
    ap.add_argument("--reuse-ipad-data", action="store_true", help="leave RomFS.img out: the same game data is already on the iPad")
    ap.add_argument("--no-msl", dest="include_msl", action="store_false", help="leave the Metal shaders out")
    ap.add_argument("--rebuild", action="store_true", help="do not reuse a cached build")
    ap.add_argument("--link-large", action="store_true", help="hardlink large files instead of copying")
    ap.add_argument("--keys", default="", help="prod.keys (NSP/XCI only)")
    ap.add_argument("--title-id")
    ap.add_argument("--name")
    ap.add_argument("--version")
    ap.add_argument("--icon")
    ap.add_argument("--inspect", action="store_true", help="print what the input is and exit")
    ap.add_argument("--plan", action="store_true", help="say whether a cached build would be reused, without converting")
    args = ap.parse_args()
    if not (args.inspect or args.plan) and not args.out:
        ap.error("--out is required")
    try:
        return convert(args)
    except ConvertError as e:
        say(f"ERROR: {e}")
        return 1
    finally:
        for staging in SPLIT_STAGING:
            shutil.rmtree(staging, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
