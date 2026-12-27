"""dm/tools/linux_host (Windows builds in WSL2, docs/windows.md): the stand-ins for Xcode's tools take what the build passes them and refuse the rest; the project file, the settings and
Info.plist come out as Xcode's; and, where setup.sh has installed the toolchain, a made-up project compiles, links and signs into an app. No Apple file is needed: the SDK here is made up."""
import contextlib
import io
import json
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / 'dm/tools/linux_host'
sys.path[:0] = [str(HOST), str(REPO / 'dm/gfx/tools'), str(REPO / 'dm/tools')]
import apple_tools
import build_app
import hostcfg
import macho

try: import yaml as _yaml   # noqa: F401  # pyright: ignore[reportMissingModuleSource]
except ImportError: YAML = False
else: YAML = True
ENV = {'DM_BUNDLE_ID': 'org.gamestopad.test', 'DM_DISPLAY_NAME': 'A: Game & "More"', 'DM_APP_CATEGORY': 'public.app-category.games', 'DM_SHOW_FPS': 'NO', 'DM_LANG': 'en-US', 'DM_APP_VERSION': '1.10',
       'DM_TEAM_ID': '', 'DM_SCHEME_NAME': 'Game'}
COMMAND = ['-project', 'DmIOS.xcodeproj', '-scheme', 'DmIOS', '-configuration', 'Release', '-destination', 'generic/platform=iOS', '-derivedDataPath', '/dd', 'CODE_SIGNING_ALLOWED=NO',
           'CODE_SIGNING_REQUIRED=NO', 'CODE_SIGN_IDENTITY=', 'DM_COPY_GAME_RESOURCES=NO', 'DM_XCODE_OUTPUT_ROOT=/dd', 'SYMROOT=/dd/Build/Products', 'OBJROOT=/dd/Build/Intermediates.noindex', 'build']


def out(f, *args):   # what f prints
    b = io.StringIO()
    with contextlib.redirect_stdout(b): rc = f(*args)
    return rc, b.getvalue()


def fake_xcode(root):
    """An Xcode.app with the files the stand-ins read, and text stubs of a few libraries; returns its path"""
    app = Path(root) / 'Xcode.app'; c = app / 'Contents'
    def put(p, b): p.parent.mkdir(parents=True, exist_ok=True); p.write_bytes(b if isinstance(b, bytes) else b.encode())
    def tbd(name, *syms): return ('--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-ios ]\n' +
                               f"install-name: '{name}'\nexports:\n  - targets: [ arm64-ios ]\n    symbols: [ {', '.join(syms)} ]\n...\n")
    put(c / 'version.plist', plistlib.dumps({'CFBundleShortVersionString': '27.2', 'ProductBuildVersion': '27C1'}))
    for n in ('iPhoneOS', 'MacOSX'):
        s = c / f'Developer/Platforms/{n}.platform/Developer/SDKs/{n}.sdk'
        put(s / 'SDKSettings.json', json.dumps({'Version': '27.2', 'CanonicalName': n.lower() + '27.2', 'MaximumDeploymentTarget': '27.2.99'}))
        put(s / 'System/Library/CoreServices/SystemVersion.plist', plistlib.dumps({'ProductBuildVersion': '24C1'}))
        put(s / 'usr/lib/libSystem.tbd', tbd('/usr/lib/libSystem.B.dylib', 'dyld_stub_binder', '_puts')); put(s / 'usr/lib/libobjc.tbd', tbd('/usr/lib/libobjc.A.dylib', '_objc_msgSend'))
        put(s / 'usr/lib/libc++.tbd', tbd('/usr/lib/libc++.1.dylib', '__Znwm'))
        for f in ('Photos', 'UIKit', 'Foundation'): put(s / f'System/Library/Frameworks/{f}.framework/{f}.tbd', tbd(f'/System/Library/Frameworks/{f}.framework/{f}', f'_{f}Symbol'))
    lib = c / 'Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib'; (lib / 'swift/iphoneos').mkdir(parents=True); (lib / 'clang/21/lib/darwin').mkdir(parents=True)
    return app


