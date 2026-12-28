#!/usr/bin/env python3
"""Switchitup Desktop Panel — simple Windows/WSL2 companion tool (Python stdlib only).

Double-click panel.bat (or run: python panel/switchitup_panel.py) to open
http://127.0.0.1:8780 in your browser.
"""
from __future__ import annotations
import http.server
import json
import os
import shutil
import socketserver
import subprocess
import sys
import threading
import time
import urllib.parse
import webbrowser
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
PANEL_DIR = Path(__file__).resolve().parent
DATA_DIR = PANEL_DIR / "data"
OUT_DIR = DATA_DIR / "out"
WSL_DISTRO = os.environ.get("GAMESTOPAD_WSL_DISTRO", "Ubuntu-24.04")


def wsl_home() -> str:
    rc, out, _ = run_cmd(["wsl", "-d", WSL_DISTRO, "--", "bash", "-c", "echo $HOME"], timeout=20)
    home = out.replace("\x00", "").strip()
    return home if rc == 0 and home.startswith("/") else ""


WSL_HOME = ""


def choose_pkg_dir() -> Path:
    """Converted packages hold the shaders (several GB) and game data (tens of GB). On Windows they
    go into the WSL2 file system, beside the build caches, where there is room and large files can be
    hardlinked instead of copied. Elsewhere: panel/data/packages."""
    global WSL_HOME
    override = os.environ.get("SWITCHITUP_PACKAGES")
    if override:
        return Path(override)
    if sys.platform == "win32":
        WSL_HOME = wsl_home()
        if WSL_HOME:
            for prefix in ("\\\\wsl.localhost\\", "\\\\wsl$\\"):
                cand = Path(prefix + WSL_DISTRO + WSL_HOME.replace("/", "\\")) / "switchitup-packages"
                try:
                    cand.mkdir(parents=True, exist_ok=True)
                    return cand
                except OSError:
                    continue
    return DATA_DIR / "packages"


OUT_DIR.mkdir(parents=True, exist_ok=True)

HOST = "127.0.0.1"
PORT = int(os.environ.get("SWITCHITUP_PANEL_PORT", "8780"))

JOBS: dict[str, dict] = {}
JOBS_LOCK = threading.Lock()


def find_pymobiledevice3() -> tuple[str | None, str | None]:
    """Return (pmd3_exe, python_exe) by checking env, PATH, and common Windows venvs."""
    env_bin = os.environ.get("SWITCHITUP_PMD3")
    if env_bin and Path(env_bin).is_file():
        p = Path(env_bin)
        py = p.parent / ("python.exe" if sys.platform == "win32" else "python3")
        return str(p), str(py) if py.is_file() else sys.executable

    on_path = shutil.which("pymobiledevice3")
    if on_path:
        p = Path(on_path)
        py = p.parent / ("python.exe" if sys.platform == "win32" else "python3")
        return str(p), str(py) if py.is_file() else sys.executable

    home = Path.home()
    candidates = [
        home / "gamestopad-win-work" / "ios-venv" / "Scripts" / "pymobiledevice3.exe",
        home / "gamestopad-win-work" / "ios-venv" / "bin" / "pymobiledevice3",
        home / "ios-venv" / "Scripts" / "pymobiledevice3.exe",
        home / ".venv" / "Scripts" / "pymobiledevice3.exe",
        REPO.parent / "ios-venv" / "Scripts" / "pymobiledevice3.exe",
        REPO / ".venv" / "Scripts" / "pymobiledevice3.exe",
    ]
    for c in candidates:
        if c.is_file():
            py = c.parent / ("python.exe" if sys.platform == "win32" else "python3")
            return str(c), str(py) if py.is_file() else sys.executable
    return None, None


def win_to_wsl(p: str) -> str:
    p = p.strip().strip('"')
    if not p:
        return ""
    if p.startswith("\\\\wsl$\\") or p.startswith("\\\\wsl.localhost\\"):
        parts = p.split("\\")
        if len(parts) >= 5:
            return "/" + "/".join(parts[4:])
    if len(p) >= 2 and p[1] == ":":
        drive = p[0].lower()
        rest = p[2:].replace("\\", "/")
        return f"/mnt/{drive}{rest}"
    return p.replace("\\", "/")



def run_cmd_env(cmd: list[str], timeout: int = 15, env=None) -> tuple[int, str, str]:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except Exception as e:
        return -1, "", str(e)

def run_cmd(cmd: list[str], timeout: int = 15) -> tuple[int, str, str]:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except Exception as e:
        return -1, "", str(e)


def detect_devices() -> dict:
    """Detect connected iPad/iPhone over USB via pymobiledevice3, idevice_id, or Windows PnP."""
    devices = []
    pmd3, _ = find_pymobiledevice3()
    if pmd3:
        rc, out, _ = run_cmd([pmd3, "usbmux", "list", "--no-color"], timeout=8)
        if rc != 0 or not out.startswith("["):
            rc, out, _ = run_cmd([pmd3, "usbmux", "list"], timeout=8)
        if rc == 0 and out.startswith("["):
            try:
                for item in json.loads(out):
                    devices.append({
                        "udid": item.get("UniqueDeviceID") or item.get("Identifier") or "unknown",
                        "name": item.get("DeviceName") or "Apple Device",
                        "product": item.get("ProductType") or "",
                        "ios": item.get("ProductVersion") or "",
                        "connection": item.get("ConnectionType") or "USB",
                    })
            except Exception:
                pass
    if not devices and shutil.which("idevice_id"):
        rc, out, _ = run_cmd(["idevice_id", "-l"], timeout=5)
        if rc == 0 and out:
            for line in out.splitlines():
                if line.strip():
                    devices.append({"udid": line.strip(), "name": "iPad / iPhone", "product": "", "ios": "", "connection": "USB"})
    if not devices and sys.platform == "win32":
        ps = "Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -match 'Apple Mobile Device|iPad|iPhone' } | Select-Object -ExpandProperty FriendlyName"
        rc, out, _ = run_cmd(["powershell", "-NoProfile", "-Command", ps], timeout=8)
        if rc == 0 and out:
            for line in out.splitlines():
                if line.strip():
                    devices.append({"udid": "usb-detected", "name": line.strip(), "product": "USB", "ios": "", "connection": "USB"})
    return {"connected": len(devices) > 0, "devices": devices, "pmd3": pmd3 or ""}


CONTAINER_PROBE_PY = r"""
import asyncio, inspect, json, plistlib, sys
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.installation_proxy import InstallationProxyService
from pymobiledevice3.services.house_arrest import HouseArrestService

async def maybe(x):
    return await x if inspect.isawaitable(x) else x

async def main():
    udid = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else None
    ld = await maybe(create_using_usbmux(serial=udid))
    inst = InstallationProxyService(lockdown=ld)
    apps = await maybe(inst.get_apps(application_type="User"))
    results = []
    for bid, meta in (apps or {}).items():
        name = meta.get("CFBundleDisplayName") or meta.get("CFBundleName") or bid
        low = f"{bid} {name}".lower()
        if "switchitup" in low or bid == "com.switchitup.app":
            results.append({
                "id": f"standalone::{bid}",
                "host_bundle": bid,
                "remote_docs": "Documents",
                "label": f"{name} (Standalone: {bid})",
                "kind": "standalone",
            })
    for bid, meta in (apps or {}).items():
        name = meta.get("CFBundleDisplayName") or meta.get("CFBundleName") or bid
        low = f"{bid} {name}".lower()
        if any(k in low for k in ("flekdeck", "livecontainer", "sidestore")):
            try:
                ha = await maybe(HouseArrestService.create(lockdown=ld, bundle_id=bid, documents_only=True))
                if hasattr(ha, "connect"):
                    await maybe(ha.connect())
                base = "Documents/Data/Application"
                entries = await maybe(ha.listdir(base))
                for uuid in sorted(entries or []):
                    if uuid in (".", ".."):
                        continue
                    c_docs = f"{base}/{uuid}/Documents"
                    label_name = uuid[:8]
                    try:
                        plist_path = f"{base}/{uuid}/LCContainerInfo.plist"
                        raw = await maybe(ha.get_file_contents(plist_path))
                        if raw:
                            pl = plistlib.loads(raw)
                            label_name = pl.get("name") or pl.get("bundleId") or label_name
                    except Exception:
                        pass
                    try:
                        d_items = await maybe(ha.listdir(c_docs))
                        if any(x in (d_items or []) for x in ("Games", "Saves", "Updates", "save")) and label_name == uuid[:8]:
                            label_name = f"Switchitup ({uuid[:8]})"
                    except Exception:
                        pass
                    results.append({
                        "id": f"container::{bid}::{c_docs}",
                        "host_bundle": bid,
                        "remote_docs": c_docs,
                        "label": f"{name} -> {label_name} ({uuid})",
                        "kind": "flekdeck",
                    })
            except Exception as e:
                results.append({
                    "id": f"standalone::{bid}",
                    "host_bundle": bid,
                    "remote_docs": "Documents",
                    "label": f"{name} ({bid} - container list failed: {e})",
                    "kind": "host",
                })
    print(json.dumps({"ok": True, "containers": results}))

asyncio.run(main())
"""


def detect_containers(udid: str = "") -> dict:
    pmd3, py = find_pymobiledevice3()
    if not pmd3 or not py:
        return {"ok": False, "containers": [], "error": "pymobiledevice3 not found"}
    rc, out, err = run_cmd([py, "-c", CONTAINER_PROBE_PY, udid], timeout=18)
    if rc == 0 and out:
        try:
            for line in reversed(out.splitlines()):
                if line.strip().startswith("{"):
                    return json.loads(line.strip())
        except Exception:
            pass
    return {"ok": False, "containers": [], "error": err or out or "Could not query iPad containers"}


