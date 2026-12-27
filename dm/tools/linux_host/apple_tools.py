#!/usr/bin/env python3
"""The Xcode command-line tools the build calls, on a Linux host (Windows: WSL2, docs/windows.md). bin/<tool> starts this file with the tool's name first.

The pipeline is the Mac's: its scripts keep calling xcrun, xcodebuild, xcodegen, codesign, plutil, sips and PlistBuddy, and env.sh puts bin/ on PATH on Linux only. Each stand-in takes
exactly the options the build uses and refuses anything else, so a new call fails here with its name rather than doing something different.

  metal, metallib, metal-*   Apple's own compilers, from Metal Developer Tools for Windows: started on Windows through WSL2, or with Wine. Paths are translated both ways (to_windows)
  xcrun, xcode-select        find those tools, clang, and the SDKs of the user's Xcode
  xcodegen, xcodebuild       build_app.py: the app from dm/ios/project.yml with clang, swiftc and ld64.lld
  codesign                   rcodesign (apple-codesign), ad hoc only
  plutil, PlistBuddy, sips   plistlib and Pillow"""
import os, subprocess, sys
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import hostcfg
from hostcfg import HostError

BIN = os.path.join(HERE, 'bin')


# ---- Paths and Windows executables ----
def mounts(text=None):   # (Linux folder, Windows drive) of WSL's drive mounts: "C:\134 /mnt/c 9p ..." (or drvfs, "C: /mnt/c drvfs")
    if text is None:
        try: text = Path('/proc/mounts').read_text(encoding='utf-8', errors='replace')
        except OSError: return []
    un = lambda s: s.replace('\\040', ' ').replace('\\134', '\\')
    out = []
    for f in (line.split() for line in text.splitlines()):
        if len(f) >= 3 and f[2] in ('9p', 'drvfs', 'virtiofs') and len(un(f[0]).rstrip('\\')) == 2 and un(f[0])[1] == ':': out.append((un(f[1]).rstrip('/'), un(f[0])[:2]))
    return sorted(out, key=lambda m: -len(m[0]))


def to_windows(path, runner, distro='', mnt=()):
    """path (made absolute) as the .exe names it. Interop: a file on a Windows drive by its drive letter, one in the Linux file system as //wsl.localhost/<distro>/...; Wine: drive Z:.
    With forward slashes: Metal Developer Tools 6.2 do not find a file whose name starts with two backslashes"""
    p = os.path.abspath(path)
    if runner == 'wine': return 'Z:' + p
    for d, drive in mnt:
        if p == d or p.startswith(d + '/'): return drive + (p[len(d):] or '/')
    if not distro: raise HostError('WSL_DISTRO_NAME is not set: the Metal tools run on Windows only from inside WSL2 (use Wine elsewhere)')
    return f'//wsl.localhost/{distro}{p}'


PATH_NEXT = {'-o', '-I', '-F', '-isysroot', '-isystem', '-iquote', '-include', '-include-pch', '-MF', '-serialize-diagnostics', '-working-directory'}   # the next argument is a path
OTHER_NEXT = {'-x', '-arch', '-target', '-D', '-U', '-MT', '-MQ', '-Xclang', '-mllvm', '-gpu-family', '-platform_version', '-N'}   # it is not
PATH_JOINED = ('-fmodules-cache-path=', '-fdebug-compilation-dir=', '--sysroot=', '-I', '-F')

def translate(args, conv):
    """The Metal tools' arguments with every path converted: after an option that takes one, joined to it, or on its own (a source, an object)"""
    out, it = [], iter(args)
    for a in it:
        if a in PATH_NEXT or a in OTHER_NEXT:
            v = next(it, None)
            out.append(a)
            if v is not None: out.append(conv(v) if a in PATH_NEXT and v != '-' else v)
        elif a.startswith('-'):
            j = next((p for p in PATH_JOINED if a.startswith(p) and len(a) > len(p)), None)
            out.append(j + conv(a[len(j):]) if j else a)
        elif a.startswith('@'): raise HostError(f'{a}: response files are not passed on to the Metal tools')
        else: out.append(conv(a))
    return out