class Paths(unittest.TestCase):
    MNT = [('/mnt/c', 'C:')]

    def test_windows_names(self):
        w = lambda p: apple_tools.to_windows(p, 'interop', 'Ubuntu-24.04', self.MNT)
        self.assertEqual(w('/mnt/c/Program Files/x.metal'), 'C:/Program Files/x.metal')
        self.assertEqual(w('/home/a/x.metal'), '//wsl.localhost/Ubuntu-24.04/home/a/x.metal')
        self.assertEqual(w('/mnt/cc/x'), '//wsl.localhost/Ubuntu-24.04/mnt/cc/x')
        self.assertEqual(w('/mnt/c'), 'C:/')
        self.assertEqual(apple_tools.to_windows('/home/a/x', 'wine'), 'Z:/home/a/x')
        with self.assertRaises(hostcfg.HostError): apple_tools.to_windows('/home/a', 'interop')

    def test_mounts(self):
        text = 'C:\\134 /mnt/c 9p rw 0 0\nD: /mnt/my\\040disk drvfs rw 0 0\n/dev/sdc / ext4 rw 0 0\nnone /mnt/wsl tmpfs rw 0 0\ndrivers /usr/lib/wsl/drivers 9p ro 0 0\n'
        self.assertEqual(apple_tools.mounts(text), [('/mnt/my disk', 'D:'), ('/mnt/c', 'C:')])

    def test_every_metal_command_of_the_build(self):
        t = lambda *a: apple_tools.translate(a, lambda p: f'<{p}>')
        self.assertEqual(t('-c', '-O1', '-mios-version-min=26.0', '-fwrapv', '-isysroot', '/sdk', '-include-pch', 'p.pch', 'a.metal', '-o', 'a.air'),
                         ['-c', '-O1', '-mios-version-min=26.0', '-fwrapv', '-isysroot', '</sdk>', '-include-pch', '<p.pch>', '<a.metal>', '-o', '<a.air>'])
        self.assertEqual(t('-I/inc', '-fmodules-cache-path=/m', '-DX=/y', '-x', 'metal', '-', '-o', '-'), ['-I</inc>', '-fmodules-cache-path=</m>', '-DX=/y', '-x', 'metal', '-', '-o', '-'])
        self.assertEqual(t('--version'), ['--version'])
        with self.assertRaises(hostcfg.HostError): t('@list')