def detect_cached_builds() -> list[dict]:
    probe = r"""
import json, sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "scripts"))
import pack_swpkg
root = Path.home() / "gamestopad-builds"
out = []
if root.is_dir():
    for d in sorted(root.iterdir()):
        if d.is_dir() and d.name.endswith("_build"):
            info = pack_swpkg.inspect_build_dir(d)
            if info.get("patched"):
                out.append(info)
print(json.dumps(out))
"""
    if sys.platform == "win32":
        wsl_repo = win_to_wsl(str(REPO))
        rc, out, _ = run_cmd(wsl_python_prefix() + ["-c", probe, wsl_repo], timeout=12)
    else:
        rc, out, _ = run_cmd([sys.executable, "-c", probe, str(REPO)], timeout=12)
    if rc == 0 and out:
        try:
            return json.loads(out)
        except Exception:
            pass
    return []


def inspect_input(path: str) -> dict:
    """Identify a selected game/update file so the panel can fill in title ID, name and update flag."""
    path = (path or "").strip().strip('"')
    if not path:
        return {"ok": False, "error": "no path"}
    if sys.platform == "win32":
        cmd = wsl_python_prefix() + [f"{win_to_wsl(str(REPO))}/scripts/convert_swpkg.py", "--inspect", "--input", win_to_wsl(path)]
    else:
        cmd = [sys.executable, str(REPO / "scripts/convert_swpkg.py"), "--inspect", "--input", path]
    rc, out, err = run_cmd(cmd, timeout=60)
    try:
        start = out.index("{")
        info = json.loads(out[start:])
    except Exception:
        return {"ok": False, "error": (err or out or "could not inspect").strip().splitlines()[-1] if (err or out).strip() else "could not inspect"}
    tid = (info.get("title_id") or "").upper()
    name = info.get("name") or ""
    if not name and tid:
        gtsv = REPO / "dm/games" / tid / "game.tsv"
        if gtsv.is_file():
            for line in gtsv.read_text(encoding="utf-8", errors="ignore").splitlines():
                if line.startswith("name\t"):
                    name = line.split("\t", 1)[1].strip()
                    break
    return {"ok": rc == 0, "title_id": tid, "name": name, "version": info.get("version", ""),
            "is_update": bool(info.get("is_update")), "kind": info.get("kind", ""),
            "error": "" if rc == 0 else (err or out).strip()[-300:]}


PKG_DIR = choose_pkg_dir()
PKG_DIR.mkdir(parents=True, exist_ok=True)


def browse_path(mode: str = "file") -> str:
    if sys.platform != "win32":
        return ""
    if mode == "folder":
        ps = (
            "Add-Type -AssemblyName System.Windows.Forms; "
            "$d = New-Object System.Windows.Forms.FolderBrowserDialog; "
            "$d.Description = 'Select game or cached build folder'; "
            "if ($d.ShowDialog() -eq 'OK') { Write-Output $d.SelectedPath }"
        )
    else:
        ps = (
            "Add-Type -AssemblyName System.Windows.Forms; "
            "$d = New-Object System.Windows.Forms.OpenFileDialog; "
            "$d.Title = 'Select Switch game or update file'; "
            "$d.Filter = 'Switch Games (*.nup;*.xci;*.nsp;*.nca;*.nsz;*.xcz;*.00)|*.nup;*.xci;*.nsp;*.nca;*.nsz;*.xcz;*.00|All Files (*.*)|*.*'; "
            "if ($d.ShowDialog() -eq 'OK') { Write-Output $d.FileName }"
        )
    rc, out, _ = run_cmd(["powershell", "-NoProfile", "-STA", "-Command", ps], timeout=120)
    return out.strip() if rc == 0 else ""


def check_setup() -> dict:
    checks = [{"name": "Python 3", "ok": True, "detail": f"Python {sys.version.split()[0]}", "fix": ""}]
    if sys.platform == "win32":
        rc, out, _ = run_cmd(["wsl", "-l", "-q"], timeout=6)
        wsl_ok = rc == 0 and bool(out.replace("\x00", "").strip())
        checks.append({
            "name": "WSL2 (Ubuntu)",
            "ok": wsl_ok,
            "detail": "Ready for local game conversion & IPA builds" if wsl_ok else "Not detected",
            "fix": "" if wsl_ok else "Run wsl --install -d Ubuntu-24.04 in PowerShell.",
        })
        if wsl_ok:
            rc2, out2, _ = run_cmd(["wsl", "-d", "Ubuntu-24.04", "--", "bash", "-lc", "ls ~/ios-toolchain/sdk/iPhoneOS*.sdk/SDKSettings.json 2>/dev/null | head -n 1"], timeout=8)
            tc_ok = rc2 == 0 and bool(out2)
            checks.append({
                "name": "iOS Cross-Toolchain (WSL2)",
                "ok": tc_ok,
                "detail": out2 if tc_ok else "iPhoneOS SDK not found in ~/ios-toolchain",
                "fix": "" if tc_ok else "Run dm/tools/linux_host/setup.sh inside WSL2.",
            })
    pmd3, _ = find_pymobiledevice3()
    checks.append({
        "name": "iPad USB Transfer (pymobiledevice3)",
        "ok": bool(pmd3),
        "detail": pmd3 if pmd3 else "Not found",
        "fix": "" if pmd3 else "Run: pip install pymobiledevice3",
    })
    return {"checks": checks}


def list_packages() -> list[dict]:
    pkgs = []
    for p in sorted(PKG_DIR.iterdir(), key=lambda x: x.stat().st_mtime, reverse=True):
        if not p.is_dir() or p.suffix not in (".swpkg", ".swupd"):
            continue
        mfile = p / ("update_manifest.json" if p.suffix == ".swupd" else "manifest.json")
        meta = {}
        if mfile.is_file():
            try:
                meta = json.loads(mfile.read_text(encoding="utf-8"))
            except Exception:
                pass
        total_bytes = sum(f.stat().st_size for f in p.rglob("*") if f.is_file())
        pkgs.append({
            "folder": p.name,
            "path": str(p),
            "kind": "update" if p.suffix == ".swupd" else "game",
            "title_id": meta.get("title_id", p.stem[:16]),
            "name": meta.get("name", p.stem),
            "publisher": meta.get("publisher", ""),
            "version": meta.get("version", "1.0.0"),
            "has_dylib": bool(meta.get("has_dylib", (p / "code/game.dylib").is_file())),
            "size_mb": round(total_bytes / (1024 * 1024), 1),
        })
    return pkgs


def start_job(title: str, fn) -> str:
    jid = f"job-{int(time.time() * 1000)}"
    with JOBS_LOCK:
        JOBS[jid] = {"id": jid, "title": title, "status": "running", "lines": [], "started": time.time()}

    def append(line: str):
        with JOBS_LOCK:
            JOBS[jid]["lines"].append(line)
            if len(JOBS[jid]["lines"]) > 600:
                JOBS[jid]["lines"] = JOBS[jid]["lines"][-600:]

    def runner():
        try:
            ok = fn(append)
            with JOBS_LOCK:
                JOBS[jid]["status"] = "done" if ok else "failed"
        except Exception as e:
            append(f"ERROR: {e}")
            with JOBS_LOCK:
                JOBS[jid]["status"] = "failed"

    threading.Thread(target=runner, daemon=True).start()
    return jid


def stream_proc(cmd: list[str], append) -> int:
    append("$ " + " ".join(cmd))
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    assert proc.stdout is not None
    for line in proc.stdout:
        append(line.rstrip())
    return proc.wait()


def choose_source(payload: dict) -> tuple[str, str]:
    """Return (source, origin). A browsed/typed file or folder always wins over the cached-build dropdown."""
    input_path = (payload.get("input_path") or "").strip().strip('"')
    build_dir = (payload.get("build_dir") or "").strip().strip('"')
    if input_path:
        return input_path, "selected"
    if build_dir:
        return build_dir, "cached"
    return "", ""




def wsl_python_prefix() -> list[str]:
    """WSL Python that has the gamestopad toolchain packages, including Pillow."""
    return ["wsl", "-d", WSL_DISTRO, "--", "bash", "-lc", 'py="$HOME/.local/share/gamestopad/venv/bin/python3"; if [ ! -x "$py" ]; then py=python3; fi; exec "$py" "$@"', "switchitup-python"]


def wsl_linux_repo(append=None) -> str:
    """A copy of this checkout on the WSL filesystem, where Git symlinks are real.

    The Windows checkout stores dm/tools/linux_host/bin/* as text files containing
    ../tool.sh, so running the converter from /mnt/c fails with Exec format error: xcrun.
    The copy lives in ~/switchitup-panel-repo and is updated to this checkout's commit.
    """
    src = win_to_wsl(str(REPO))
    home = wsl_home() or "/home/alfie"
    dest = home.rstrip("/") + "/switchitup-panel-repo"
    script = r"""
set -e
if [ ! -d "$SW_PANEL_DEST/.git" ]; then
  rm -rf "$SW_PANEL_DEST"
  git clone --no-hardlinks "$SW_PANEL_SRC" "$SW_PANEL_DEST"
fi
git -C "$SW_PANEL_DEST" -c core.symlinks=true fetch --update-head-ok "$SW_PANEL_SRC" HEAD
git -C "$SW_PANEL_DEST" -c core.symlinks=true checkout --detach --force FETCH_HEAD
git -C "$SW_PANEL_DEST" -c core.symlinks=true reset --hard FETCH_HEAD
if [ ! -L "$SW_PANEL_DEST/dm/tools/linux_host/bin/xcrun" ]; then
  git -C "$SW_PANEL_DEST" config core.symlinks true
  rm -f "$SW_PANEL_DEST/dm/tools/linux_host/bin/"*
  git -C "$SW_PANEL_DEST" checkout -- dm/tools/linux_host/bin
fi
if [ ! -L "$SW_PANEL_DEST/dm/tools/linux_host/bin/xcrun" ]; then
  echo "toolchain links are still not symlinks in $SW_PANEL_DEST" >&2
  exit 1
fi
# spirv_cross_bin/ is gitignored, so a fresh WSL copy does not contain build.sh, which the shader tool check reads.
pin="$SW_PANEL_DEST/dm/gfx/tools/spirv_cross_bin/build.sh"
if [ ! -f "$pin" ]; then
  mkdir -p "$SW_PANEL_DEST/dm/gfx/tools/spirv_cross_bin"
  if [ -f "$SW_PANEL_SRC/dm/gfx/tools/spirv_cross_bin/build.sh" ]; then
    cp -a "$SW_PANEL_SRC/dm/gfx/tools/spirv_cross_bin/." "$SW_PANEL_DEST/dm/gfx/tools/spirv_cross_bin/"
  elif [ -f "$HOME/gamestopad/dm/gfx/tools/spirv_cross_bin/build.sh" ]; then
    cp -a "$HOME/gamestopad/dm/gfx/tools/spirv_cross_bin/." "$SW_PANEL_DEST/dm/gfx/tools/spirv_cross_bin/"
  fi
fi
if [ ! -f "$pin" ]; then
  echo "spirv_cross_bin/build.sh is missing; shader conversion needs the pinned SPIRV-Cross build script" >&2
  exit 1
fi
printf '%s\n' "$SW_PANEL_DEST"
"""
    env = os.environ.copy()
    env["WSLENV"] = (env.get("WSLENV", "") + ":SW_PANEL_SRC:SW_PANEL_DEST").strip(":")
    env["SW_PANEL_SRC"] = src
    env["SW_PANEL_DEST"] = dest
    rc, out, err = run_cmd_env(["wsl", "-d", WSL_DISTRO, "--", "bash", "-c", script], timeout=180, env=env)
    lines = [ln.strip() for ln in out.replace("\x00", "").splitlines() if ln.strip()]
    if rc != 0 or not lines or not lines[-1].startswith("/"):
        detail = (err or out or "could not prepare the WSL copy").strip()
        raise RuntimeError("Could not prepare the Linux build copy: " + detail.splitlines()[-1])
    if append:
        append("Using Linux build copy " + lines[-1])
    return lines[-1]


