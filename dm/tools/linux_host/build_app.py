"""XcodeGen and xcodebuild for this project on a Linux host: dm/ios/project.yml and Gen/dm.xcconfig → an unsigned DmIOS.app, with clang, swiftc and ld64.lld against the user's own iOS SDK.

generate() stands for "xcodegen generate": it writes Gen/Info.plist, which build_ipa.sh then edits, and Gen/linux_project.json, the project with the environment's values in it.
xcodebuild() reads those and Gen/dm.xcconfig, writes a Ninja file and runs it. Both take what this project uses and stop at anything else: a new kind of source, setting or option must be added
here before it can be left out of the app without a word. Settings resolve in Xcode's order: defaults < the xcconfig < project.yml < the command line, $(inherited) being the level below.

What Xcode does and this does not: compile the asset catalog (the icon goes into the app as PNG files, icons()), run the resource phase (the IPA packer places the game's files) or sign
(build_ipa.sh signs through codesign). The game's code, its shaders and the host's sources are the same inputs as on a Mac."""
import json, os, plistlib, re, shlex, shutil, subprocess, sys
from pathlib import Path
from typing import Any

import hostcfg
from hostcfg import HostError

SNAPSHOT = 'Gen/linux_project.json'
DEFAULTS = {   # Xcode's and XcodeGen's (its application preset) values of the settings read below
    'CONFIGURATION': 'Release', 'EFFECTIVE_PLATFORM_NAME': '-iphoneos', 'PLATFORM_NAME': 'iphoneos', 'DEVELOPMENT_LANGUAGE': 'en', 'EXECUTABLE_NAME': '$(PRODUCT_NAME)', 'IPHONEOS_DEPLOYMENT_TARGET': '',
    'PRODUCT_NAME': '', 'PROJECT_NAME': '', 'OTHER_CFLAGS': '', 'OTHER_LDFLAGS': '', 'HEADER_SEARCH_PATHS': '', 'GCC_OPTIMIZATION_LEVEL': 's', 'CLANG_ENABLE_MODULES': 'YES',
    'CLANG_ENABLE_OBJC_ARC': 'NO', 'GCC_WARN_INHIBIT_ALL_WARNINGS': 'NO', 'SWIFT_OBJC_BRIDGING_HEADER': '', 'ASSETCATALOG_COMPILER_APPICON_NAME': ''}
KNOWN = {*DEFAULTS, *'DM_FRAMEWORKS DM_APPICON DM_BUNDLE_ID DM_XCODE_OUTPUT_ROOT DM_COPY_GAME_RESOURCES DM_COPY_ROMFS'.split(),   # build settings, not environment switches
         'SYMROOT', 'OBJROOT', 'CONFIGURATION_BUILD_DIR', 'CONFIGURATION_TEMP_DIR',
         'PRODUCT_BUNDLE_IDENTIFIER', 'MARKETING_VERSION', 'CURRENT_PROJECT_VERSION', 'GCC_C_LANGUAGE_STANDARD', 'CLANG_CXX_LANGUAGE_STANDARD', 'CLANG_CXX_LIBRARY', 'SWIFT_VERSION', 'TARGETED_DEVICE_FAMILY',
         # no effect on an unsigned command-line build
         'DEVELOPMENT_TEAM', 'CODE_SIGN_STYLE', 'CODE_SIGN_ENTITLEMENTS', 'CODE_SIGNING_ALLOWED', 'CODE_SIGNING_REQUIRED', 'CODE_SIGN_IDENTITY', 'ENABLE_USER_SCRIPT_SANDBOXING', 'ENABLE_BITCODE',
         'DEBUG_INFORMATION_FORMAT'}
INFO = {'CFBundleDevelopmentRegion': '$(DEVELOPMENT_LANGUAGE)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)', 'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleInfoDictionaryVersion': '6.0',
        'CFBundleName': '$(PRODUCT_NAME)', 'CFBundlePackageType': 'APPL'}   # XcodeGen adds these
COMPILED = ('.c', '.m', '.cpp', '.S', '.swift')
ICONS = (('AppIcon60x60@2x.png', 120), ('AppIcon60x60@3x.png', 180), ('AppIcon76x76@2x~ipad.png', 152), ('AppIcon83.5x83.5@2x~ipad.png', 167))


