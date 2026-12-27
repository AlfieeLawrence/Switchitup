#!/usr/bin/env python3
"""Checks a Linux host (Windows: WSL2) before a build: every tool starts and is the one the repository names, the user's Xcode has both SDKs, and Apple's Metal compiler compiles a shader for
the phone. One line per check; exit 1 when a build would fail. Usage: doctor.py, after env.sh (docs/windows.md)"""
import os, shutil, subprocess, sys, tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent; REPO = HERE.parents[2]
sys.path[:0] = [str(HERE), str(REPO / 'dm/gfx/tools')]
import apple_tools, hostcfg

MSL = '#include <metal_stdlib>\nkernel void probe(device float *a [[buffer(0)]], uint i [[thread_position_in_grid]]) { a[i] = metal::fma(a[i], 2.0f, 1.0f); }\n'


def run(*cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, errors='replace', timeout=600, **kw)
    if r.returncode: raise hostcfg.HostError((r.stderr.strip().splitlines() or r.stdout.strip().splitlines() or [f'{cmd[0]}: exit code {r.returncode}'])[-1])
    return r.stdout.strip() or r.stderr.strip()


def tools():
    import tool_lock
    if bad := tool_lock.check_tools(check_metal=False): raise hostcfg.HostError('; '.join(bad))
    return 'dmsh_xlate and SPIRV-Cross are built from the locked sources'

def extractor():
    sys.path.insert(0, str(REPO / 'scripts')); import build_ipa_from_nsp as nsp
    return f'{nsp.find_nx_extract(REPO, os.environ)} is built from the source in the repository'

def commands():
    if gone := [t for t in ('xcrun', 'xcodebuild', 'xcodegen', 'codesign', 'plutil', 'PlistBuddy', 'sips', 'make', 'ninja', 'zstd', 'glslangValidator', 'clang') if not shutil.which(t)]:
        raise hostcfg.HostError(f'not found: {", ".join(gone)} (source dm/tools/linux_host/env.sh first)')
    return 'all found'

def compilers():
    swift = run(hostcfg.swift_usr() / 'bin/swiftc', '--version').splitlines()[0]
    return f'{swift}; {run(hostcfg.root() / "darwin/bin/ld64.lld", "--version")}; {run(hostcfg.root() / "bin/rcodesign", "--version")}'

def xcode():
    ver, build = apple_tools.xcode_version(); ios = apple_tools.sdk_info('iphoneos'); apple_tools.sdk_info('macosx')
    if not (lib := hostcfg.swift_resources() / 'iphoneos').is_dir(): raise hostcfg.HostError(f'no device libraries of Swift at {lib}')
    if not (rt := hostcfg.device_runtime() / 'lib/darwin/libclang_rt.ios.a').is_file(): raise hostcfg.HostError(f'no device runtime library at {rt}')
    if int(ver.split('.')[0]) < 27: raise hostcfg.HostError(f'Xcode {ver} is too old: README.md names the version to download')
    return f'Xcode {ver} ({build}), iOS SDK {ios[1]}'

def metal():
    import own_compilers
    cfg = hostcfg.load()
    if cfg.get('runner', 'interop') == 'interop' and not os.path.isdir(cfg.get('scratch', '')): raise hostcfg.HostError('no scratch folder on the Windows drive: run setup again')
    ver = own_compilers.metal_version('iphoneos')
    with tempfile.TemporaryDirectory() as d:
        src, air, lib = (Path(d) / f'probe.{e}' for e in ('metal', 'air', 'metallib')); src.write_text(MSL)
        for sdk, target in (('iphoneos', '-mios-version-min=26.0'), ('macosx', '-mmacosx-version-min=26.0')):
            run('xcrun', '-sdk', sdk, 'metal', '-c', target, '-fpreserve-invariance', '-fwrapv', '-fmetal-math-mode=relaxed', src, '-o', air); run('xcrun', '-sdk', sdk, 'metallib', air, '-o', lib)
            if lib.read_bytes()[:4] != b'MTLB': raise hostcfg.HostError(f'metallib made no Metal library for {sdk}')
    if not own_compilers.meets_minimum(ver):   # Metal Developer Tools 6.2 for Windows have 32023.850, and no newer one may exist: a build is possible, by the player's choice
        return f'{ver}; a shader compiles for iOS and macOS. NOTE: it is below the tested minimum {own_compilers.MIN_METAL_VERSION}, so builds need --allow-other-metal, and graphics may be wrong (docs/windows.md)'
    return f'{ver}; a shader compiles for iOS and macOS'

def fonts():
    std = [p for p in os.environ.get('STD_FONT', '').split(':') if p]; letters = os.environ.get('DM_FONT_LETTERS', '')
    if not std or not all(os.path.isfile(p) for p in (*std, letters)): raise hostcfg.HostError('no fonts for the shared-font stand-ins (set STD_FONT and DM_FONT_LETTERS)')
    return ', '.join(os.path.basename(p) for p in (*std, letters))

CHECKS = (('commands', commands), ('translation tools', tools), ('nx_extract', extractor), ('compilers', compilers), ('fonts', fonts), ('Xcode', xcode), ('Metal', metal))


def main(checks=CHECKS):
    bad = 0
    for name, check in checks:
        try: print(f'ok     {name}: {check()}')
        except Exception as e: bad += 1; print(f'[RED]  {name}: {e}')   # noqa: BLE001 - every check reports, whatever stopped it
    print('ready to build' if not bad else f'{bad} of {len(checks)} checks failed: docs/windows.md')
    return 1 if bad else 0


if __name__ == '__main__': sys.exit(main())