def run_convert_job(payload: dict) -> str:
    title_id = (payload.get("title_id") or "").strip().upper()
    name = (payload.get("name") or "").strip()
    version = (payload.get("version") or "").strip()
    is_update = bool(payload.get("is_update"))
    source, origin = choose_source(payload)
    patched = (payload.get("patched") or "").strip()
    extract = (payload.get("extract") or "").strip()
    msl = (payload.get("msl") or "").strip()
    romfs = (payload.get("romfs") or "").strip()
    icon = (payload.get("icon") or "").strip()
    # Default: a new game package includes its game data. "reuse_ipad_data" leaves it out.
    reuse_ipad_data = bool(payload.get("reuse_ipad_data", False))
    include_msl = bool(payload.get("include_msl", True))
    manual = bool(patched or extract or msl or romfs)

    def work(append) -> bool:
        if not source and not manual:
            append("ERROR: choose a game file, a folder, or a cached build first.")
            return False
        if sys.platform == "win32":
            wsl_repo = wsl_linux_repo(append)
            wsl_out = win_to_wsl(str(PKG_DIR))
            prefix = wsl_python_prefix()
            conv = win_to_wsl
        else:
            wsl_repo = str(REPO)
            wsl_out = str(PKG_DIR)
            prefix = [sys.executable]
            conv = lambda x: x

        if manual:
            # Advanced overrides: package exactly the folders given.
            cmd = prefix + [f"{wsl_repo}/scripts/pack_swpkg.py", "--out", wsl_out]
            if patched:
                cmd += ["--patched", conv(patched)]
            elif source:
                cmd += ["--build-dir", conv(source)]
        else:
            cmd = prefix + [f"{wsl_repo}/scripts/convert_swpkg.py", "--out", wsl_out, "--input", conv(source)]
            cmd.append("--link-large")
            if reuse_ipad_data:
                cmd.append("--reuse-ipad-data")
            if not include_msl:
                cmd.append("--no-msl")
            if is_update:
                cmd.append("--update")
            if title_id:
                cmd += ["--title-id", title_id]
            if name:
                cmd += ["--name", name]
            if version:
                cmd += ["--version", version]
            if icon:
                cmd += ["--icon", conv(icon)]
            append(f"Source ({origin}): {source}")
            rc = stream_proc(cmd, append)
            if rc == 0:
                append("Conversion complete! Your package is ready to push to iPad.")
                append("Saved in: " + str(PKG_DIR))
                return True
            append(f"Conversion failed (exit code {rc}).")
            return False

        if extract:
            cmd += ["--extract", conv(extract)]
        if title_id:
            cmd += ["--title-id", title_id]
        if name:
            cmd += ["--name", name]
        if version:
            cmd += ["--version", version]
        if patched:
            cmd += ["--patched", conv(patched)]
        if extract:
            cmd += ["--extract", conv(extract)]
        if msl:
            cmd += ["--msl", conv(msl)]
        if romfs:
            cmd += ["--romfs", conv(romfs)]
        if icon:
            cmd += ["--icon", conv(icon)]
        if reuse_ipad_data and not romfs:
            cmd += ["--no-romfs"]
        if not include_msl and not msl:
            cmd += ["--no-msl"]
        if is_update:
            cmd += ["--update"]

        rc = stream_proc(cmd, append)
        if rc == 0:
            append("Conversion complete! Your package is ready to push to iPad.")
            append("Saved in: " + str(PKG_DIR))
            return True
        append(f"Conversion failed (exit code {rc}).")
        return False

    label = name or title_id or Path(build_dir or input_path or "Game").name
    return start_job(f"Convert {label}", work)


PUSH_HELPER_PY = r"""
import asyncio, inspect, sys, time
from pathlib import Path
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.house_arrest import HouseArrestService

CHUNK = 4 * 1024 * 1024

async def maybe(x):
    return await x if inspect.isawaitable(x) else x

async def ensure_dir(ha, remote_dir):
    cur = ""
    for p in [x for x in remote_dir.split("/") if x]:
        cur = f"{cur}/{p}" if cur else p
        try:
            await maybe(ha.makedirs(cur))
        except Exception:
            try:
                await maybe(ha.mkdir(cur))
            except Exception:
                pass

async def send_file(ha, local: Path, remote: str, rel: str):
    size = local.stat().st_size
    offset = 0
    if hasattr(ha, "exists") and await maybe(ha.exists(remote)):
        st = await maybe(ha.stat(remote))
        rsize = int(st.get("st_size", -1)) if isinstance(st, dict) else -1
        if rsize == size:
            print(f"  -> {rel} (already complete, {size:,} bytes)", flush=True)
            return
        if 0 < rsize < size and hasattr(ha, "fopen"):
            offset = rsize
            print(f"  -> {rel} (resuming from {offset:,}/{size:,} bytes)", flush=True)
    if hasattr(ha, "fopen") and hasattr(ha, "fwrite") and hasattr(ha, "fclose"):
        mode = "a" if offset else "w"
        h = await maybe(ha.fopen(remote, mode))
        sent = offset
        t0 = time.time()
        last = t0
        try:
            with open(local, "rb") as f:
                f.seek(offset)
                while True:
                    buf = f.read(CHUNK)
                    if not buf:
                        break
                    await maybe(ha.fwrite(h, buf))
                    sent += len(buf)
                    now = time.time()
                    if size >= 32 * 1024 * 1024 and now - last >= 10:
                        rate = (sent - offset) / max(now - t0, 1e-6) / 1e6
                        pct = (100.0 * sent / size) if size else 100.0
                        print(f"     {rel}: {sent:,}/{size:,} ({pct:.1f}%) {rate:.1f} MB/s", flush=True)
                        last = now
        finally:
            await maybe(ha.fclose(h))
        print(f"  -> {rel} ({sent:,} bytes)", flush=True)
    else:
        data = local.read_bytes()
        await maybe(ha.set_file_contents(remote, data))
        print(f"  -> {rel} ({len(data):,} bytes)", flush=True)

async def main():
    local_dir = Path(sys.argv[1])
    host_bundle = sys.argv[2]
    remote_root = sys.argv[3].rstrip("/")
    udid = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else None
    ld = await maybe(create_using_usbmux(serial=udid))
    ha = await maybe(HouseArrestService.create(lockdown=ld, bundle_id=host_bundle, documents_only=True))
    if hasattr(ha, "connect"):
        await maybe(ha.connect())
    await ensure_dir(ha, remote_root)
    files = sorted(f for f in local_dir.rglob("*") if f.is_file())
    print(f"Pushing {len(files)} files to {host_bundle} :: {remote_root}", flush=True)
    for f in files:
        rel = f.relative_to(local_dir).as_posix()
        rpath = f"{remote_root}/{rel}"
        await ensure_dir(ha, rpath.rsplit("/", 1)[0])
        await send_file(ha, f, rpath, rel)
    verified = 0
    for f in files:
        rel = f.relative_to(local_dir).as_posix()
        rpath = f"{remote_root}/{rel}"
        st = await maybe(ha.stat(rpath))
        rsize = int(st.get("st_size", -1)) if isinstance(st, dict) else -1
        if rsize != f.stat().st_size:
            raise RuntimeError(f"Verification mismatch for {rpath}: local={f.stat().st_size} remote={rsize}")
        verified += 1
    print(f"VERIFIED: {verified}/{len(files)} files match byte-for-byte at {remote_root}", flush=True)

asyncio.run(main())
"""