# ---- The project ----
def read_yaml(text):
    import yaml   # pyright: ignore[reportMissingModuleSource]
    class Loader(yaml.SafeLoader): pass   # YAML 1.1 reads YES and NO as booleans, and 1.0 as a number: a build setting is its text
    Loader.yaml_implicit_resolvers = {}
    Loader.add_implicit_resolver('tag:yaml.org,2002:bool', re.compile(r'^(?:true|false)$'), list('tf'))
    return yaml.load(text, Loader)   # noqa: S506 - a SafeLoader


def expand_env(v, environ) -> Any:   # ${NAME} from the environment, as XcodeGen does; one that is not set stays (the resource script's own ${SRCROOT})
    if isinstance(v, str): return re.sub(r'\$\{(\w+)\}', lambda m: environ.get(m[1], m[0]), v)
    if isinstance(v, list): return [expand_env(x, environ) for x in v]
    if isinstance(v, dict): return {expand_env(k, environ): expand_env(x, environ) for k, x in v.items()}
    return v


def generate(project, environ=os.environ):
    if (project / 'DmIOS.xcodeproj').exists() and not (project / SNAPSHOT).exists(): raise HostError(f'{project}/DmIOS.xcodeproj is an Xcode project: it is built on a Mac')
    d = expand_env(read_yaml((project / 'project.yml').read_text(encoding='utf-8')), environ)
    if list(d['targets']) != ['DmIOS']: raise HostError('project.yml: one target, DmIOS, is supported')
    t = d['targets']['DmIOS']
    extra = set(t) - {'type', 'platform', 'sources', 'dependencies', 'postBuildScripts', 'info', 'settings'}
    if extra or t['type'] != 'application' or t['platform'] != 'iOS': raise HostError(f'project.yml: unsupported target ({", ".join(sorted(extra)) or t["type"]})')
    if bad := [x for x in t.get('dependencies', []) if set(x) != {'sdk'} or not x['sdk'].endswith('.framework')]: raise HostError(f'project.yml: unsupported dependency {bad[0]}')
    if set(t['info']) != {'path', 'properties'}: raise HostError('project.yml: unsupported info')
    if d['configFiles']['Release'] != 'Gen/dm.xcconfig': raise HostError('project.yml: unsupported configFiles')
    info = {**INFO, **t['info']['properties']}
    with open(project / t['info']['path'], 'wb') as f: plistlib.dump(info, f)
    snap = {'name': d['name'], 'deployment': d['options']['deploymentTarget']['iOS'], 'sources': t['sources'], 'frameworks': [x['sdk'].removesuffix('.framework') for x in t.get('dependencies', [])],
            'info': t['info']['path'], 'settings': t['settings']}
    (project / SNAPSHOT).write_text(json.dumps(snap, indent=1) + '\n', encoding='utf-8')
    return snap


# ---- Settings ----
def read_xcconfig(text):
    out = {}
    for ln in text.splitlines():
        ln = re.sub(r'(^|\s)//.*', '', ln).strip()
        if not ln: continue
        m = re.fullmatch(r'(\w+)\s*=\s*(.*)', ln)
        if not m: raise HostError(f'unsupported xcconfig line: {ln}')
        if m[1] in out: raise HostError(f'{m[1]} is set twice in the xcconfig')
        out[m[1]] = m[2]
    return out


class Settings:
    """The build settings by level (lowest first). s[name] is the resolved value: $(NAME) looks the name up again from the top, $(inherited) one level down"""
    def __init__(self, *levels): self.levels = levels

    def __getitem__(self, name): return self._at(name, len(self.levels) - 1, ())

    def _at(self, name, top, seen):
        if len(seen) > 40: raise HostError(f'the setting {name} refers to itself')
        for i in range(top, -1, -1):
            if name in self.levels[i]: return self._expand(self.levels[i][name], name, i, (*seen, name))
        return ''

    def _expand(self, v, name, level, seen):
        return re.sub(r'\$\((\w+)\)', lambda m: self._at(name, level - 1, seen) if m[1] == 'inherited' else self._at(m[1], len(self.levels) - 1, seen), str(v)).strip()

    def text(self, v): return self._expand(v, '', 0, ())
    def words(self, name): return shlex.split(self[name])
    def yes(self, name): return self[name] == 'YES'