WINDOWS_LINE = 32000   # CreateProcess takes 32,767 characters: a Vulkan or OpenGL game's metallib call names every shader

def on_drive(path, mnt): p = os.path.abspath(path); return any(p == d or p.startswith(d + '/') for d, _ in mnt)

def windows_run(exe, args, cfg, environ=os.environ):
    """Runs a Metal tool. In WSL2 its output is written in a folder on the Windows drive and moved to its place: the tools finish a file by renaming or locking it, which Windows cannot do
    in the Linux file system (metallib writes an empty library there)"""
    args = list(args); i = args.index('-o') + 1 if '-o' in args[:-1] else 0
    scratch = cfg.get('scratch')
    if cfg.get('runner', 'interop') != 'interop' or not i or not scratch or args[i] == '-' or on_drive(args[i], mounts()): return _windows_run(exe, args, cfg, environ)
    import shutil, tempfile
    out = Path(args[i])
    with tempfile.TemporaryDirectory(prefix='metal-', dir=scratch, ignore_cleanup_errors=True) as d:
        made = Path(d) / out.name; rc = _windows_run(exe, [*args[:i], str(made), *args[i + 1:]], cfg, environ)
        if made.is_file() and rc == 0:
            tmp = out.with_name(f'.{out.name}.{os.getpid()}'); shutil.copyfile(made, tmp); os.replace(tmp, out)
    return rc

def _windows_run(exe, args, cfg, environ):
    runner = cfg.get('runner', 'interop'); mnt = mounts() if runner == 'interop' else ()
    if runner not in ('interop', 'wine'): raise HostError(f'unknown runner {runner!r} (interop or wine)')
    # A relative path stays one, as on a Mac: the process starts in the same folder, and a library then does not depend on where the build is
    conv = lambda p: to_windows(p, runner, environ.get('WSL_DISTRO_NAME', ''), mnt) if os.path.isabs(p) else p
    args = translate(args, conv)
    env = dict(environ)
    if runner == 'wine':
        cmd = ['wine', str(exe)]
        env.setdefault('WINEPREFIX', str(hostcfg.root(environ) / 'wine')); env.setdefault('WINEDEBUG', '-all')
    else: cmd = [str(exe)]
    if len(subprocess.list2cmdline(args)) + len(str(exe)) < WINDOWS_LINE: return subprocess.run([*cmd, *args], env=env).returncode
    import tempfile
    rsp = tempfile.NamedTemporaryFile('w', suffix='.rsp', delete=False, encoding='utf-8')
    try:
        with rsp: rsp.write('\n'.join(subprocess.list2cmdline([a]) for a in args) + '\n')
        return subprocess.run([*cmd, '@' + conv(rsp.name)], env=env).returncode
    finally: os.unlink(rsp.name)


def metal_exe(tool, cfg, sdk='iphoneos'):
    """<tool>.exe of Metal Developer Tools for Windows: bin/ in current versions, metal/ios/bin and metal/macos/bin in older ones"""
    d = cfg.get('metal')
    if not d: raise HostError('no Metal compiler: install Metal Developer Tools for Windows (https://developer.apple.com/metal/tools/) and run setup again (docs/windows.md)')
    d = Path(d)
    for p in (d, d / 'bin', d / 'metal' / ('macos' if sdk == 'macosx' else 'ios') / 'bin'):
        if (p / f'{tool}.exe').is_file(): return p / f'{tool}.exe'
    raise HostError(f'no {tool}.exe in {d}')


def is_metal(tool): return tool in ('metal', 'metallib', 'air-lld') or tool.startswith('metal-')

def metal_tool(tool, args, sdk='iphoneos'):
    cfg = hostcfg.load(); return windows_run(metal_exe(tool, cfg, sdk), args, cfg)


# ---- xcrun, xcode-select ----
def plist(path):
    import plistlib
    with open(path, 'rb') as f: return plistlib.load(f)