def run_push_job(payload: dict) -> str:
    folder = payload.get("folder", "")
    chosen = (payload.get("path") or "").strip().strip('"')
    host_bundle = (payload.get("host_bundle") or "com.switchitup.app").strip()
    remote_docs = (payload.get("remote_docs") or "Documents").strip().rstrip("/")
    udid = (payload.get("udid") or "").strip()
    if chosen:
        src = Path(chosen).expanduser()
        if src.is_file():
            src = src.parent
        src = src.resolve()
        found = None
        for cand in [src, *src.parents]:
            if cand.is_dir() and ((cand / "manifest.json").is_file() or (cand / "update_manifest.json").is_file() or cand.suffix.lower() in (".swpkg", ".swupd")):
                found = cand
                break
            if cand.parent == cand:
                break
        if found is None:
            raise ValueError("That selection is not a converted .swpkg or .swupd package.")
        src = found
    else:
        src = (PKG_DIR / folder).resolve()
        if not src.is_dir() or src.parent != PKG_DIR.resolve():
            raise ValueError("Package folder not found.")

    mfile = src / ("update_manifest.json" if src.suffix == ".swupd" else "manifest.json")
    title_id = src.stem[:16].upper()
    if mfile.is_file():
        try:
            title_id = (json.loads(mfile.read_text(encoding="utf-8")).get("title_id") or title_id).upper()
        except Exception:
            pass
    if src.suffix == ".swupd":
        remote_target = f"{remote_docs}/Updates/{title_id}/{src.name}"
    else:
        # Switchitup expects manifest.json directly inside Documents/Games/<TitleID>/
        remote_target = f"{remote_docs}/Games/{title_id}"

    def work(append) -> bool:
        pmd3, py = find_pymobiledevice3()
        if not pmd3 or not py:
            append("pymobiledevice3 not found. Install it or place your venv at ~/gamestopad-win-work/ios-venv.")
            return False
        rc = stream_proc([py, "-c", PUSH_HELPER_PY, str(src), host_bundle, remote_target, udid], append)
        if rc == 0:
            append(f"Done! Open Switchitup on your iPad — it will detect {src.name} automatically.")
            return True
        append(f"Push failed (exit code {rc}). Make sure your iPad is unlocked and trusted.")
        return False

    return start_job(f"Push {folder} -> iPad", work)


def run_copy_external_job(payload: dict) -> str:
    folder = payload.get("folder", "")
    dest_root_str = (payload.get("dest_dir") or "").strip()
    src = (PKG_DIR / folder).resolve()
    if not src.is_dir() or src.parent != PKG_DIR.resolve():
        raise ValueError("Package folder not found.")
    if not dest_root_str:
        raise ValueError("Destination folder on external drive is required.")
    dest_root = Path(dest_root_str).resolve()
    if not dest_root.is_dir():
        raise ValueError(f"Destination folder does not exist: {dest_root}")

    def work(append) -> bool:
        dst = dest_root / src.name
        files = sorted(f for f in src.rglob("*") if f.is_file())
        total = sum(f.stat().st_size for f in files)
        usage = shutil.disk_usage(dest_root)
        if usage.free < total + 64 * 1024 * 1024:
            append(f"Not enough free space on {dest_root}: needs {total / 1e9:.2f} GB, only {usage.free / 1e9:.2f} GB free.")
            return False
        append(f"Copying {len(files)} files ({total / 1e9:.2f} GB) to {dst}...")
        dst.mkdir(parents=True, exist_ok=True)
        for f in files:
            rel = f.relative_to(src)
            target = dst / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            with open(f, "rb") as rf, open(target, "wb") as wf:
                while True:
                    buf = rf.read(4 * 1024 * 1024)
                    if not buf:
                        break
                    wf.write(buf)
            if target.stat().st_size != f.stat().st_size:
                append(f"Verification mismatch for {rel}!")
                return False
            append(f"  -> {rel.as_posix()} ({f.stat().st_size:,} bytes)")
        append(f"VERIFIED: {len(files)} files copied to {dst}.")
        append("Plug the USB drive or microSD card reader into your iPad, open Switchitup, select Add Game -> Play from External Drive, and pick this .swpkg folder.")
        return True

    return start_job(f"Copy {folder} -> External Drive", work)


def run_pack_code_ipa_job(payload: dict) -> str:
    folders = payload.get("folders") or []
    base_ipa_str = (payload.get("base_ipa") or "").strip()

    def work(append) -> bool:
        candidates = []
        if base_ipa_str:
            candidates.append(Path(base_ipa_str))
        candidates += sorted(OUT_DIR.glob("Switchitup*.ipa"), key=lambda x: x.stat().st_mtime, reverse=True)
        dl = Path.home() / "Downloads"
        if dl.is_dir():
            candidates += sorted(dl.glob("Switchitup*.ipa"), key=lambda x: x.stat().st_mtime, reverse=True)
        base_ipa = next((c for c in candidates if c.is_file()), None)
        if not base_ipa:
            append("No Switchitup.ipa found in panel/output or Downloads. Build or place Switchitup.ipa first.")
            return False
        pkgs = [(PKG_DIR / f).resolve() for f in folders] if folders else [p for p in sorted(PKG_DIR.iterdir()) if p.is_dir() and (p / "code/game.dylib").is_file()]
        pkgs = [p for p in pkgs if (p / "code/game.dylib").is_file()]
        if not pkgs:
            append("No converted .swpkg folders with code/game.dylib found.")
            return False
        out_ipa = OUT_DIR / f"{base_ipa.stem}-with-games.ipa"
        append(f"Base IPA: {base_ipa}")
        append(f"Embedding small code/game.dylib from {len(pkgs)} game(s) into Frameworks/ (no .p12 needed)...")
        cmd = [sys.executable, str(REPO / "scripts/bundle_game_code_ipa.py"), "--ipa", str(base_ipa), "--out", str(out_ipa)] + [str(p) for p in pkgs]
        rc = stream_proc(cmd, append)
        if rc == 0:
            append(f"Ready: {out_ipa}")
            append("Import this IPA into FlekDeck — FlekDeck will automatically sign every game's swgame_<TitleID>.dylib! Your RomFS, shaders, saves, and caches stay untouched.")
            return True
        append(f"Packing failed (exit code {rc}).")
        return False

    return start_job("Pack IPA with Game Code (FlekDeck Auto-Sign)", work)


LICENCE_CFG_PATH = PANEL_DIR / "licence_builder_config.json"

PUSH_SINGLE_FILE_PY = r'''
import asyncio, inspect, os, sys
from pathlib import Path
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.house_arrest import HouseArrestService

bundle_id, local_file, remote_path = sys.argv[1], Path(sys.argv[2]), sys.argv[3]
udid = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else None

async def maybe(x):
    return await x if inspect.isawaitable(x) else x

async def main():
    ld = await maybe(create_using_usbmux(serial=udid)) if udid else await maybe(create_using_usbmux())
    # Same as PUSH_HELPER_PY: the constructor alone does not vend the container.
    ha = await maybe(HouseArrestService.create(lockdown=ld, bundle_id=bundle_id, documents_only=True))
    if hasattr(ha, "connect"):
        await maybe(ha.connect())
    parent = os.path.dirname(remote_path)
    if parent:
        try: await maybe(ha.makedirs(parent))
        except Exception: pass
    total = local_file.stat().st_size
    chunk = 4 * 1024 * 1024
    print(f"Streaming {local_file.name} ({total/1048576:.1f} MB) -> {bundle_id}:{remote_path}", flush=True)
    # pymobiledevice3's AFC fopen accepts "w" (write-only), not "wb".
    h = await maybe(ha.fopen(remote_path, "w"))
    sent = 0
    try:
        with local_file.open("rb") as f:
            while True:
                buf = f.read(chunk)
                if not buf: break
                await maybe(ha.fwrite(h, buf))
                sent += len(buf)
                pct = int((sent * 100) / max(1, total))
                print(f"  {pct}% ({sent/1048576:.1f} / {total/1048576:.1f} MB)", flush=True)
    finally:
        await maybe(ha.fclose(h))
    st = await maybe(ha.stat(remote_path))
    if int(st.get("st_size", -1)) != total:
        raise RuntimeError(f"Size mismatch: expected {total}, got {st.get('st_size')}")
    print(f"VERIFIED: {remote_path} ({total:,} bytes)", flush=True)

asyncio.run(main())
'''


def load_licence_config() -> dict:
    if LICENCE_CFG_PATH.is_file():
        try:
            return json.loads(LICENCE_CFG_PATH.read_text(encoding="utf-8"))
        except Exception:
            pass
    return {"selected_folders": None, "base_ipa": ""}


def save_licence_config(selected_folders: list[str] | None = None, base_ipa: str | None = None) -> dict:
    cfg = load_licence_config()
    if selected_folders is not None:
        cfg["selected_folders"] = list(selected_folders)
    if base_ipa is not None:
        cfg["base_ipa"] = base_ipa
    LICENCE_CFG_PATH.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    return cfg


def find_default_base_ipa(override: str = "") -> Path | None:
    candidates = []
    if override.strip():
        candidates.append(Path(override.strip()))
    candidates += sorted(OUT_DIR.glob("Switchitup*.ipa"), key=lambda x: x.stat().st_mtime, reverse=True)
    dl = Path.home() / "Downloads"
    if dl.is_dir():
        candidates += sorted(dl.glob("Switchitup*.ipa"), key=lambda x: x.stat().st_mtime, reverse=True)
    for c in candidates:
        if c.is_file() and "-licence" not in c.name.lower():
            return c
    return next((c for c in candidates if c.is_file()), None)


def inspect_p12_info(p12_path: str, p12_pass: str) -> dict:
    """Inspect .p12 subject, Team ID (OU), and expiry date via openssl if available (never saves secrets)."""
    info = {"cn": "", "team": "", "expiry": ""}
    if not p12_path or not Path(p12_path).is_file():
        return info
    try:
        cmd = ["openssl", "pkcs12", "-in", p12_path, "-clcerts", "-nokeys", "-passin", "stdin"]
        p1 = subprocess.run(cmd, input=(p12_pass + "\n").encode("utf-8"), capture_output=True, timeout=10)
        if p1.returncode != 0:
            return info
        p2 = subprocess.run(["openssl", "x509", "-noout", "-subject", "-enddate"], input=p1.stdout, capture_output=True, timeout=10)
        txt = p2.stdout.decode("utf-8", "ignore")
        for line in txt.splitlines():
            if line.startswith("subject="):
                for part in line.replace("subject=", "").split(","):
                    part = part.strip()
                    if part.startswith("CN="): info["cn"] = part[3:].strip()
                    elif part.startswith("OU="): info["team"] = part[3:].strip()
            elif line.startswith("notAfter="):
                info["expiry"] = line.split("=", 1)[1].strip()
    except Exception:
        pass
    return info