class Tools(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup); self.dir = Path(t.name)
        self.app = fake_xcode(self.dir); self.metal = self.dir / 'metal tools/bin'; self.metal.mkdir(parents=True)
        for n in ('metal', 'metallib'):   # stands for the Windows executable: prints its arguments, one a line
            (self.metal / f'{n}.exe').write_text('#!/bin/sh\nfor a in "$@"; do case $a in @*) echo "@file" ;; *) printf "%s\\n" "$a";; esac; done\n'); (self.metal / f'{n}.exe').chmod(0o755)
        env = {k: v for k, v in os.environ.items() if k != 'DEVELOPER_DIR'}
        p = mock.patch.dict(os.environ, {**env, 'GAMESTOPAD_HOST_DIR': str(self.dir / 'host'), 'WSL_DISTRO_NAME': 'U'}, clear=True); p.start(); self.addCleanup(p.stop)
        hostcfg.save({'xcode': self.app, 'metal': self.metal.parent, 'runner': 'interop'})

    def tool(self, *args): return subprocess.run([sys.executable, str(HOST / 'apple_tools.py'), *map(str, args)], capture_output=True, text=True)

    def test_xcrun(self):
        sdk = f'{self.app}/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk'
        self.assertEqual(self.tool('xcrun', '--sdk', 'iphoneos', '--show-sdk-path').stdout, sdk + '\n')
        self.assertEqual(self.tool('xcrun', '-sdk', 'iphoneos', '--show-sdk-version').stdout, '27.2\n')
        self.assertEqual(self.tool('xcrun', '-sdk', 'macosx', '--show-sdk-build-version').stdout, '24C1\n')
        self.assertEqual(self.tool('xcrun', '-sdk', 'macosx', '-f', 'metal').stdout, f'{HOST}/bin/metal\n')
        self.assertEqual(self.tool('xcodebuild', '-version').stdout, 'Xcode 27.2\nBuild version 27C1\n')
        self.assertEqual(self.tool('xcode-select', '-p').stdout, f'{self.app}/Contents/Developer\n')
        for bad in (('xcrun', '-sdk', 'watchos', '--show-sdk-path'), ('xcrun', '--toolchain', 'x', 'metal'), ('xcrun', '-sdk', 'iphoneos', 'metal-tt'), ('xcodebuild', '-list'), ('codesign', '--verify', 'x')):
            r = self.tool(*bad); self.assertEqual((r.returncode, 'error:' in r.stderr), (1, True), bad)

    @unittest.skipIf(sys.platform == 'darwin', 'the stand-ins are for Linux')
    def test_metal_through_windows(self):
        src = self.dir / 'a b.metal'; src.write_text('')
        unc = lambda p: f'//wsl.localhost/U{p}'
        r = self.tool('xcrun', '-sdk', 'iphoneos', 'metal', '-c', src, '-o', self.dir / 'a.air')
        sdk = f'{self.app}/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk'   # as the real xcrun passes it (SDKROOT): the library records the SDK's version
        self.assertEqual(r.stdout.splitlines(), ['-isysroot', unc(sdk), '-c', unc(src), '-o', unc(self.dir / 'a.air')], r.stderr)
        self.assertEqual(self.tool('xcrun', '-sdk', 'iphoneos', 'metal', '--version').stdout, '--version\n')
        r = self.tool('metallib', *[f'/shaders/{i:064}.air' for i in range(500)], '-o', '/x')   # more than a Windows command line holds
        self.assertEqual(r.stdout, '@file\n', r.stderr)

    @unittest.skipIf(sys.platform == 'darwin', 'the stand-ins are for Linux')
    def test_metal_output_through_the_windows_drive(self):
        scratch = self.dir / 'temp'; scratch.mkdir(); hostcfg.save({'scratch': scratch})
        exe = self.metal / 'metallib.exe'   # writes to the path it is given, as the Windows tool sees it
        exe.write_text('#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done\nf=${2#//wsl.localhost/U}; echo "$f"; printf MTLB > "$f"; exit ${FAIL:-0}\n'); exe.chmod(0o755)
        lib = self.dir / 'x.metallib'
        r = self.tool('metallib', '/a.air', '-o', lib)
        self.assertEqual((r.returncode, lib.read_bytes(), Path(r.stdout.strip()).name, list(scratch.iterdir())), (0, b'MTLB', 'x.metallib', []), r.stderr)
        self.assertTrue(r.stdout.startswith(str(scratch)))
        lib.unlink()
        with mock.patch.dict(os.environ, {'FAIL': '1'}): self.assertEqual((self.tool('metallib', '/a.air', '-o', lib).returncode, lib.exists()), (1, False))

    def test_unconfigured(self):
        with mock.patch.dict(os.environ, {'GAMESTOPAD_HOST_DIR': str(self.dir / 'none')}):
            for a, want in ((('xcrun', '-sdk', 'iphoneos', '--show-sdk-path'), 'no Xcode'), (('metal', '--version'), 'no Metal compiler')):
                r = self.tool(*a); self.assertEqual(r.returncode, 1); self.assertIn(want, r.stderr); self.assertNotIn('Traceback', r.stderr)

    def test_plists(self):
        p = self.dir / 'Info.plist'; p.write_bytes(plistlib.dumps({'CFBundleExecutable': 'DmIOS'}))
        for a in (('-replace', 'DMTitleID', '-string', '0100', '--', p), ('-replace', 'MetalCaptureEnabled', '-bool', 'true', '--', p)): self.assertEqual(self.tool('plutil', *a).returncode, 0)
        self.assertEqual(plistlib.loads(p.read_bytes()), {'CFBundleExecutable': 'DmIOS', 'DMTitleID': '0100', 'MetalCaptureEnabled': True})
        self.assertEqual(self.tool('PlistBuddy', '-c', 'Print :CFBundleExecutable', p).stdout, 'DmIOS\n')
        self.assertEqual(json.loads(self.tool('plutil', '-convert', 'json', '-o', '-', p).stdout)['DMTitleID'], '0100')
        self.assertEqual(self.tool('PlistBuddy', '-c', 'Print :None', p).returncode, 1)
        self.assertEqual(self.tool('plutil', '-remove', 'a', p).returncode, 1)

    def test_sips(self):
        try: from PIL import Image   # pyright: ignore[reportMissingImports]
        except ImportError: self.skipTest('Pillow is not installed')
        src, png = self.dir / 'icon.jpg', self.dir / 'icon.png'; im = Image.new('RGB', (300, 200), 'red'); im.paste('blue', (50, 0, 250, 200)); im.save(src)
        self.assertRegex(self.tool('sips', '-g', 'pixelWidth', '-g', 'pixelHeight', src).stdout, r'pixelWidth: 300\n\s+pixelHeight: 200')
        self.assertEqual(self.tool('sips', '-s', 'format', 'png', '-c', 200, 200, src, '--out', png).returncode, 0)
        self.assertEqual(self.tool('sips', '-z', 1024, 1024, png).returncode, 0)
        with Image.open(png) as i:
            self.assertEqual((i.format, i.size), ('PNG', (1024, 1024))); r, _, b = i.convert('RGB').crop((20, 512, 21, 513)).tobytes(); self.assertTrue(b > 200 > 60 > r)   # the centre square, not a stretched picture
        src.write_text('not an image'); r = self.tool('sips', '-s', 'format', 'png', src, '--out', png); self.assertEqual(r.returncode, 1); self.assertNotIn('Traceback', r.stderr)