def sdk_info(sdk):   # (path, version, build)
    import json
    p = hostcfg.sdk_path(sdk)
    ver = json.loads((p / 'SDKSettings.json').read_text(encoding='utf-8'))['Version']
    sysver = p / 'System/Library/CoreServices/SystemVersion.plist'
    return p, ver, plist(sysver)['ProductBuildVersion'] if sysver.is_file() else ver


def find_tool(tool, sdk):
    if is_metal(tool):
        metal_exe(tool, hostcfg.load(), sdk)   # missing: an error, not a path that fails later
        w = os.path.join(BIN, tool)
        if not os.path.exists(w): raise HostError(f'{tool} is not available on this host')
        return w
    if tool in ('clang', 'clang++', 'swiftc'): return str(hostcfg.swift_usr() / 'bin' / tool)
    for d in (hostcfg.root() / 'darwin/bin', hostcfg.swift_usr() / 'bin'):
        for n in (tool, 'llvm-' + tool):
            if (d / n).exists(): return str(d / n)
    raise HostError(f'{tool} is not available on this host')


def xcrun(args):
    sdk, find, show = 'macosx', False, None
    a = list(args)
    while a and a[0].startswith('-'):
        o = a.pop(0).lstrip('-')
        if o == 'sdk':
            if not a: raise HostError('-sdk needs a name')
            sdk = a.pop(0)
        elif o in ('f', 'find'): find = True
        elif o in ('r', 'run', 'k', 'kill-cache', 'l', 'log'): pass
        elif o in ('show-sdk-path', 'show-sdk-version', 'show-sdk-build-version'): show = o
        else: raise HostError(f'unsupported option --{o}')
    if show:
        path, ver, build = sdk_info(sdk); print({'show-sdk-path': path, 'show-sdk-version': ver, 'show-sdk-build-version': build}[show]); return 0
    if not a: return 0
    tool, rest = a[0], a[1:]
    if find: print(find_tool(tool, sdk)); return 0
    if is_metal(tool):   # the real xcrun hands the SDK over (SDKROOT): the library records its version
        if tool == 'metal' and '-isysroot' not in rest and '--version' not in rest: rest = ['-isysroot', str(hostcfg.sdk_path(sdk)), *rest]
        return metal_tool(tool, rest, sdk)
    exe = find_tool(tool, sdk)
    if tool in ('clang', 'clang++'): rest = ['--target=arm64-apple-' + ('ios26.0' if sdk == 'iphoneos' else 'macosx26.0'), '-isysroot', str(hostcfg.sdk_path(sdk)), *rest]
    return subprocess.run([exe, *rest]).returncode


def xcode_select(args):
    if args != ['-p'] and args != ['--print-path']: raise HostError('only -p is supported')
    print(hostcfg.developer_dir()); return 0


# ---- xcodebuild, xcodegen ----
def xcode_version():   # (version, build)
    v = plist(hostcfg.developer_dir().parent / 'version.plist')
    return v['CFBundleShortVersionString'], v['ProductBuildVersion']


def xcodebuild(args):
    if args == ['-version']:
        ver, build = xcode_version(); print(f'Xcode {ver}\nBuild version {build}'); return 0
    import build_app
    return build_app.xcodebuild(args)


def xcodegen(args):
    if [a for a in args if a not in ('-q', '--quiet')] != ['generate']: raise HostError('only "generate" is supported')
    import build_app
    build_app.generate(Path.cwd()); return 0


# ---- codesign ----
def codesign(args):
    """--force --sign - [--entitlements <plist>] <executable>, and -d --entitlements - <executable>"""
    exe, ent, sign, display, a = None, None, None, False, list(args)
    while a:
        o = a.pop(0)
        if o in ('--force', '-f'): pass
        elif o in ('--sign', '-s') and a: sign = a.pop(0)
        elif o == '--entitlements' and a: ent = a.pop(0)
        elif o in ('-d', '--display'): display = True
        elif o.startswith('-') or exe: raise HostError(f'unsupported argument {o}')
        else: exe = o
    if not exe: raise HostError('no file')
    if display:
        import macho
        xml = macho.entitlements(Path(exe).read_bytes())
        if xml is None: raise HostError(f'{exe}: no signature with entitlements')
        sys.stdout.write(xml.decode()); return 0
    if sign != '-': raise HostError('only ad-hoc signatures (--sign -) are made here: the install tool signs the app with your Apple Account')
    return subprocess.run([str(hostcfg.root() / 'bin/rcodesign'), 'sign', *(['--entitlements-xml-file', ent] if ent else []), exe], stdout=subprocess.DEVNULL).returncode