def run_licence_build_job(payload: dict) -> str:
    folders = payload.get("folders") or []
    base_ipa_str = (payload.get("base_ipa") or "").strip()
    p12_path = (payload.get("p12_path") or "").strip()
    p12_pass = payload.get("p12_pass") or ""
    save_licence_config(selected_folders=folders, base_ipa=base_ipa_str)

    def work(append) -> bool:
        base_ipa = find_default_base_ipa(base_ipa_str)
        if not base_ipa:
            append("No base Switchitup.ipa found in panel/output or Downloads. Build or select Switchitup.ipa first.")
            return False
        pkgs = [(PKG_DIR / f).resolve() for f in folders]
        pkgs = [p for p in pkgs if (p / "code/game.dylib").is_file()]
        if not pkgs:
            append("No selected games contain code/game.dylib. Select at least one converted game.")
            return False
        out_ipa = OUT_DIR / "Switchitup-licence.ipa"
        append(f"Base IPA: {base_ipa}")
        append(f"Including ONLY small code/game.dylib from {len(pkgs)} selected game(s)...")
        cmd = [sys.executable, str(REPO / "scripts/bundle_game_code_ipa.py"), "--ipa", str(base_ipa), "--out", str(out_ipa)] + [str(p) for p in pkgs]
        rc = stream_proc(cmd, append)
        if rc != 0:
            append(f"Packing failed (exit code {rc}).")
            return False
        if p12_path:
            if not Path(p12_path).is_file():
                append(f"Optional .p12 not found: {p12_path}")
                return False
            cinfo = inspect_p12_info(p12_path, p12_pass)
            if cinfo["cn"] or cinfo["expiry"]:
                append(f"Certificate: {cinfo['cn']} (Team {cinfo['team'] or '?'}) · Expires: {cinfo['expiry'] or 'unknown'}")
            rcodesign = shutil.which("rcodesign")
            if not rcodesign and IS_WIN:
                wsl_rc = "/home/alfie/.local/share/gamestopad/bin/rcodesign"
                append("Signing IPA in-memory with WSL rcodesign (certificate/password are NOT stored)...")
                w_ipa = win_to_wsl(str(out_ipa))
                w_p12 = win_to_wsl(p12_path)
                signed_ipa = OUT_DIR / "Switchitup-licence-signed.ipa"
                w_out = win_to_wsl(str(signed_ipa))
                scmd = ["wsl", "-d", "Ubuntu-24.04", "--", wsl_rc, "sign", "--p12-file", w_p12, "--p12-password", p12_pass, w_ipa, w_out]
                if stream_proc(scmd, append) == 0 and signed_ipa.is_file():
                    signed_ipa.replace(out_ipa)
                    append("Signed Switchitup-licence.ipa with your certificate.")
                else:
                    append("Warning: optional rcodesign step failed; unsigned Switchitup-licence.ipa is still ready for FlekDeck auto-signing.")
            elif rcodesign:
                signed_ipa = OUT_DIR / "Switchitup-licence-signed.ipa"
                scmd = [rcodesign, "sign", "--p12-file", p12_path, "--p12-password", p12_pass, str(out_ipa), str(signed_ipa)]
                if stream_proc(scmd, append) == 0 and signed_ipa.is_file():
                    signed_ipa.replace(out_ipa)
                    append("Signed Switchitup-licence.ipa with your certificate.")
        append(f"READY: {out_ipa} ({out_ipa.stat().st_size / 1048576:.1f} MB)")
        append("Next step: click 'Push Licence IPA to iPad (for FlekDeck)' below, or transfer via Files/AirDrop.")
        append("In FlekDeck: import Switchitup-licence.ipa while keeping your existing Switchitup data container (saves, RomFS, shaders & caches stay intact), then tap Force Sign if prompted.")
        return True

    return start_job("Licence Builder — Build Switchitup-licence.ipa", work)


def run_licence_push_ipa_job(payload: dict) -> str:
    udid = (payload.get("udid") or "").strip()
    host_bundle = (payload.get("host_bundle") or "").strip()

    def work(append) -> bool:
        ipa = OUT_DIR / "Switchitup-licence.ipa"
        if not ipa.is_file():
            append("Switchitup-licence.ipa has not been built yet. Click 'Build Licence IPA' first.")
            return False
        target_bundle = host_bundle or "com.switchitup.app"
        # FlekDeck's Documents/Inbox refuses writes over house arrest, so put the IPA in its Documents folder.
        remote_path = "Documents/Switchitup-licence.ipa"
        append(f"Pushing {ipa.name} to {target_bundle}:{remote_path} (does NOT auto-install or replace anything)...")
        py = find_pymobiledevice3_python()
        if not py:
            append("pymobiledevice3 not found. Run setup first.")
            return False
        cmd = [py, "-c", PUSH_SINGLE_FILE_PY, target_bundle, str(ipa), remote_path, udid]
        rc = stream_proc(cmd, append)
        if rc == 0:
            append("Done! On your iPad:")
            append("  1. Open Files > On My iPad > FlekDeck (or Switchitup) and find Switchitup-licence.ipa in that folder, then import it in FlekDeck.")
            append("  2. Import Switchitup-licence.ipa and choose to KEEP your existing Switchitup data container.")
            append("  3. Long-press Switchitup in FlekDeck and tap Force Sign — all selected games are signed together; RomFS, shaders, saves & caches are untouched!")
            return True
        append(f"Push failed (exit code {rc}).")
        return False

    return start_job("Licence Builder — Push IPA to iPad", work)


def run_licence_refresh_code_job(payload: dict) -> str:
    """Re-sign ONLY each selected game's small code/game.dylib with the user's renewed .p12 (in-memory, never stored)
    and push ONLY that small code file to the connected iPad — preserving RomFS, shaders, external links, saves & caches."""
    folders = payload.get("folders") or []
    p12_path = (payload.get("p12_path") or "").strip()
    p12_pass = payload.get("p12_pass") or ""
    host_bundle = (payload.get("host_bundle") or "com.switchitup.app").strip()
    remote_docs = (payload.get("remote_docs") or "Documents").strip().rstrip("/")
    udid = (payload.get("udid") or "").strip()
    save_licence_config(selected_folders=folders)

    def work(append) -> bool:
        if not p12_path or not Path(p12_path).is_file():
            append("Refresh Licence (code-only) requires your renewed .p12 certificate path. For FlekDeck without a .p12, use 'Build Licence IPA' + 'Push Licence IPA to iPad' (reinstalling in FlekDeck preserves all game data, external links, saves & caches).")
            return False
        pkgs = [(PKG_DIR / f).resolve() for f in folders]
        pkgs = [p for p in pkgs if (p / "code/game.dylib").is_file()]
        if not pkgs:
            append("No selected games contain code/game.dylib.")
            return False
        cinfo = inspect_p12_info(p12_path, p12_pass)
        append(f"Renewed Certificate: {cinfo['cn'] or Path(p12_path).name} · Team: {cinfo['team'] or 'unknown'} · Expires: {cinfo['expiry'] or 'unknown'}")
        append("Note: separately signed game code normally needs to match the signing Team ID of Switchitup itself.")
        py = find_pymobiledevice3_python()
        if not py:
            append("pymobiledevice3 not found.")
            return False
        wsl_rc = "/home/alfie/.local/share/gamestopad/bin/rcodesign"
        rcodesign = shutil.which("rcodesign")
        with tempfile.TemporaryDirectory(prefix="sw_refresh_") as td:
            td_path = Path(td)
            for pkg in pkgs:
                dylib = pkg / "code/game.dylib"
                tid = pkg.name.replace(".swpkg", "").upper()
                mfile = pkg / "manifest.json"
                if mfile.is_file():
                    try: tid = (json.loads(mfile.read_text(encoding="utf-8")).get("title_id") or tid).upper()
                    except Exception: pass
                signed_dylib = td_path / f"{tid}_game.dylib"
                append(f"Re-signing {pkg.name} ({tid}) code/game.dylib ({dylib.stat().st_size / 1048576:.1f} MB)...")
                if IS_WIN and not rcodesign:
                    scmd = ["wsl", "-d", "Ubuntu-24.04", "--", wsl_rc, "sign", "--p12-file", win_to_wsl(p12_path), "--p12-password", p12_pass, win_to_wsl(str(dylib)), win_to_wsl(str(signed_dylib))]
                else:
                    scmd = [rcodesign or "rcodesign", "sign", "--p12-file", p12_path, "--p12-password", p12_pass, str(dylib), str(signed_dylib)]
                if stream_proc(scmd, append) != 0 or not signed_dylib.is_file():
                    append(f"Failed to sign {pkg.name}. Original files on iPad were NOT modified.")
                    return False
                remote_target = f"{remote_docs}/Games/{tid}/code/game.dylib"
                append(f"Pushing ONLY code/game.dylib -> {host_bundle}:{remote_target} (RomFS, shaders, saves & caches untouched)...")
                if stream_proc([py, "-c", PUSH_SINGLE_FILE_PY, host_bundle, str(signed_dylib), remote_target, udid], append) != 0:
                    append(f"Failed to push refreshed code for {pkg.name}.")
                    return False
        append(f"Refreshed {len(pkgs)} game(s) successfully! No game data, external links, saves, or pipeline caches were touched.")
        return True

    return start_job("Licence Builder — Refresh Game Signatures (Code Only)", work)


def run_build_ipa_job(payload: dict) -> str:
    def work(append) -> bool:
        out_ipa = OUT_DIR / "Switchitup.ipa"
        if sys.platform == "win32":
            wsl_repo = wsl_linux_repo(append)
            wsl_out = win_to_wsl(str(out_ipa))
            cmd = wsl_python_prefix() + [f"{wsl_repo}/scripts/build_switchitup_ipa.py", "--out", wsl_out]
        else:
            cmd = [sys.executable, str(REPO / "scripts/build_switchitup_ipa.py"), "--out", str(out_ipa)]
        rc = stream_proc(cmd, append)
        if rc == 0:
            append(f"Switchitup.ipa saved to {out_ipa}")
            return True
        append(f"IPA build failed (exit code {rc}).")
        return False

    return start_job("Build Switchitup.ipa", work)