class Project(unittest.TestCase):
    def setUp(self):
        if not YAML: self.skipTest('PyYAML is not installed (dm/tools/linux_host/requirements.txt)')
        t = tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup); self.dir = Path(t.name); (self.dir / 'Gen').mkdir()
        (self.dir / 'project.yml').write_text((REPO / 'dm/ios/project.yml').read_text(encoding='utf-8'), encoding='utf-8')

    def test_project_file(self):   # the repository's own project.yml is one this host builds
        snap = build_app.generate(self.dir, ENV)
        self.assertEqual((snap['name'], snap['deployment'], snap['frameworks']), ('DmIOS', '26.0', ['Photos']))
        info = plistlib.loads((self.dir / 'Gen/Info.plist').read_bytes())
        self.assertEqual((info['CFBundleDisplayName'], info['DMShowFPS'], info['UIFileSharingEnabled'], info['UILaunchScreen']), (ENV['DM_DISPLAY_NAME'], 'NO', True, {}))
        s = build_app.settings(snap, build_app.read_xcconfig('OTHER_CFLAGS = $(inherited) -DA -DB="x y"\nDM_FRAMEWORKS = -framework UIKit\nOTHER_LDFLAGS = $(inherited) $(DM_FRAMEWORKS) -Wl,-x\n'),
                               build_app.parse(COMMAND)[1])
        self.assertEqual(s.words('OTHER_CFLAGS'), ['-DA', '-DB=x y', '-mcpu=apple-m1'])
        self.assertEqual(s.words('OTHER_LDFLAGS'), ['-framework', 'UIKit', '-Wl,-x'])
        self.assertEqual(s['CONFIGURATION_BUILD_DIR'], '/dd/Build/Products/Release-iphoneos')
        self.assertEqual((s['CURRENT_PROJECT_VERSION'], s['GCC_WARN_INHIBIT_ALL_WARNINGS'], s['ASSETCATALOG_COMPILER_APPICON_NAME']), ('1.10', 'YES', ''))
        d = build_app.info_plist(self.dir, snap, s, {}, ('27.2', '24C1', '27.2', '27C1'))
        self.assertEqual({k: d[k] for k in ('CFBundleExecutable', 'CFBundleIdentifier', 'CFBundleShortVersionString', 'MinimumOSVersion', 'UIDeviceFamily', 'DTXcode', 'DTSDKName')},
                         {'CFBundleExecutable': 'DmIOS', 'CFBundleIdentifier': 'org.gamestopad.test', 'CFBundleShortVersionString': '1.10', 'MinimumOSVersion': '26.0', 'UIDeviceFamily': [1, 2],
                          'DTXcode': '2720', 'DTSDKName': 'iphoneos27.2'})
        self.assertNotIn('$(', repr(d))

    def test_refusals(self):
        snap = build_app.generate(self.dir, ENV)
        with self.assertRaisesRegex(hostcfg.HostError, 'NEW_SETTING'): build_app.settings(snap, {'NEW_SETTING': '1'}, {})
        with self.assertRaises(hostcfg.HostError): build_app.read_xcconfig('A = 1\nA = 2\n')
        for bad in ([a for a in COMMAND if not a.startswith('DM_COPY')], [a for a in COMMAND if not a.startswith('CODE_SIGNING_ALLOWED')], [*COMMAND, 'test'], ['-scheme', 'x', 'archive']):
            with self.assertRaises(hostcfg.HostError): build_app.parse(bad)
        (self.dir / 'Gen/src').mkdir(); (self.dir / 'Gen/src/a.rs').write_text('')
        with self.assertRaisesRegex(hostcfg.HostError, r'a\.rs'): build_app.sources(self.dir, {'sources': [{'path': 'Gen/src'}]})

    def test_embedded_code_is_an_input(self):   # a game built again into the same folder: embed.S is the same text, the code it includes is not
        s = self.dir / 'embed.S'; s.write_text('    .section __TEXT,__a\n    .incbin "/w/main.patched.bin", 0x0, 0x4000\n    .incbin "/w/x.idx"\n')
        self.assertEqual(build_app.incbins(s), ['/w/main.patched.bin', '/w/x.idx'])