def settings(snap, xcconfig, command):
    for level in (xcconfig, snap['settings'], command):
        if bad := set(level) - KNOWN: raise HostError(f'build settings the Linux build does not know: {", ".join(sorted(bad))} (dm/tools/linux_host/build_app.py)')
    s = Settings({**DEFAULTS, 'PROJECT_NAME': snap['name'], 'IPHONEOS_DEPLOYMENT_TARGET': snap['deployment']}, xcconfig, snap['settings'], command)
    if s['CONFIGURATION'] != 'Release': raise HostError('only the Release configuration is supported')
    if s['CLANG_CXX_LIBRARY'] not in ('', 'libc++'): raise HostError('only libc++ is supported')
    return s


# ---- Sources ----
def sources(project, snap):
    """([(source, its own flags)], [resource folders]) of project.yml's list, in its order; the catalog is left to icons()"""
    out, res = [], []
    for e in snap['sources']:
        if extra := set(e) - {'path', 'excludes', 'type', 'buildPhase', 'compilerFlags'}: raise HostError(f'project.yml: unsupported source option {", ".join(sorted(extra))}')
        p, flags = project / e['path'], shlex.split(e.get('compilerFlags', ''))
        if e.get('buildPhase') == 'resources': res.append(p); continue
        if p.suffix == '.xcassets': continue
        if not p.exists(): raise HostError(f'no source {p}')
        for f in sorted(p.iterdir()) if p.is_dir() else [p]:
            if f.name in e.get('excludes', []) or f.name.startswith('.') or f.suffix in ('.h', '.md'): continue
            if f.suffix not in COMPILED or f.is_dir(): raise HostError(f'{f}: a source of this kind is not supported')
            out.append((f, flags))
    return out, res


# ---- The Ninja file ----
def esc(s): return str(s).replace('$', '$$').replace(':', '$:').replace(' ', '$ ')   # a path in a build line

def command(args): return shlex.join(str(a) for a in args).replace('$', '$$')


class Ninja:
    def __init__(self): self.lines = ['ninja_required_version = 1.10', 'rule run', '  command = $cmd', '  description = $desc', 'rule cc', '  command = $cmd', '  description = $desc',
                                      '  depfile = $out.d', '  deps = gcc']; self.n = 0

    def add(self, rule, outs, desc, args, inputs=(), order=()):
        self.n += 1
        self.lines += [f'build {" ".join(map(esc, outs))}: {rule} {" ".join(map(esc, inputs))}' + (f' || {" ".join(map(esc, order))}' if order else ''),
                       f'  cmd = {command(args)}', f'  desc = {str(desc).replace("$", "$$")}']

    def text(self): return '\n'.join(self.lines) + '\n'


def incbins(asm): return re.findall(r'^\s*\.incbin "([^"]+)"', asm.read_text(encoding='utf-8'), re.M)   # not in clang's dependency file: a new game build would keep the old code


def keep_sections(asm, dst):
    """asm with every section marked no_dead_strip, as dst. Nothing refers to the game's sections by a symbol (the loader finds them by name), and with -dead_strip ld64.lld drops them where
    Apple's linker keeps an object without subsections whole"""
    text = re.sub(r'^(\s*\.section\s+\w+,\w+)[ \t]*$', r'\1,regular,no_dead_strip', asm.read_text(encoding='utf-8'), flags=re.M)
    if not dst.exists() or dst.read_text(encoding='utf-8') != text: dst.write_text(text, encoding='utf-8')
    return dst


def headers(dirs): return sorted({str(h) for d in dirs if d.is_dir() for h in d.glob('*.h')})


def sdk_version(sdk): return json.loads((sdk / 'SDKSettings.json').read_text(encoding='utf-8'))['Version']


def plugins(cfg_root):   # Apple's Swift macros of the SDK, as OpenAppleMacros implements them: (stub folder, server), or None. The compiler finds a macro's module by the library's name
    server, info = cfg_root / 'macros/OpenAppleMacrosServer', cfg_root / 'macros/info.json'
    if not server.is_file(): return None
    d = cfg_root / 'macros/plugins'; d.mkdir(exist_ok=True)
    for name in json.loads(info.read_text(encoding='utf-8'))['plugins']: (d / f'lib{name}.so').touch()
    return d, server