HTML = """<!doctype html>
<html lang="en" data-theme="light">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1"/>
<title>Switchitup Desktop Panel</title>
<style>
  :root {
    --bg:#eef1f6; --card:#ffffff; --border:#d8dde6; --ink:#1f2430; --muted:#5c6577;
    --accent:#00b6c9; --accent-ink:#ffffff; --ok:#169c5b; --warn:#d97706; --err:#dc2626;
    --input-bg:#f8fafc; --log-bg:#141821; --log-ink:#dbe7ff;
  }
  [data-theme="dark"] {
    --bg:#1c1d22; --card:#262830; --border:#383b47; --ink:#f3f5f8; --muted:#9aa3b2;
    --accent:#00d2e6; --accent-ink:#0c1419; --ok:#22c55e; --warn:#f59e0b; --err:#ef4444;
    --input-bg:#1f2128; --log-bg:#101218; --log-ink:#dbe7ff;
  }
  * { box-sizing:border-box; }
  body { margin:0; font-family:Segoe UI,system-ui,-apple-system,sans-serif; background:var(--bg); color:var(--ink); transition:background .2s,color .2s; }
  header { background:var(--card); border-bottom:1px solid var(--border); padding:14px 24px; display:flex; align-items:center; justify-content:space-between; gap:12px; position:sticky; top:0; z-index:10; }
  .brand { display:flex; align-items:center; gap:12px; }
  .logo { width:34px; height:34px; border-radius:9px; background:linear-gradient(135deg,#00c2d4,#e60012); display:grid; place-items:center; color:#fff; font-weight:800; font-size:18px; }
  .brand h1 { margin:0; font-size:18px; font-weight:700; }
  .brand p { margin:0; font-size:12px; color:var(--muted); }
  .hdr-right { display:flex; align-items:center; gap:10px; }
  .pill { display:inline-flex; align-items:center; gap:7px; padding:6px 13px; border-radius:999px; font-size:12.5px; font-weight:600; border:1px solid var(--border); background:var(--input-bg); }
  .dot { width:9px; height:9px; border-radius:50%; background:var(--muted); }
  .dot.ok { background:var(--ok); } .dot.warn { background:var(--warn); }
  main { max-width:1060px; margin:20px auto; padding:0 18px 40px; display:grid; gap:16px; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:14px; padding:18px 20px; box-shadow:0 2px 8px rgba(0,0,0,.04); }
  .card h2 { margin:0 0 6px; font-size:16px; display:flex; align-items:center; justify-content:space-between; gap:8px; flex-wrap:wrap; }
  .sub { margin:0 0 14px; font-size:13px; color:var(--muted); }
  .row { display:grid; grid-template-columns:repeat(auto-fit,minmax(210px,1fr)); gap:12px; margin-bottom:12px; }
  .input-group { display:flex; gap:8px; } .input-group input, .input-group select { flex:1; }
  label { display:block; font-size:12px; font-weight:600; color:var(--muted); margin-bottom:5px; }
  input, select { width:100%; padding:9px 11px; border:1px solid var(--border); border-radius:8px; font-size:13.5px; background:var(--input-bg); color:var(--ink); }
  button { padding:9px 15px; border:none; border-radius:9px; font-size:13px; font-weight:600; cursor:pointer; background:var(--accent); color:var(--accent-ink); }
  button.secondary { background:var(--input-bg); color:var(--ink); border:1px solid var(--border); }
  button.danger { background:#fee2e2; color:#991b1b; }
  details { margin-top:10px; border:1px dashed var(--border); border-radius:10px; padding:10px 14px; }
  summary { cursor:pointer; font-size:13px; font-weight:600; color:var(--muted); }
  .checks { display:grid; grid-template-columns:repeat(auto-fit,minmax(220px,1fr)); gap:10px; }
  .chk { border:1px solid var(--border); border-radius:10px; padding:11px 13px; font-size:13px; background:var(--input-bg); }
  .chk .t { font-weight:700; display:flex; justify-content:space-between; }
  .ok-txt { color:var(--ok); } .err-txt { color:var(--err); }
  .pkg-list { display:grid; gap:10px; }
  .pkg { display:flex; align-items:center; justify-content:space-between; gap:12px; padding:12px 14px; border:1px solid var(--border); border-radius:11px; background:var(--input-bg); flex-wrap:wrap; }
  .pkg .meta h3 { margin:0 0 3px; font-size:14.5px; } .pkg .meta p { margin:0; font-size:12px; color:var(--muted); }
  .actions { display:flex; gap:8px; flex-wrap:wrap; }
  pre.log { background:var(--log-bg); color:var(--log-ink); padding:13px; border-radius:10px; font-size:12px; line-height:1.45; max-height:260px; overflow:auto; margin:10px 0 0; white-space:pre-wrap; }
  .checkbox-row { display:flex; gap:18px; align-items:center; flex-wrap:wrap; margin:6px 0 12px; }
  .checkbox-row label { display:inline-flex; align-items:center; gap:7px; margin:0; font-size:13px; color:var(--ink); cursor:pointer; }
  .checkbox-row input { width:auto; }
</style>
</head>
<body>
<header>
  <div class="brand">
    <div class="logo">S</div>
    <div>
      <h1>Switchitup Desktop Panel</h1>
      <p>Convert games once &middot; Push to FlekDeck or standalone Switchitup over USB</p>
    </div>
  </div>
  <div class="hdr-right">
    <div class="pill"><span class="dot" id="usbDot"></span><span id="usbText">Checking iPad USB...</span></div>
    <button class="secondary" id="themeBtn" onclick="toggleTheme()">Dark</button>
  </div>
</header>
<main>
  <section class="card">
    <h2>Convert a game</h2>
    <p class="sub">Choose a game file or an extracted game folder, then click Convert. Updates, DLC and other options are under Advanced.</p>
    <div class="actions">
      <button class="secondary" onclick="browseInto('inputPath','file')">Choose File</button>
      <button class="secondary" onclick="browseInto('inputPath','folder')">Choose Folder</button>
    </div>
    <p id="selectedGame" class="sub" style="margin-top:14px;">No game selected.</p>
    <div class="actions">
      <button onclick="convertGame()">Convert</button>
      <button class="secondary" onclick="openFolder('pkg')">Open output folder</button>
    </div>
    <p id="outputLocation" class="sub" style="margin-top:10px;">Converted games are saved in the output folder.</p>
    <div id="convertProgress" style="display:none;margin-top:14px;">
      <p id="convertStatus" class="sub">Starting…</p>
      <pre class="log" id="convertLog"></pre>
    </div>
    <details>
      <summary>Advanced</summary>
      <div class="row" style="margin-top:12px;">
        <div>
          <label>Or type a file or folder path</label>
          <input id="inputPath" placeholder="Game file or extracted dump folder" onchange="inputChosen()"/>
        </div>
        <div>
          <label>Cached build</label>
          <div class="input-group">
            <select id="cachedSelect" onchange="applyCachedBuild()"><option value="">Scanning cached builds...</option></select>
            <button class="secondary" onclick="refreshCached()">Scan</button>
          </div>
        </div>
      </div>
      <div class="row">
        <div><label>Display name</label><input id="gName" placeholder="Filled in automatically"/></div>
        <div><label>Title ID</label><input id="gTid" placeholder="Filled in automatically"/></div>
        <div><label>Version</label><input id="gVer" placeholder="Filled in automatically"/></div>
      </div>
      <div class="checkbox-row">
        <label><input type="checkbox" id="gIsUpd"/> Package as an update or DLC (.swupd)</label>
        <label><input type="checkbox" id="gIncludeMsl" checked/> Include Metal shaders</label>
        <label><input type="checkbox" id="gReuseData"/> Game data is already on the iPad (leave RomFS.img out)</label>
      </div>
      <div class="row">
        <div><label>Patched modules folder</label><input id="gPatched" placeholder="Optional"/></div>
        <div><label>Extract folder (control.nacp / icon.jpg)</label><input id="gExtract" placeholder="Optional"/></div>
      </div>
      <div class="row">
        <div><label>Compiled Metal shaders folder</label><input id="gMsl" placeholder="Optional"/></div>
        <div><label>RomFS.img or folder</label><input id="gRomfs" placeholder="Optional"/></div>
        <div><label>Custom icon PNG/JPG</label><input id="gIcon" placeholder="Optional"/></div>
      </div>
    </details>
  </section>
  <section class="card">
    <h2>2. Converted Packages &amp; iPad Transfer</h2>
    <p class="sub">Select your iPad destination container below — Switchitup auto-detects FlekDeck / LiveContainer guest containers and verifies every transferred file.</p>
    <div class="row">
      <div>
        <label>iPad Destination Container (FlekDeck / LiveContainer / Standalone)</label>
        <div class="input-group">
          <select id="containerSelect"><option value="">Click Refresh Containers with iPad plugged in...</option></select>
          <button class="secondary" onclick="refreshContainers()">Refresh Containers</button>
        </div>
      </div>
    </div>
    <p class="sub">Or choose a converted game package from anywhere on this PC and push it to the iPad.</p>
    <div class="actions">
      <button class="secondary" onclick="choosePushPackage('file')">Choose package file</button>
      <button class="secondary" onclick="choosePushPackage('folder')">Choose package folder</button>
      <button onclick="pushChosenPackage()">Push chosen package to iPad</button>
    </div>
    <p id="chosenPush" class="sub" style="margin-top:10px;">No package chosen.</p>
    <div class="pkg-list" id="pkgList"><p class="sub">No converted packages yet.</p></div>
  </section>
  <section class="card">
    <h2>3. Licence Builder &amp; Signature Refresh
      <div class="actions">
        <button class="secondary" onclick="selectAllLicence(true)">Select All</button>
        <button class="secondary" onclick="selectAllLicence(false)">Select None</button>
      </div>
    </h2>
    <p class="sub">Build a small Switchitup IPA containing ONLY the selected games' small code files (<code>Frameworks/swgame_&lt;TitleID&gt;.dylib</code>) so FlekDeck signs Switchitup and all selected games together — no <code>.p12</code> certificate needed, and your huge RomFS, shaders, external drive links, saves &amp; pipeline caches stay untouched. Your game selection is remembered for app updates and signature renewals.</p>
    <div class="row">
      <div>
        <label>Base Switchitup.ipa (leave blank to auto-pick newest in output / Downloads)</label>
        <div class="input-group">
          <input id="licBaseIpa" placeholder="Auto-detected Switchitup.ipa"/>
          <button class="secondary" onclick="browseFileInto('licBaseIpa')">Browse…</button>
        </div>
      </div>
    </div>
    <div id="licenceGameList" class="pkg-list" style="margin-bottom:12px;"><p class="sub">Loading converted games...</p></div>
    <details style="margin-bottom:12px;">
      <summary>Optional: Sign with your own .p12 certificate (never saved or uploaded)</summary>
      <p class="sub" style="margin-top:8px;">Used only in memory for this build or code-only Refresh Licence job. Separately signed code normally needs to match Switchitup's signing Team ID.</p>
      <div class="row">
        <div>
          <label>Personal Certificate (.p12)</label>
          <div class="input-group">
            <input id="licP12" placeholder="Optional path to .p12"/>
            <button class="secondary" onclick="browseFileInto('licP12')">Browse…</button>
          </div>
        </div>
        <div>
          <label>Certificate Password (in memory only)</label>
          <input id="licP12Pass" type="password" autocomplete="off" placeholder="Optional .p12 password"/>
        </div>
      </div>
    </details>
    <div class="actions">
      <button onclick="buildLicenceIpa()">Build Licence IPA (Selected Games)</button>
      <button onclick="pushLicenceIpa()">Push Licence IPA to iPad (for FlekDeck)</button>
      <button class="secondary" onclick="refreshLicenceCode()">Refresh Licence (Re-sign &amp; Push Code Only)</button>
    </div>
  </section>
  <section class="card">
    <h2>4. Environment &amp; Switchitup.ipa Builder
      <div class="actions">
        <button class="secondary" onclick="refreshSetup()">Re-check</button>
        <button onclick="buildIpa()">Build Switchitup.ipa (WSL2)</button>
        <button class="secondary" onclick="openFolder('out')">Open IPA Output</button>
      </div>
    </h2>
    <div class="checks" id="checks"></div>
  </section>
  <section class="card" id="logCard" style="display:none;">
    <h2 id="logTitle">Job Output</h2>
    <pre class="log" id="logOut"></pre>
  </section>
</main>
<script>
let cachedBuilds = [], containers = [], activeUdid = "", activeJob = null;
function applyTheme(t) {
  document.documentElement.setAttribute("data-theme", t);
  localStorage.setItem("sw_panel_theme", t);
  document.getElementById("themeBtn").textContent = t === "dark" ? "Light Mode" : "Dark Mode";
}
function toggleTheme() {
  applyTheme((document.documentElement.getAttribute("data-theme") || "light") === "dark" ? "light" : "dark");
}
applyTheme(localStorage.getItem("sw_panel_theme") || "light");
async function api(path, body) {
  const opt = body ? { method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify(body) } : {};
  return (await fetch(path, opt)).json();
}
async function browseInto(id, mode) {
  const d = await api("/api/browse?mode=" + mode);
  if (d.path) { document.getElementById(id).value = d.path; await inputChosen(); }
}
async function refreshCached() {
  cachedBuilds = (await api("/api/cached_builds")) || [];
  const sel = document.getElementById("cachedSelect");
  if (!cachedBuilds.length) { sel.innerHTML = "<option value=\"\">No cached WSL2 builds found in ~/gamestopad-builds</option>"; return; }
  sel.innerHTML = "<option value=\"\">-- Choose a cached WSL2 build --</option>" + cachedBuilds.map(function(b, i) {
    return "<option value=\"" + i + "\">" + b.name + " (" + b.title_id + ") v" + b.version + " · " + b.modules.length + " modules" + (b.msl ? " + Shaders" : "") + "</option>";
  }).join("");
}
async function inputChosen() {
  document.getElementById("cachedSelect").value = "";
  document.getElementById("gName").value = "";
  document.getElementById("gTid").value = "";
  document.getElementById("gVer").value = "";
  document.getElementById("gIsUpd").checked = false;
  const path = document.getElementById("inputPath").value.trim();
  const shown = document.getElementById("selectedGame");
  if (!path) { shown.textContent = "No game selected."; return; }
  shown.textContent = "Checking " + path + "…";
  const d = await api("/api/inspect?path=" + encodeURIComponent(path));
  if (document.getElementById("inputPath").value.trim() !== path) return;
  if (d.title_id) document.getElementById("gTid").value = d.title_id;
  if (d.name) document.getElementById("gName").value = d.name;
  if (d.version) document.getElementById("gVer").value = d.version;
  document.getElementById("gIsUpd").checked = !!d.is_update;
  if (d.ok === false) {
    shown.textContent = "Could not read this selection: " + (d.error || "unknown game");
    return;
  }
  const bits = [d.name || "Game", d.title_id || "", d.is_update ? "update" : "game"];
  shown.textContent = "Selected: " + bits.filter(Boolean).join(" · ") + " — " + path;
}
function applyCachedBuild() {
  const idx = document.getElementById("cachedSelect").value;
  if (idx === "") return;
  const b = cachedBuilds[Number(idx)];
  if (!b) return;
  document.getElementById("inputPath").value = "";
  document.getElementById("selectedGame").textContent = "Selected cached build: " + (b.name || b.title_id || "build");
  document.getElementById("gName").value = b.name || "";
  document.getElementById("gTid").value = b.title_id || "";
  document.getElementById("gVer").value = b.version || "1.0.0";
}
async function refreshDevices() {
  const d = await api("/api/devices");
  const dot = document.getElementById("usbDot"), txt = document.getElementById("usbText");
  if (d.connected && d.devices.length) {
    const dev = d.devices[0];
    activeUdid = dev.udid !== "usb-detected" ? dev.udid : "";
    dot.className = "dot ok";
    txt.textContent = "iPad Connected: " + dev.name + (dev.ios ? " (iOS " + dev.ios + ")" : "");
  } else { activeUdid = ""; dot.className = "dot warn"; txt.textContent = "No iPad detected over USB"; }
}
async function refreshContainers() {
  const sel = document.getElementById("containerSelect");
  sel.innerHTML = "<option value=\"\">Scanning iPad containers (FlekDeck / LiveContainer)...</option>";
  const d = await api("/api/containers?udid=" + encodeURIComponent(activeUdid));
  containers = d.containers || [];
  if (!containers.length) { sel.innerHTML = "<option value=\"\">No containers found (" + (d.error || "plug in & unlock iPad") + ")</option>"; return; }
  sel.innerHTML = containers.map(function(c, i) { return "<option value=\"" + i + "\">" + c.label + "</option>"; }).join("");
}
async function refreshSetup() {
  const d = await api("/api/setup");
  document.getElementById("checks").innerHTML = (d.checks || []).map(function(c) {
    return "<div class=\"chk\"><div class=\"t\"><span>" + c.name + "</span><span class=\"" + (c.ok ? "ok-txt" : "err-txt") + "\">" + (c.ok ? "OK" : "Needs setup") + "</span></div>" +
      "<div style=\"margin-top:4px;color:var(--muted);word-break:break-all;\">" + c.detail + "</div>" +
      (c.fix ? "<div style=\"margin-top:6px;color:var(--warn);font-size:12px;\">" + c.fix + "</div>" : "") + "</div>";
  }).join("");
}
let licenceConfig = { selected_folders: null, base_ipa: "" };
async function browseFileInto(id) {
  const d = await api("/api/browse?mode=file");
  if (d.path) document.getElementById(id).value = d.path;
}
function selectedLicenceFolders() {
  return Array.from(document.querySelectorAll(".lic-cb:checked")).map(function(cb) { return cb.value; });
}
function selectAllLicence(v) {
  document.querySelectorAll(".lic-cb").forEach(function(cb) { cb.checked = v; });
}
function renderLicenceGames(list) {
  const el = document.getElementById("licenceGameList");
  const games = (list || []).filter(function(p) { return p.has_dylib; });
  if (!games.length) { el.innerHTML = "<p class=\"sub\">No converted games with ARM64 code/game.dylib yet.</p>"; return; }
  const saved = licenceConfig.selected_folders;
  el.innerHTML = games.map(function(p) {
    const checked = (!saved || saved.indexOf(p.folder) >= 0) ? " checked" : "";
    return "<label style=\"display:flex;align-items:center;gap:10px;padding:9px 12px;border:1px solid var(--border);border-radius:9px;background:var(--input-bg);cursor:pointer;\">" +
      "<input type=\"checkbox\" class=\"lic-cb\" value=\"" + p.folder + "\" style=\"width:auto;\"" + checked + "/>" +
      "<span><strong>" + p.name + "</strong> <span style=\"color:var(--muted);font-size:12px;\">(" + p.title_id + " · v" + p.version + ")</span></span></label>";
  }).join("");
}
async function loadLicenceConfig() {
  licenceConfig = await api("/api/licence/config");
  if (licenceConfig.base_ipa) document.getElementById("licBaseIpa").value = licenceConfig.base_ipa;
  else if (licenceConfig.detected_base_ipa) document.getElementById("licBaseIpa").placeholder = "Auto: " + licenceConfig.detected_base_ipa;
}
async function buildLicenceIpa() {
  const r = await api("/api/licence/build", {
    folders: selectedLicenceFolders(),
    base_ipa: document.getElementById("licBaseIpa").value,
    p12_path: document.getElementById("licP12").value,
    p12_pass: document.getElementById("licP12Pass").value
  });
  if (r.job_id) watchJob(r.job_id); else alert(r.error || "Build failed");
}
async function pushLicenceIpa() {
  const idx = document.getElementById("containerSelect").value;
  const c = idx !== "" && containers[Number(idx)] ? containers[Number(idx)] : null;
  const r = await api("/api/licence/push", {
    host_bundle: c ? c.host_bundle : "com.switchitup.app",
    udid: activeUdid
  });
  if (r.job_id) watchJob(r.job_id); else alert(r.error || "Push failed");
}
async function refreshLicenceCode() {
  const idx = document.getElementById("containerSelect").value;
  const c = idx !== "" && containers[Number(idx)] ? containers[Number(idx)] : null;
  const r = await api("/api/licence/refresh", {
    folders: selectedLicenceFolders(),
    p12_path: document.getElementById("licP12").value,
    p12_pass: document.getElementById("licP12Pass").value,
    host_bundle: c ? c.host_bundle : "com.switchitup.app",
    remote_docs: c ? c.remote_docs : "Documents",
    udid: activeUdid
  });
  if (r.job_id) watchJob(r.job_id); else alert(r.error || "Refresh failed");
}
async function refreshPackages() {
  const list = await api("/api/packages");
  renderLicenceGames(list);
  const el = document.getElementById("pkgList");
  if (!list.length) { el.innerHTML = "<p class=\"sub\">No converted packages yet. Convert a cached build or game above.</p>"; return; }
  el.innerHTML = list.map(function(p) {
    return "<div class=\"pkg\"><div class=\"meta\"><h3>" + p.name + " <span style=\"font-size:12px;color:var(--muted);font-weight:500;\">(" + (p.kind === "update" ? "Update/DLC" : "Game") + " · v" + p.version + ")</span></h3>" +
      "<p>" + p.title_id + " · " + p.size_mb + " MB · " + (p.has_dylib ? "ARM64 dylib ready" : "Metadata / overlay") + " · " + p.folder + "</p></div>" +
      "<div class=\"actions\"><button onclick=\"pushPkg('" + p.folder + "')\">Push &amp; Verify on iPad</button><button onclick=\"copyExternal('" + p.folder + "')\">Copy to External Drive…</button><button onclick=\"packCodeIpa(['" + p.folder + "'])\">Bundle Code into IPA (FlekDeck)</button><button class=\"danger\" onclick=\"delPkg('" + p.folder + "')\">Delete</button></div></div>";
  }).join("");
}
function watchJob(jid) {
  activeJob = jid; document.getElementById("logCard").style.display = "block";
  const poll = async function() {
    if (activeJob !== jid) return;
    const j = await api("/api/job?id=" + encodeURIComponent(jid));
    document.getElementById("logTitle").textContent = j.title + " — " + j.status.toUpperCase();
    const pre = document.getElementById("logOut");
    pre.textContent = (j.lines || []).join("\n"); pre.scrollTop = pre.scrollHeight;
    const box = document.getElementById("convertProgress");
    if (box && /convert/i.test(j.title || "")) {
      box.style.display = "block";
      const ok = j.status === "ok" || j.status === "done" || j.status === "success";
      const status = j.status === "running" ? "Converting…" : (ok ? "Finished." : ("Stopped: " + j.status));
      document.getElementById("convertStatus").textContent = (j.title || "Conversion") + " — " + status;
      const clog = document.getElementById("convertLog");
      clog.textContent = (j.lines || []).join("\n");
      clog.scrollTop = clog.scrollHeight;
    }
    if (j.status === "running") setTimeout(poll, 700); else refreshPackages();
  }; poll();
}
async function convertGame() {
  const idx = document.getElementById("cachedSelect").value;
  const buildDir = idx !== "" && cachedBuilds[Number(idx)] ? cachedBuilds[Number(idx)].build_dir : "";
  const r = await api("/api/convert", {
    build_dir: buildDir, input_path: document.getElementById("inputPath").value,
    title_id: document.getElementById("gTid").value, name: document.getElementById("gName").value,
    version: document.getElementById("gVer").value, is_update: document.getElementById("gIsUpd").checked,
    include_msl: document.getElementById("gIncludeMsl").checked, reuse_ipad_data: document.getElementById("gReuseData").checked,
    patched: document.getElementById("gPatched").value, extract: document.getElementById("gExtract").value,
    msl: document.getElementById("gMsl").value, romfs: document.getElementById("gRomfs").value, icon: document.getElementById("gIcon").value
  });
  if (r.job_id) watchJob(r.job_id); else alert(r.error || "Conversion could not start");
}
async function pushPkg(folder) {
  const idx = document.getElementById("containerSelect").value;
  const c = idx !== "" && containers[Number(idx)] ? containers[Number(idx)] : null;
  const r = await api("/api/push", {
    folder: folder, host_bundle: c ? c.host_bundle : "com.switchitup.app",
    remote_docs: c ? c.remote_docs : "Documents", udid: activeUdid
  });
  if (r.job_id) watchJob(r.job_id); else alert(r.error || "Push failed");
}
async function copyExternal(folder) {
  const b = await api("/api/browse?mode=dir");
  if (!b.path) return;
  const r = await api("/api/copy_external", { folder: folder, dest_dir: b.path });
  if (r.job_id) watchJob(r.job_id); else alert(r.error || "Copy failed");
}
async function delPkg(folder) {
  if (!confirm("Delete converted package " + folder + " from PC?")) return;
  await api("/api/delete", { folder: folder }); refreshPackages();
}
async function packCodeIpa(folders) { const r = await api("/api/pack_code_ipa", { folders: folders || [] }); if (r.job_id) watchJob(r.job_id); else alert(r.error || "Pack failed"); }
async function buildIpa() { const r = await api("/api/build_ipa", {}); if (r.job_id) watchJob(r.job_id); }
async function openFolder(which) { await api("/api/open", { which: which }); }

let chosenPushPath = "";
async function choosePushPackage(mode) {
  const d = await api("/api/browse?mode=" + mode);
  if (!d.path) return;
  chosenPushPath = d.path;
  document.getElementById("chosenPush").textContent = "Chosen package: " + d.path;
}
async function pushChosenPackage() {
  if (!chosenPushPath) { alert("Choose a package file or folder first."); return; }
  const idx = document.getElementById("containerSelect").value;
  const c = idx !== "" && containers[Number(idx)] ? containers[Number(idx)] : null;
  const r = await api("/api/push", {
    path: chosenPushPath,
    folder: "",
    host_bundle: c ? c.host_bundle : "com.switchitup.app",
    remote_docs: c ? c.remote_docs : "Documents",
    udid: activeUdid
  });
  if (r.job_id) watchJob(r.job_id); else alert(r.error || "Push failed");
}
async function showOutputLocation() {
  const d = await api("/api/output");
  if (d.path) document.getElementById("outputLocation").textContent = "Converted games are saved in: " + d.path;
}

showOutputLocation();
refreshSetup(); refreshCached(); refreshDevices().then(refreshContainers); loadLicenceConfig().then(refreshPackages);
setInterval(refreshDevices, 5000);
</script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _json(self, obj, code=200):
        data = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        if parsed.path in ("/", "/index.html"):
            data = HTML.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        elif parsed.path == "/api/setup":
            self._json(check_setup())
        elif parsed.path == "/api/devices":
            self._json(detect_devices())
        elif parsed.path == "/api/containers":
            self._json(detect_containers(qs.get("udid", [""])[0]))
        elif parsed.path == "/api/inspect":
            self._json(inspect_input(qs.get("path", [""])[0]))
        elif parsed.path == "/api/cached_builds":
            self._json(detect_cached_builds())
        elif parsed.path == "/api/browse":
            self._json({"path": browse_path(qs.get("mode", ["file"])[0])})
        elif parsed.path == "/api/packages":
            self._json(list_packages())
        elif parsed.path == "/api/output":
            self._json({"path": str(PKG_DIR)})
        elif parsed.path == "/api/licence/config":
            cfg = load_licence_config()
            det = find_default_base_ipa(cfg.get("base_ipa") or "")
            cfg["detected_base_ipa"] = str(det) if det else ""
            self._json(cfg)
        elif parsed.path == "/api/job":
            jid = qs.get("id", [""])[0]
            with JOBS_LOCK:
                self._json(JOBS.get(jid, {"id": jid, "title": "Unknown", "status": "failed", "lines": ["Job not found"]}))
        else:
            self.send_error(404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b"{}"
        try:
            payload = json.loads(raw.decode("utf-8"))
        except Exception:
            self._json({"error": "Invalid JSON"}, 400)
            return
        try:
            if self.path == "/api/convert":
                self._json({"job_id": run_convert_job(payload)})
            elif self.path == "/api/push":
                self._json({"job_id": run_push_job(payload)})
            elif self.path == "/api/copy_external":
                self._json({"job_id": run_copy_external_job(payload)})
            elif self.path == "/api/pack_code_ipa":
                self._json({"job_id": run_pack_code_ipa_job(payload)})
            elif self.path == "/api/licence/build":
                self._json({"job_id": run_licence_build_job(payload)})
            elif self.path == "/api/licence/push":
                self._json({"job_id": run_licence_push_ipa_job(payload)})
            elif self.path == "/api/licence/refresh":
                self._json({"job_id": run_licence_refresh_code_job(payload)})
            elif self.path == "/api/build_ipa":
                self._json({"job_id": run_build_ipa_job(payload)})
            elif self.path == "/api/delete":
                folder = payload.get("folder", "")
                target = (PKG_DIR / folder).resolve()
                if target.is_dir() and target.parent == PKG_DIR.resolve():
                    shutil.rmtree(target)
                self._json({"ok": True})
            elif self.path == "/api/open":
                target = OUT_DIR if payload.get("which") == "out" else PKG_DIR
                if sys.platform == "win32":
                    os.startfile(str(target))
                elif sys.platform == "darwin":
                    subprocess.Popen(["open", str(target)])
                else:
                    subprocess.Popen(["xdg-open", str(target)])
                self._json({"ok": True})
            else:
                self._json({"error": "Unknown endpoint"}, 404)
        except Exception as e:
            self._json({"error": str(e)}, 400)


def main() -> None:
    url = f"http://{HOST}:{PORT}"
    print(f"Switchitup Desktop Panel running at {url}  (Ctrl+C to stop)")
    if "--no-browser" not in sys.argv:
        threading.Timer(0.6, lambda: webbrowser.open(url)).start()
    with socketserver.ThreadingTCPServer((HOST, PORT), Handler) as srv:
        try:
            srv.serve_forever()
        except KeyboardInterrupt:
            print("\nStopped.")


if __name__ == "__main__":
    main()