# ---- plutil, PlistBuddy, sips ----
def plutil(args):
    import json, plistlib
    a = [x for x in args if x != '--']
    if a[:4] == ['-convert', 'json', '-o', '-'] and len(a) == 5: print(json.dumps(plist(a[4]), separators=(',', ':'), sort_keys=True)); return 0
    if len(a) == 5 and a[0] == '-replace' and a[2] in ('-string', '-bool') and '.' not in a[1]:
        d = plist(a[4]); d[a[1]] = a[3] if a[2] == '-string' else a[3].lower() in ('true', 'yes')
        with open(a[4], 'wb') as f: plistlib.dump(d, f)
        return 0
    raise HostError('unsupported arguments: ' + ' '.join(args))


def plistbuddy(args):
    if len(args) != 3 or args[0] != '-c' or not args[1].startswith('Print :') or ':' in args[1][7:]: raise HostError('only -c "Print :<key>" <plist> is supported')
    d, k = plist(args[2]), args[1][7:]
    if k not in d: raise HostError(f'Print: Entry, ":{k}", Does Not Exist')
    print(d[k]); return 0


def sips(args):
    """-g pixelWidth -g pixelHeight <image>, or -s format png [-c <height> <width>] [-z <height> <width>] <image> [--out <png>]"""
    from PIL import Image, UnidentifiedImageError   # pyright: ignore[reportMissingImports]
    get, crop, size, src, out, a = [], None, None, None, None, list(args)
    while a:
        o = a.pop(0)
        if o == '-g': get.append(a.pop(0))
        elif o == '-s':
            if a[:2] != ['format', 'png']: raise HostError('only -s format png is supported')
            del a[:2]
        elif o in ('-c', '-z'):
            wh = int(a[1]), int(a[0]); del a[:2]
            if o == '-c': crop = wh
            else: size = wh
        elif o == '--out': out = a.pop(0)
        elif o.startswith('-') or src: raise HostError(f'unsupported argument {o}')
        else: src = o
    if not src: raise HostError('no image')
    try:
        with Image.open(src) as im: im.load(); img = im.convert('RGBA' if im.mode in ('RGBA', 'LA', 'PA') or 'transparency' in im.info else 'RGB')
    except (OSError, UnidentifiedImageError) as e: raise HostError(f'{src}: {e}') from e
    if get:
        print(os.path.abspath(src))
        for g in get: print(f'  {g}: {dict(pixelWidth=img.width, pixelHeight=img.height)[g]}')
        return 0
    if crop:
        x, y = (img.width - crop[0]) // 2, (img.height - crop[1]) // 2; img = img.crop((x, y, x + crop[0], y + crop[1]))
    if size: img = img.resize(size, Image.Resampling.LANCZOS)
    img.save(out or src, 'PNG'); return 0


TOOLS = {'xcrun': xcrun, 'xcode-select': xcode_select, 'xcodebuild': xcodebuild, 'xcodegen': xcodegen, 'codesign': codesign, 'plutil': plutil, 'PlistBuddy': plistbuddy, 'sips': sips}


def main(argv):
    if not argv: sys.exit(__doc__)
    tool, args = argv[0], argv[1:]
    try:
        if tool in TOOLS: return TOOLS[tool](args)
        if is_metal(tool): return metal_tool(tool, args)
        raise HostError('unknown tool')
    except (HostError, OSError, KeyError, ValueError) as e:
        print(f'{tool} (gamestopad\'s Linux host): error: {e}', file=sys.stderr); return 1


if __name__ == '__main__': sys.exit(main(sys.argv[1:]))