def write_ninja(project, snap, s, obj, exe, environ=os.environ):
    usr, res, sdk = hostcfg.swift_usr(environ), hostcfg.clang_resources(environ), hostcfg.sdk_path('iphoneos', environ)
    sres, target, root = hostcfg.swift_resources(environ), f'arm64-apple-ios{s["IPHONEOS_DEPLOYMENT_TARGET"]}', hostcfg.root(environ)
    srcs, _ = sources(project, snap)
    dirs = list(dict.fromkeys([str(project / 'Sources'), *(str(p if p.is_absolute() else project / p) for p in map(Path, s.words('HEADER_SEARCH_PATHS')))]))
    inc = [f'-I{d}' for d in dirs]
    quiet = ['-w'] if s.yes('GCC_WARN_INHIBIT_ALL_WARNINGS') else []
    modules = ['-fmodules', f'-fmodules-cache-path={obj / "ModuleCache"}'] if s.yes('CLANG_ENABLE_MODULES') else []
    common = [f'--target={target}', '-isysroot', sdk, '-resource-dir', res, '-O' + s['GCC_OPTIMIZATION_LEVEL'], '-DNS_BLOCK_ASSERTIONS=1', '-DOBJC_OLD_DISPATCH_PROTOTYPES=0', '-fno-common', *quiet]
    objc = [*(['-fobjc-arc'] if s.yes('CLANG_ENABLE_OBJC_ARC') else []), '-fobjc-weak']
    cstd, cxxstd = f'-std={s["GCC_C_LANGUAGE_STANDARD"] or "gnu11"}', f'-std={s["CLANG_CXX_LANGUAGE_STANDARD"] or "gnu++17"}'
    lang = {'.c': ['-x', 'c', cstd, *modules], '.m': ['-x', 'objective-c', cstd, *objc, *modules], '.cpp': ['-x', 'c++', cxxstd, '-stdlib=libc++'], '.S': ['-x', 'assembler-with-cpp']}
    n, objs, swift = Ninja(), [], [f for f, _ in srcs if f.suffix == '.swift']
    gen_h = obj / 'DerivedSources/DmIOS-Swift.h'
    if swift:
        if fl := next((fl for f, fl in srcs if f.suffix == '.swift' and fl), None): raise HostError(f'compiler flags on a Swift source are not supported: {fl}')
        o = obj / 'swift/DmIOS.o'; mac = plugins(root); bridge = s['SWIFT_OBJC_BRIDGING_HEADER']
        args = [usr / 'bin/swiftc', '-target', target, '-sdk', sdk, '-resource-dir', sres, '-swift-version', s['SWIFT_VERSION'].split('.')[0], '-O', '-wmo', '-parse-as-library', '-module-name', 'DmIOS',
                *(['-suppress-warnings'] if quiet else []), '-module-cache-path', obj / 'SwiftModuleCache', '-Xfrontend', '-enable-cross-import-overlays',
                *(['-external-plugin-path', f'{mac[0]}#{mac[1]}'] if mac else []), *(['-import-objc-header', project / bridge] if bridge else []), '-Xcc', '-resource-dir', '-Xcc', res,
                *(x for i in inc for x in ('-Xcc', i)), '-emit-objc-header', '-emit-objc-header-path', gen_h, '-c', *swift, '-o', o]
        n.add('run', [o, gen_h], f'CompileC {o} {len(swift)} Swift sources', args, [*swift, *headers(Path(d) for d in dirs)])   # one word the build's progress line counts
        objs.append(o)
    seen = set()
    for f, fl in srcs:
        if f.suffix == '.swift': continue
        o = obj / 'o' / (f.name + '.o')
        if o in seen: raise HostError(f'two sources are named {f.name}')
        seen.add(o); objs.append(o)
        src = keep_sections(f, obj / 'embed.S') if f == project / 'Gen/embed.S' else f
        args = [usr / 'bin/clang', *lang[f.suffix], *common, *inc, f'-I{gen_h.parent}', *s.words('OTHER_CFLAGS'), *fl, '-MMD', '-MF', f'{o}.d', '-c', src, '-o', o]
        n.add('cc', [o], f'CompileC {o} {f}', args, [src, *(incbins(f) if f.suffix == '.S' else [])], [gen_h] if swift else [])
    fw = [x for f in snap['frameworks'] for x in ('-framework', f)]
    filelist = obj / 'DmIOS.LinkFileList'; old = filelist.read_text(encoding='utf-8') if filelist.exists() else None
    if old != (new := '\n'.join(map(str, objs)) + '\n'): filelist.write_text(new, encoding='utf-8')
    lld = root / 'darwin/bin/ld64.lld'
    # clang's own runtime library for the device is Apple's, in the Xcode the SDK comes from; -headerpad leaves room for the load command of the signature codesign adds
    args = [usr / 'bin/clang++', f'--target={target}', '-isysroot', sdk, '-resource-dir', hostcfg.device_runtime(environ), f'--ld-path={lld}', '-fuse-ld=lld', '-stdlib=libc++', '-fobjc-link-runtime', '-filelist', filelist, '-o', exe,
            f'-L{sres / "iphoneos"}', f'-L{sdk / "usr/lib/swift"}', '-Wl,-rpath,/usr/lib/swift', '-Wl,-rpath,@executable_path/Frameworks', '-Wl,-headerpad,0x1000', '-Wl,-dead_strip', *fw, *s.words('OTHER_LDFLAGS')]
    n.add('run', [exe], f'Ld {exe} normal arm64', args, [*objs, filelist])
    return n.text()


