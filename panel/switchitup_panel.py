#!/usr/bin/env python3
"""Switchitup Desktop Panel — easy Windows companion tool (Python stdlib only).

Double-click panel.bat (or run: python3 panel/switchitup_panel.py) to open
http://127.0.0.1:8780 in your browser.
Features:
  - Setup & environment checks (WSL2, Linux host iOS toolchain, pymobiledevice3, Apple USB)
  - Live iPad/iPhone USB connection detection & status
  - Convert games into Switchitup .swpkg packages (and .swupd updates/DLC)
  - Manage converted packages & push directly to a connected iPad
  - Build universal Switchitup.ipa locally via WSL2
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
PKG_DIR = DATA_DIR / "packages"
OUT_DIR = DATA_DIR / "out"
PKG_DIR.mkdir(parents=True, exist_ok=True)
OUT_DIR.mkdir(parents=True, exist_ok=True)

HOST = "127.0.0.1"
PORT = int(os.environ.get("SWITCHITUP_PANEL_PORT", "8780"))

JOBS: dict[str, dict] = {}
JOBS_LOCK = threading.Lock()


def win_to_wsl(p: str) -> str:
    p = p.strip().strip('"')
    if not p:
        return ""
    if len(p) >= 2 and p[1] == ":":
        drive = p[0].lower()
        rest = p[2:].replace("\\", "/")
        return f"/mnt/{drive}{rest}"
    return p.replace("\\", "/")


def run_cmd(cmd: list[str], timeout: int = 12) -> tuple[int, str, str]:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except Exception as e:
        return -1, "", str(e)


def detect_devices() -> dict:
    """Detect connected iPad/iPhone over USB via pymobiledevice3, idevice_id, or Windows PnP."""
    devices = []
    # 1. Try pymobiledevice3 (most detailed)
    if shutil.which("pymobiledevice3"):
        rc, out, _ = run_cmd(["pymobiledevice3", "usbmux", "list", "--no-color"], timeout=8)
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
    # 2. Fallback: idevice_id
    if not devices and shutil.which("idevice_id"):
        rc, out, _ = run_cmd(["idevice_id", "-l"], timeout=5)
        if rc == 0 and out:
            for line in out.splitlines():
                udid = line.strip()
                if udid:
                    devices.append({"udid": udid, "name": "iPad / iPhone", "product": "", "ios": "", "connection": "USB"})
    # 3. Fallback on Windows: PnP Apple Mobile Device USB check
    if not devices and sys.platform == "win32":
        ps = "Get-PnpDevice -PresentOnly | Where-Object { $_.FriendlyName -match 'Apple Mobile Device|iPad|iPhone' } | Select-Object -ExpandProperty FriendlyName"
        rc, out, _ = run_cmd(["powershell", "-NoProfile", "-Command", ps], timeout=8)
        if rc == 0 and out:
            for line in out.splitlines():
                if line.strip():
                    devices.append({"udid": "usb-detected", "name": line.strip(), "product": "USB", "ios": "", "connection": "USB"})
    return {"connected": len(devices) > 0, "devices": devices}


def check_setup() -> dict:
    checks = []
    checks.append({
        "name": "Python 3",
        "ok": True,
        "detail": f"Python {sys.version.split()[0]}",
        "fix": "",
    })
    if sys.platform == "win32":
        rc, out, _ = run_cmd(["wsl", "-l", "-q"], timeout=8)
        distros = [d.replace("\x00", "").strip() for d in out.splitlines() if d.replace("\x00", "").strip()]
        ubuntu = next((d for d in distros if "ubuntu" in d.lower()), distros[0] if distros else "")
        checks.append({
            "name": "WSL2 Linux Distro",
            "ok": bool(ubuntu),
            "detail": f"Found: {ubuntu}" if ubuntu else "No WSL2 Ubuntu distro found",
            "fix": "Run in PowerShell: wsl --install -d Ubuntu-24.04",
        })
        if ubuntu:
            rc2, out2, _ = run_cmd(["wsl", "-d", ubuntu, "--", "bash", "-lc", "test -d ~/.local/share/gamestopad && echo READY || echo MISSING"], timeout=10)
            tc_ok = (rc2 == 0 and "READY" in out2)
            checks.append({
                "name": "iOS Cross-Compile Toolchain (WSL2)",
                "ok": tc_ok,
                "detail": "~/.local/share/gamestopad ready" if tc_ok else "Toolchain not installed yet",
                "fix": "Inside WSL2 Ubuntu: bash dm/tools/linux_host/setup.sh",
            })
    else:
        xc = shutil.which("xcodegen")
        checks.append({
            "name": "XcodeGen (macOS)",
            "ok": bool(xc),
            "detail": xc or "Not installed",
            "fix": "brew install xcodegen",
        })

    pmd = shutil.which("pymobiledevice3")
    checks.append({
        "name": "USB Transfer Tool (pymobiledevice3)",
        "ok": bool(pmd),
        "detail": pmd or "Not installed (optional; enables 1-click USB push to iPad)",
        "fix": "pip install pymobiledevice3",
    })
    return {"checks": checks, "platform": sys.platform}


def list_packages() -> list[dict]:
    items = []
    for p in sorted(PKG_DIR.iterdir()):
        if not p.is_dir():
            continue
        if p.suffix not in (".swpkg", ".swupd"):
            continue
        man_path = p / ("update_manifest.json" if p.suffix == ".swupd" else "manifest.json")
        meta = {}
        if man_path.is_file():
            try:
                meta = json.loads(man_path.read_text(encoding="utf-8"))
            except Exception:
                pass
        size_bytes = sum(f.stat().st_size for f in p.rglob("*") if f.is_file())
        items.append({
            "folder": p.name,
            "path": str(p),
            "kind": "update" if p.suffix == ".swupd" else "game",
            "title_id": meta.get("title_id", p.stem),
            "name": meta.get("name", p.stem),
            "version": meta.get("version", "1.0.0"),
            "has_dylib": (p / "code/game.dylib").is_file(),
            "has_icon": (p / "icon.png").is_file(),
            "size_mb": round(size_bytes / (1024 * 1024), 2),
        })
    return items


def start_job(title: str, fn) -> str:
    jid = f"job-{int(time.time() * 1000)}"
    with JOBS_LOCK:
        JOBS[jid] = {"id": jid, "title": title, "status": "running", "logs": [], "started": time.time(), "error": ""}

    def log(msg: str) -> None:
        with JOBS_LOCK:
            JOBS[jid]["logs"].append(msg)

    def runner() -> None:
        try:
            fn(log)
            with JOBS_LOCK:
                JOBS[jid]["status"] = "done"
        except Exception as e:
            with JOBS_LOCK:
                JOBS[jid]["status"] = "error"
                JOBS[jid]["error"] = str(e)
                JOBS[jid]["logs"].append(f"ERROR: {e}")

    threading.Thread(target=runner, daemon=True).start()
    return jid


def stream_proc(cmd: list[str], log, cwd: Path | None = None) -> None:
    log("$ " + " ".join(cmd))
    proc = subprocess.Popen(cmd, cwd=str(cwd) if cwd else None, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    assert proc.stdout is not None
    for line in proc.stdout:
        log(line.rstrip())
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"Command failed with exit code {rc}")


def run_convert_job(payload: dict) -> str:
    title_id = payload.get("title_id", "").strip().upper()
    name = payload.get("name", "Switch Game").strip()
    publisher = payload.get("publisher", "Nintendo").strip()
    version = payload.get("version", "1.0.0").strip()
    patched = payload.get("patched", "").strip()
    extract = payload.get("extract", "").strip()
    msl = payload.get("msl", "").strip()
    romfs = payload.get("romfs", "").strip()
    dlc = payload.get("dlc", "").strip()
    is_update = bool(payload.get("is_update", False))
    skip_dylib = bool(payload.get("skip_dylib", False))
    wsl_distro = payload.get("wsl_distro", "Ubuntu-24.04").strip() or "Ubuntu-24.04"

    if not title_id or not patched:
        raise ValueError("Title ID and Patched Modules Directory are required.")

    def task(log):
        if sys.platform == "win32" and not skip_dylib:
            args = [
                "python3", win_to_wsl(str(REPO / "scripts/pack_swpkg.py")),
                "--title-id", title_id, "--name", name, "--publisher", publisher,
                "--version", version, "--patched", win_to_wsl(patched),
                "--out", win_to_wsl(str(PKG_DIR)),
            ]
            if extract: args += ["--extract", win_to_wsl(extract)]
            if msl: args += ["--msl", win_to_wsl(msl)]
            if romfs: args += ["--romfs", win_to_wsl(romfs)]
            if dlc: args += ["--dlc", win_to_wsl(dlc)]
            if is_update: args += ["--update"]
            cmd = ["wsl", "-d", wsl_distro, "--", *args]
            stream_proc(cmd, log)
        else:
            args = [
                sys.executable, str(REPO / "scripts/pack_swpkg.py"),
                "--title-id", title_id, "--name", name, "--publisher", publisher,
                "--version", version, "--patched", patched, "--out", str(PKG_DIR),
            ]
            if extract: args += ["--extract", extract]
            if msl: args += ["--msl", msl]
            if romfs: args += ["--romfs", romfs]
            if dlc: args += ["--dlc", dlc]
            if is_update: args += ["--update"]
            if skip_dylib: args += ["--skip-dylib"]
            stream_proc(args, log, cwd=REPO)
        log("Package conversion complete!")

    kind_label = "Update (.swupd)" if is_update else "Game (.swpkg)"
    return start_job(f"Convert {kind_label}: {name} ({title_id})", task)


def run_push_job(payload: dict) -> str:
    folder = payload.get("folder", "").strip()
    bundle_id = payload.get("bundle_id", "com.switchitup.app").strip() or "com.switchitup.app"
    pkg_path = (PKG_DIR / folder).resolve()
    if not pkg_path.is_dir() or pkg_path.parent != PKG_DIR.resolve():
        raise ValueError("Invalid package folder.")

    def task(log):
        if not shutil.which("pymobiledevice3"):
            raise RuntimeError("pymobiledevice3 is not installed. Run: pip install pymobiledevice3 (or click Open Folder to transfer manually via Files/iTunes).")
        dev = detect_devices()
        if not dev["connected"]:
            raise RuntimeError("No iPad or iPhone detected over USB. Connect your device, unlock it, tap Trust, and retry.")
        remote_sub = "Documents/Updates" if pkg_path.suffix == ".swupd" else f"Documents/Games/{pkg_path.stem}"
        log(f"Pushing {pkg_path.name} -> {bundle_id}:{remote_sub} ...")
        stream_proc(["pymobiledevice3", "apps", "afc", bundle_id, "mkdir", remote_sub], log)
        stream_proc(["pymobiledevice3", "apps", "afc", bundle_id, "push", str(pkg_path), remote_sub], log)
        log("Transfer finished! Open Switchitup on your iPad and tap Refresh.")

    return start_job(f"Push {folder} to iPad", task)


def run_build_ipa_job(payload: dict) -> str:
    wsl_distro = payload.get("wsl_distro", "Ubuntu-24.04").strip() or "Ubuntu-24.04"
    out_ipa = OUT_DIR / "Switchitup.ipa"

    def task(log):
        if sys.platform == "win32":
            cmd = ["wsl", "-d", wsl_distro, "--", "python3", win_to_wsl(str(REPO / "scripts/build_switchitup_ipa.py")), "--out", win_to_wsl(str(out_ipa))]
            stream_proc(cmd, log)
        else:
            stream_proc([sys.executable, str(REPO / "scripts/build_switchitup_ipa.py"), "--out", str(out_ipa)], log, cwd=REPO)
        log(f"Universal IPA ready: {out_ipa}")

    return start_job("Build Universal Switchitup.ipa", task)


HTML = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Switchitup Desktop Panel</title>
<style>
  :root { --bg:#F2F3F7; --card:#FFFFFF; --ink:#1E222E; --muted:#687082; --cyan:#00BFE0; --coral:#FF4554; --mint:#16A34A; --border:#E1E5EE; }
  * { box-sizing:border-box; font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif; }
  body { margin:0; background:var(--bg); color:var(--ink); }
  header { background:var(--card); border-bottom:1px solid var(--border); padding:14px 28px; display:flex; align-items:center; justify-content:space-between; gap:16px; position:sticky; top:0; z-index:10; }
  .brand { display:flex; align-items:center; gap:12px; font-weight:800; font-size:19px; }
  .logo { display:flex; gap:3px; }
  .logo span { width:10px; height:24px; border-radius:5px; display:block; }
  .pill { padding:6px 14px; border-radius:999px; font-size:13px; font-weight:600; display:inline-flex; align-items:center; gap:8px; border:1px solid var(--border); background:#F8FAFC; }
  .pill.ok { background:#ECFDF5; color:#15803D; border-color:#BBF7D0; }
  .pill.warn { background:#FEF2F2; color:#B91C1C; border-color:#FECACA; }
  .dot { width:8px; height:8px; border-radius:50%; background:currentColor; }
  nav { display:flex; gap:8px; padding:16px 28px 0; max-width:1120px; margin:0 auto; }
  nav button { border:none; background:transparent; padding:10px 18px; border-radius:12px; font-weight:700; color:var(--muted); cursor:pointer; font-size:14px; }
  nav button.active { background:var(--card); color:var(--ink); box-shadow:0 2px 8px rgba(0,0,0,.06); border-bottom:3px solid var(--cyan); }
  main { max-width:1120px; margin:16px auto 40px; padding:0 28px; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:18px; padding:22px; margin-bottom:18px; box-shadow:0 4px 16px rgba(15,23,42,.04); }
  h2 { margin:0 0 12px; font-size:18px; }
  .grid { display:grid; grid-template-columns:1fr 1fr; gap:14px; }
  label { display:block; font-size:12px; font-weight:700; color:var(--muted); margin-bottom:5px; text-transform:uppercase; letter-spacing:.03em; }
  input[type=text] { width:100%; padding:10px 12px; border-radius:10px; border:1px solid var(--border); font-size:14px; }
  .btn { background:var(--cyan); color:#fff; border:none; padding:10px 18px; border-radius:10px; font-weight:700; cursor:pointer; font-size:14px; }
  .btn.coral { background:var(--coral); }
  .btn.ghost { background:#EEF2F7; color:var(--ink); }
  .row { display:flex; align-items:center; justify-content:space-between; gap:12px; padding:12px 0; border-bottom:1px solid var(--border); }
  .row:last-child { border-bottom:none; }
  pre { background:#111827; color:#E5E7EB; padding:14px; border-radius:12px; overflow:auto; max-height:260px; font-size:12px; line-height:1.45; }
  .hidden { display:none; }
</style>
</head>
<body>
<header>
  <div class="brand">
    <div class="logo"><span style="background:var(--cyan)"></span><span style="background:var(--coral)"></span></div>
    Switchitup Panel
  </div>
  <div style="display:flex;align-items:center;gap:10px;">
    <span id="devPill" class="pill warn"><span class="dot"></span>Checking device...</span>
    <button class="btn ghost" onclick="refreshAll()">Refresh</button>
  </div>
</header>
<nav>
  <button id="tab-convert" class="active" onclick="showTab('convert')">Convert Game / Update</button>
  <button id="tab-library" onclick="showTab('library')">Converted Games &amp; Push</button>
  <button id="tab-setup" onclick="showTab('setup')">Setup &amp; Build IPA</button>
</nav>
<main>
  <section id="sec-convert">
    <div class="card">
      <h2>Convert Game to Switchitup Package (.swpkg / .swupd)</h2>
      <div class="grid">
        <div><label>Title ID (16 hex chars)</label><input id="f_tid" type="text" placeholder="0400486024DEC000"></div>
        <div><label>Game Title</label><input id="f_name" type="text" placeholder="The Legend of Zelda: Ocarina of Time"></div>
        <div><label>Publisher</label><input id="f_pub" type="text" value="Nintendo"></div>
        <div><label>Version</label><input id="f_ver" type="text" value="1.0.0"></div>
        <div><label>Patched Modules Folder (required)</label><input id="f_patched" type="text" placeholder="C:\Games\Zelda\patched"></div>
        <div><label>Extracted Folder (control.nacp &amp; icon.jpg)</label><input id="f_extract" type="text" placeholder="C:\Games\Zelda\extract"></div>
        <div><label>Compiled Metal Shaders Folder (msl)</label><input id="f_msl" type="text" placeholder="C:\Games\Zelda\msl"></div>
        <div><label>RomFS Image or Folder (optional)</label><input id="f_romfs" type="text" placeholder="C:\Games\Zelda\romfs.img"></div>
      </div>
      <div style="margin-top:14px;display:flex;align-items:center;gap:18px;flex-wrap:wrap;">
        <label style="display:flex;align-items:center;gap:6px;margin:0;text-transform:none;"><input id="f_upd" type="checkbox"> Build Incremental Update / DLC (.swupd)</label>
        <button class="btn" onclick="startConvert()">Convert Package</button>
      </div>
    </div>
    <div class="card">
      <h2>Activity &amp; Progress</h2>
      <div id="jobTitle" style="font-weight:700;margin-bottom:8px;color:var(--muted);">No active job yet.</div>
      <pre id="jobLog">Ready. Choose a converted game folder above and click Convert Package.</pre>
    </div>
  </section>

  <section id="sec-library" class="hidden">
    <div class="card">
      <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:12px;">
        <h2 style="margin:0;">Converted Packages (panel/data/packages)</h2>
        <div style="display:flex;gap:8px;align-items:center;">
          <input id="f_bundle" type="text" value="com.switchitup.app" style="width:210px;" title="Target iPad Bundle ID">
          <button class="btn ghost" onclick="openDir('packages')">Open Folder</button>
        </div>
      </div>
      <div id="pkgList">Loading...</div>
    </div>
  </section>

  <section id="sec-setup" class="hidden">
    <div class="card">
      <h2>Environment &amp; Setup Checks</h2>
      <div id="setupList">Checking...</div>
    </div>
    <div class="card">
      <h2>Build Universal Switchitup.ipa Locally</h2>
      <p style="color:var(--muted);margin-top:0;">Builds the single universal <b>Switchitup.ipa</b> (with AppIcon and Increased Memory Limit entitlement) using WSL2 or macOS, outputting to <code>panel/data/out/Switchitup.ipa</code>.</p>
      <button class="btn" onclick="buildIpa()">Build Switchitup.ipa</button>
      <button class="btn ghost" onclick="openDir('out')" style="margin-left:8px;">Open Output Folder</button>
    </div>
  </section>
</main>
<script>
let activeJob = null;
function showTab(t) {
  ['convert','library','setup'].forEach(k => {
    document.getElementById('sec-'+k).classList.toggle('hidden', k!==t);
    document.getElementById('tab-'+k).classList.toggle('active', k===t);
  });
}
async function api(path, body) {
  const r = await fetch(path, body ? {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(body)} : {});
  return r.json();
}
async function refreshAll() {
  const [dev, pkgs, setup] = await Promise.all([api('/api/devices'), api('/api/packages'), api('/api/setup')]);
  const pill = document.getElementById('devPill');
  if (dev.connected) {
    const d = dev.devices[0];
    pill.className = 'pill ok';
    pill.innerHTML = '<span class="dot"></span>Connected: ' + d.name + (d.ios ? ' (iOS ' + d.ios + ')' : '');
  } else {
    pill.className = 'pill warn';
    pill.innerHTML = '<span class="dot"></span>No iPad Connected';
  }
  const pl = document.getElementById('pkgList');
  if (!pkgs.packages.length) {
    pl.innerHTML = '<p style="color:var(--muted)">No converted .swpkg or .swupd packages yet. Use the Convert tab first.</p>';
  } else {
    pl.innerHTML = pkgs.packages.map(p => `
      <div class="row">
        <div>
          <b>${p.name}</b> <span style="color:var(--muted)">(${p.title_id} • v${p.version} • ${p.size_mb} MB)</span><br>
          <small style="color:var(--muted)">${p.folder} • ${p.has_dylib ? 'game.dylib ready' : 'no dylib'}</small>
        </div>
        <div style="display:flex;gap:8px;">
          <button class="btn" onclick="pushPkg('${p.folder}')">Push to iPad</button>
          <button class="btn coral" onclick="delPkg('${p.folder}')">Delete</button>
        </div>
      </div>`).join('');
  }
  document.getElementById('setupList').innerHTML = setup.checks.map(c => `
    <div class="row">
      <div><b>${c.name}</b><br><small style="color:var(--muted)">${c.detail}${c.fix && !c.ok ? ' — Fix: ' + c.fix : ''}</small></div>
      <span class="pill ${c.ok ? 'ok' : 'warn'}">${c.ok ? 'Ready' : 'Action Needed'}</span>
    </div>`).join('');
}
async function startConvert() {
  const res = await api('/api/convert', {
    title_id: f_tid.value, name: f_name.value, publisher: f_pub.value, version: f_ver.value,
    patched: f_patched.value, extract: f_extract.value, msl: f_msl.value, romfs: f_romfs.value,
    is_update: f_upd.checked
  });
  if (res.error) return alert(res.error);
  watchJob(res.job_id);
}
async function pushPkg(folder) {
  const res = await api('/api/push', { folder, bundle_id: f_bundle.value });
  if (res.error) return alert(res.error);
  showTab('convert'); watchJob(res.job_id);
}
async function delPkg(folder) {
  if (!confirm('Delete ' + folder + '?')) return;
  await api('/api/delete', { folder });
  refreshAll();
}
async function buildIpa() {
  const res = await api('/api/build_ipa', {});
  if (res.error) return alert(res.error);
  showTab('convert'); watchJob(res.job_id);
}
async function openDir(which) { await api('/api/open', { which }); }
function watchJob(id) {
  activeJob = id;
  const poll = async () => {
    if (activeJob !== id) return;
    const j = await api('/api/job?id=' + encodeURIComponent(id));
    jobTitle.textContent = j.title + ' [' + j.status.toUpperCase() + ']';
    jobLog.textContent = (j.logs || []).join('\n');
    jobLog.scrollTop = jobLog.scrollHeight;
    if (j.status === 'running') setTimeout(poll, 1000);
    else refreshAll();
  };
  poll();
}
refreshAll();
</script>
</body>
</html>
"""


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _send(self, code: int, body: bytes, ctype: str = "application/json") -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _json(self, obj: dict, code: int = 200) -> None:
        self._send(code, json.dumps(obj).encode("utf-8"))

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/":
            self._send(200, HTML.encode("utf-8"), "text/html; charset=utf-8")
        elif parsed.path == "/api/devices":
            self._json(detect_devices())
        elif parsed.path == "/api/setup":
            self._json(check_setup())
        elif parsed.path == "/api/packages":
            self._json({"packages": list_packages()})
        elif parsed.path == "/api/job":
            qs = urllib.parse.parse_qs(parsed.query)
            jid = qs.get("id", [""])[0]
            with JOBS_LOCK:
                self._json(JOBS.get(jid, {"status": "unknown", "logs": []}))
        else:
            self._send(404, b"Not found", "text/plain")

    def do_POST(self) -> None:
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