class Builder(unittest.TestCase):   # the parts of the build outside linux_host that know this host
    def test_mac_only_options(self):
        sys.path.insert(0, str(REPO / 'scripts')); import build_ipa_from_nsp as nsp
        nsp.check_linux_options('ios', False, ''); nsp.check_linux_options('ios', False, 'none')
        for a in (('mac', False, ''), ('mac-app', False, ''), ('ios', True, ''), ('ios', False, 'g18p')):
            with self.assertRaises(nsp.BuildError): nsp.check_linux_options(*a)

    def test_locked_tools_by_source(self):
        import tool_lock
        want = {'dmsh_xlate': 'mac', 'xlate_source': 's', 'spirv-cross': 'mac2'}; pin = '41c2648c7d1d45b9c97922af2f6ad75e26802c29'
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / 'build.sh'; p.write_text(f'COMMIT={pin}   # x\n')
            def check(rev, src='s'):
                with mock.patch.object(tool_lock, 'PIN', str(p)), mock.patch.object(tool_lock.subprocess, 'run', return_value=mock.Mock(stdout='', stderr=f'Revision:\nGit commit: {rev} Timestamp: x\n')):
                    return tool_lock.foreign_tools(want, {'dmsh_xlate': 'linux', 'xlate_source': src, 'spirv-cross': 'linux2'})
            self.assertEqual(check(pin[:7]), {'dmsh_xlate': 'mac', 'spirv-cross': 'mac2'})
            self.assertNotIn('dmsh_xlate', check(pin[:7], 'other')); self.assertIn('not the pinned', check('1234567')['spirv-cross'])


SOURCES = {   # what the real project has: C, Objective-C with ARC, C++, assembly with the game's code, and main.c under its own flags; no system header, as the SDK here has none
    'Gen/src/a.c': 'extern int puts(const char *); int a(void) { return puts(NAME); }\n', 'Gen/src/b.m': '#if !__has_feature(objc_arc)\n#error no ARC\n#endif\nint b(void) { return 2; }\n',
    'Gen/src/c.cpp': 'template <class T> T twice(T x) { return x + x; }\nextern "C" int c() { return twice(3); }\n',
    'Gen/main/main.c': 'extern int a(void), b(void), c(void); extern const char code[];\nint main(void) { return a() + b() + c() + code[0]; }\n',
    'Sources/start.m': 'extern int dm_main(void); int main(void) { return dm_main(); }\n', 'Sources/Info.plist': 'left out\n', 'Gen/dm/table.tsv': 'a\tb\n'}