# ---- The app folder ----
def icons(project, app, name):
    """The home-screen icon as the PNG files iOS takes without a compiled catalog, and their Info.plist keys. Only Apple's actool writes Assets.car"""
    if not name: return {}
    from PIL import Image   # pyright: ignore[reportMissingImports]
    src = project / f'Gen/Assets.xcassets/{name}.appiconset/icon.png'
    with Image.open(src) as im:
        im = im.convert('RGB')
        [im.resize((n, n), Image.Resampling.LANCZOS).save(app / f, 'PNG') for f, n in ICONS]
        (app / 'dm').mkdir(exist_ok=True)
        im.resize((512, 512), Image.Resampling.LANCZOS).save(app / 'dm/game_icon.png', 'PNG')
    primary = lambda *files: {'CFBundlePrimaryIcon': {'CFBundleIconFiles': list(files), 'UIPrerenderedIcon': False}}
    return {'CFBundleIcons': primary('AppIcon60x60'), 'CFBundleIcons~ipad': primary('AppIcon60x60', 'AppIcon76x76', 'AppIcon83.5x83.5')}


def info_plist(project, snap, s, icon_keys, versions):
    """Gen/Info.plist with its $(SETTINGS) resolved, and the keys Xcode adds to a device build. versions: (SDK version, SDK build, Xcode version, Xcode build)"""
    with open(project / snap['info'], 'rb') as f: d = plistlib.load(f)
    def walk(v) -> Any:
        if isinstance(v, str): return s.text(v)
        if isinstance(v, list): return [walk(x) for x in v]
        return {k: walk(x) for k, x in v.items()} if isinstance(v, dict) else v
    sdk, build, xcode, xbuild = versions; major, minor, patch = (*xcode.split('.'), '0', '0')[:3]
    return {**walk(d), 'CFBundleSupportedPlatforms': ['iPhoneOS'], 'MinimumOSVersion': s['IPHONEOS_DEPLOYMENT_TARGET'], 'UIDeviceFamily': [int(x) for x in s['TARGETED_DEVICE_FAMILY'].split(',')],
            'UIRequiredDeviceCapabilities': ['arm64'], 'DTPlatformName': 'iphoneos', 'DTPlatformVersion': sdk, 'DTPlatformBuild': build, 'DTSDKName': f'iphoneos{sdk}', 'DTSDKBuild': build,
            'DTXcode': f'{int(major):02}{minor}{patch}', 'DTXcodeBuild': xbuild, 'DTCompiler': 'com.apple.compilers.llvm.clang.1_0', **icon_keys}


