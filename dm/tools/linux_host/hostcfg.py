"""Where the Linux host's (Windows: WSL2) stand-ins for Xcode find their tools: one JSON file, written by setup.sh and read by apple_tools.py, build_app.py and doctor.py.

  root      <data>/gamestopad: XDG_DATA_HOME or ~/.local/share, or GAMESTOPAD_HOST_DIR
  xcode     Xcode.app, as xtool extracted it from the user's own Xcode .xip (DEVELOPER_DIR overrides it, as on a Mac)
  metal     the folder that holds metal.exe and metallib.exe (Metal Developer Tools for Windows)
  runner    how those .exe files run: "interop" (WSL2 starts them on Windows) or "wine"
  scratch   with interop, a folder on the Windows drive where they write (the user's Windows temporary folder)
  swift     the swift.org toolchain (its usr folder)
Nothing of Apple's is part of the repository: Xcode and the Metal tools are the user's own downloads."""
import json, os
from pathlib import Path

HERE = Path(__file__).resolve().parent
KEYS = ('xcode', 'metal', 'runner', 'scratch', 'swift')


class HostError(Exception): pass


def root(environ=os.environ):
    if d := environ.get('GAMESTOPAD_HOST_DIR'): return Path(d)
    return Path(environ.get('XDG_DATA_HOME') or Path.home() / '.local/share') / 'gamestopad'


def load(environ=os.environ):
    try: cfg = json.loads((root(environ) / 'config.json').read_text(encoding='utf-8'))
    except FileNotFoundError: return {}
    except ValueError as e: raise HostError(f'{root(environ) / "config.json"} is damaged ({e}): run setup again') from e
    return cfg if isinstance(cfg, dict) else {}


def save(values, environ=os.environ):
    bad = set(values) - set(KEYS)
    if bad: raise HostError(f'unknown settings: {", ".join(sorted(bad))}')
    cfg = {**load(environ), **{k: str(v) for k, v in values.items()}}
    p = root(environ) / 'config.json'; p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix('.tmp'); tmp.write_text(json.dumps(cfg, indent=2) + '\n', encoding='utf-8'); os.replace(tmp, p)
    return cfg


def developer_dir(environ=os.environ):
    """Xcode.app/Contents/Developer: DEVELOPER_DIR, else the configured Xcode"""
    d = environ.get('DEVELOPER_DIR') or load(environ).get('xcode')
    if not d: raise HostError('no Xcode: download the Xcode .xip README.md names with your Apple Account and run setup with it (docs/windows.md)')
    d = Path(d)
    if (d / 'Contents/Developer').is_dir(): d = d / 'Contents/Developer'
    if not (d / 'Platforms').is_dir(): raise HostError(f'{d} is not the developer folder of an Xcode.app')
    return d


SDKS = {'iphoneos': 'iPhoneOS', 'macosx': 'MacOSX'}

def sdk_path(sdk, environ=os.environ):
    name = SDKS.get(sdk)
    if not name: raise HostError(f'SDK {sdk!r} cannot be used here (only {", ".join(SDKS)})')
    p = developer_dir(environ) / f'Platforms/{name}.platform/Developer/SDKs/{name}.sdk'
    if not p.is_dir(): raise HostError(f'no {name} SDK at {p}')
    return p


def swift_usr(environ=os.environ):
    p = Path(load(environ).get('swift') or root(environ) / 'swift/usr')
    if not (p / 'bin/clang').exists(): raise HostError(f'no Swift toolchain at {p}: run setup (docs/windows.md)')
    return p


def _resources(lib):
    d = sorted((p for p in lib.iterdir() if p.is_dir() and p.name.replace('.', '').isdigit()), key=lambda p: [int(n) for n in p.name.split('.')]) if lib.is_dir() else []
    if not d: raise HostError(f'no clang resource folder in {lib}')
    return d[-1]

def clang_resources(environ=os.environ): return _resources(swift_usr(environ) / 'lib/clang')   # the open-source compiler's own headers: Apple's name builtins it does not have

def device_runtime(environ=os.environ): return _resources(developer_dir(environ) / 'Toolchains/XcodeDefault.xctoolchain/usr/lib/clang')   # libclang_rt.ios.a, which the link takes


def swift_resources(environ=os.environ):   # Apple's Swift runtime libraries for the device, in the toolchain of the Xcode the SDK comes from
    return developer_dir(environ) / 'Toolchains/XcodeDefault.xctoolchain/usr/lib/swift'