class App(unittest.TestCase):
    """xcodegen, xcodebuild and codesign on a made-up project, with the real compiler, linker and signer"""
    def setUp(self):
        self.real = hostcfg.root()
        if not (self.real / 'darwin/bin/ld64.lld').is_file() or not YAML: self.skipTest('the Linux host is not set up (dm/tools/linux_host/setup.sh)')
        t = tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup); self.dir = Path(t.name); self.p = self.dir / 'pro ject'
        h = self.dir / 'host'; h.mkdir()
        for n in ('swift', 'darwin', 'bin'): (h / n).symlink_to(self.real / n)
        self.env = {**os.environ, **ENV, 'GAMESTOPAD_HOST_DIR': str(h), 'GAMESTOPAD_PYTHON': sys.executable, 'PATH': f'{HOST}/bin:{os.environ["PATH"]}'}; self.env.pop('DEVELOPER_DIR', None)
        hostcfg.save({'xcode': fake_xcode(self.dir)}, self.env)
        for n, text in SOURCES.items(): (self.p / n).parent.mkdir(parents=True, exist_ok=True); (self.p / n).write_text(text)
        (self.dir / 'code.bin').write_bytes(b'\x01' * 0x4000)
        (self.p / 'Gen/embed.S').write_text(f'    .section __TEXT,__dmmainx0\n    .p2align 14\n    .globl _code\n_code:\n    .incbin "{self.dir}/code.bin"\n    .section __DMmainW,__img\n    .p2align 14\n    .incbin "{self.dir}/code.bin"\n    .section __DATA,__dmtab\n    .quad 7\n')
        (self.p / 'project.yml').write_text((REPO / 'dm/ios/project.yml').read_text(encoding='utf-8').replace('SWIFT_OBJC_BRIDGING_HEADER: Sources/DmIOS-Bridging-Header.h', 'SWIFT_VERSION: "5.0"', 1)
                                            .replace('SWIFT_VERSION: "5.0"  ', 'ENABLE_BITCODE: NO  ', 1), encoding='utf-8')
        (self.p / 'Gen/dm.xcconfig').write_text('HEADER_SEARCH_PATHS = $(inherited) "/none"\nOTHER_CFLAGS = $(inherited) -DNAME=\'"n a"\'\nDM_FRAMEWORKS = -framework UIKit\n'
                                               'OTHER_LDFLAGS = $(inherited) $(DM_FRAMEWORKS) -Wl,-segprot,__DMmainW,rw,rw\nDM_APPICON = AppIcon\n')

    def run_tool(self, *args): return subprocess.run(list(map(str, args)), cwd=self.p, env=self.env, capture_output=True, text=True)

    def test_build(self):
        try: from PIL import Image   # pyright: ignore[reportMissingImports]
        except ImportError: self.skipTest('Pillow is not installed')
        icon = self.p / 'Gen/Assets.xcassets/AppIcon.appiconset/icon.png'; icon.parent.mkdir(parents=True); Image.new('RGBA', (1024, 1024), 'red').save(icon)
        r = self.run_tool('xcodegen', 'generate', '-q'); self.assertEqual(r.returncode, 0, r.stderr)
        dd = self.dir / 'dd'; cmd = ['xcodebuild', *[a.replace('/dd', str(dd)) for a in COMMAND]]
        r = self.run_tool(*cmd); self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(sum(l.startswith('CompileC ') for l in r.stdout.splitlines()), 6, r.stdout)   # what the builder's progress line counts
        app = dd / 'Build/Products/Release-iphoneos/DmIOS.app'; exe = app / 'DmIOS'
        self.assertEqual({p.name for p in app.iterdir()}, {'DmIOS', 'Info.plist', 'PkgInfo', 'dm', *(f for f, _ in build_app.ICONS)})
        d = exe.read_bytes(); segs = macho.segments(d)
        self.assertEqual(macho.platform(d), (macho.PLATFORM_IOS, (26, 0), (27, 2)))
        self.assertEqual((segs['__DMmainW'].maxprot, segs['__DMmainW'].initprot), (3, 3)); self.assertEqual([n for n, s in segs.items() if s.maxprot & 4], ['__TEXT'])
        addr, size, off = segs['__TEXT'].sections['__dmmainx0']; self.assertEqual((addr % 0x4000, size, d[off:off + 4]), (0, 0x4000, b'\x01' * 4))
        # Nothing in the project refers to these two by a symbol, as the loader finds the game's sections by name: they must outlive -dead_strip
        self.assertEqual((segs['__DMmainW'].sections['__img'][1], segs['__DATA'].sections['__dmtab'][1]), (0x4000, 8))
        ent = self.dir / 'e.plist'; ent.write_bytes(plistlib.dumps({'com.apple.developer.kernel.increased-memory-limit': True}))
        r = self.run_tool('codesign', '--force', '--sign', '-', '--entitlements', ent, exe); self.assertEqual(r.returncode, 0, r.stderr)
        r = self.run_tool('codesign', '-d', '--entitlements', '-', exe); self.assertEqual(plistlib.loads(r.stdout.encode()), {'com.apple.developer.kernel.increased-memory-limit': True})
        # The same project with other game code: only the assembly is compiled again, and the app carries the new code, unsigned
        (self.dir / 'code.bin').write_bytes(b'\x02' * 0x4000); r = self.run_tool(*cmd); self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual([l.split('/')[-1] for l in r.stdout.splitlines() if l.startswith('CompileC ')], ['embed.S'])
        d = exe.read_bytes(); self.assertEqual(d[off:off + 4], b'\x02' * 4); self.assertIsNone(macho.entitlements(d))
        (self.p / 'Gen/src/a.c').write_text('int a(void) { return missing; }\n'); r = self.run_tool(*cmd)
        self.assertNotEqual(r.returncode, 0); self.assertIn('error: use of undeclared identifier', r.stdout + r.stderr)


class MachO(unittest.TestCase):
    def test_damaged(self):
        for d in (b'', b'\0' * 64, struct.pack('<8I', macho.MAGIC, 0x0100000C, 0, 2, 1, 8, 0, 0) + b'\0' * 8):
            with self.assertRaises(ValueError): macho.segments(d)


if __name__ == '__main__': unittest.main()