def assemble(project, snap, s, app, exe, versions):
    """The app folder from its parts, made again on every build: a file that left the project does not stay in it"""
    tmp = app.with_name(app.name + '.partial'); shutil.rmtree(tmp, ignore_errors=True); tmp.mkdir(parents=True)
    for r in sources(project, snap)[1]: shutil.copytree(r, tmp / r.name)
    d = info_plist(project, snap, s, icons(project, tmp, s['ASSETCATALOG_COMPILER_APPICON_NAME']), versions)
    with open(tmp / 'Info.plist', 'wb') as f: plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
    (tmp / 'PkgInfo').write_text('APPL????', encoding='ascii')
    shutil.copy2(exe, tmp / d['CFBundleExecutable']); os.chmod(tmp / d['CFBundleExecutable'], 0o755)
    shutil.rmtree(app, ignore_errors=True); os.replace(tmp, app)


def check_executable(exe, sdk, minimum):
    import macho
    d = exe.read_bytes(); v = lambda x: tuple(int(n) for n in (x.split('.') + ['0'])[:2])
    if (got := macho.platform(d)) != (macho.PLATFORM_IOS, v(minimum), v(sdk)): raise HostError(f'{exe}: the linker made {got}, not an iOS {minimum} executable for SDK {sdk}')


VALUE = {'-project', '-scheme', '-configuration', '-destination', '-derivedDataPath', '-jobs'}

def parse(args):   # (options, settings) of an xcodebuild command line that builds
    opt, st, it = {}, {}, iter(args)
    for a in it:
        if a in VALUE: opt[a] = next(it, '')
        elif re.match(r'\w+=', a): k, v = a.split('=', 1); st[k] = v
        elif a == 'build': opt[a] = True
        elif a not in ('-quiet',): raise HostError(f'xcodebuild {a} is not supported on this host')
    if not opt.get('build') or opt.get('-destination') != 'generic/platform=iOS' or opt.get('-configuration') != 'Release': raise HostError('only a Release build for generic/platform=iOS is supported')
    if st.get('DM_COPY_GAME_RESOURCES') != 'NO': raise HostError('the resource phase runs on a Mac only: pass DM_COPY_GAME_RESOURCES=NO')
    if st.get('CODE_SIGNING_ALLOWED') != 'NO': raise HostError('only an unsigned build is supported (CODE_SIGNING_ALLOWED=NO)')
    return opt, st


def xcodebuild(args):
    import apple_tools
    opt, st = parse(args)
    project = Path(opt['-project']).resolve().parent if '-project' in opt else Path.cwd()
    try: snap = json.loads((project / SNAPSHOT).read_text(encoding='utf-8'))
    except FileNotFoundError: raise HostError(f'no {SNAPSHOT}: run xcodegen generate first') from None
    s = settings(snap, read_xcconfig((project / 'Gen/dm.xcconfig').read_text(encoding='utf-8')), st)
    obj, app = Path(s['CONFIGURATION_TEMP_DIR']) / 'DmIOS.build', Path(s['CONFIGURATION_BUILD_DIR']) / f'{s["PRODUCT_NAME"]}.app'
    exe = obj / s['EXECUTABLE_NAME']
    for d in ('o', 'swift', 'DerivedSources'): (obj / d).mkdir(parents=True, exist_ok=True)
    (obj / 'build.ninja').write_text(write_ninja(project, snap, s, obj, exe), encoding='utf-8')
    ninja = shutil.which('ninja')
    if not ninja: raise HostError('ninja is missing: run setup again')
    r = subprocess.run([ninja, '-C', str(obj), *(['-j', opt['-jobs']] if opt.get('-jobs') else []), str(exe)], env={**os.environ, 'NINJA_STATUS': ''})
    if r.returncode: print('error: ** BUILD FAILED **', file=sys.stderr); return 1
    sdk, ver, build = apple_tools.sdk_info('iphoneos')
    check_executable(exe, ver, s['IPHONEOS_DEPLOYMENT_TARGET'])
    print(f'ProcessInfoPlistFile {app}/Info.plist', flush=True)
    assemble(project, snap, s, app, exe, (ver, build, *apple_tools.xcode_version()))
    print('** BUILD SUCCEEDED **'); return 0
