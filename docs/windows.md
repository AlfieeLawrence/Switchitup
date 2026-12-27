# Build on Windows

You can build a game's IPA on a Windows PC without a Mac. The build runs in WSL2 (Ubuntu), compiles the shaders with Apple's own Metal compiler for Windows, and compiles the app with open-source Swift, clang and LLD against the iOS SDK from your Xcode download. The result is the same kind of unsigned IPA as a Mac makes, which you [install with a sideloading tool](../README.md#install).

This path is new. The Mac stays the reference: some games still [need one](#what-still-needs-a-mac), and Apple's current Metal compiler for Windows is older than the tested one ([The Metal compiler's version](#the-metal-compilers-version)).

## What you need

- Windows 10 or 11 on an x86_64 PC with WSL2, and Git for Windows.
- Free disk space: about 15 GB for the tools, 15 GB more while Xcode is unpacked, and two to three times the size of the game for a build.
- Two downloads that need an Apple Account. They are Apple's software under Apple's terms, so read those for use away from a Mac. Keep both files out of the repository.
  - **Xcode 27.2** as a `.xip` file, from [Apple's downloads](https://developer.apple.com/download/all/).
  - **Metal Developer Tools for Windows**, from [the same page](https://developer.apple.com/download/all/). Run its installer and keep the default folder.
- The game's files and `prod.keys`, as on a Mac.

## Set up

In PowerShell, in your clone of this repository:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\windows.ps1 setup -Xcode C:\Users\you\Downloads\Xcode_27.2.xip
```

The first run installs Ubuntu 24.04 in WSL2 if it is missing. Choose a Linux user name and password when it asks, type `exit` when you get a Linux prompt, and setup goes on. It asks for that password once more, to install packages. The whole setup takes a while: it downloads about 1.5 GB, unpacks Xcode and builds three tools from source.

Setup ends with a check of every part. Repeat the check at any time:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\windows.ps1 doctor
```

Then compile and link the whole app with made-up game code. This needs no game and no keys, and shows that the SDK, the compilers and the Metal tools work together:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\windows.ps1 smoke
```

Run `setup` again after a `git pull`. It keeps what is current, and needs `-Xcode` only for another Xcode.

## Build a game

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\windows.ps1 build C:\Games\MyGame --keys C:\Games\prod.keys --allow-other-metal
```

The IPA appears in the game's folder. Every option after the folder goes to `scripts/build_ipa_from_nsp.py` ([The packing script in detail](development.md#the-packing-script-in-detail)); Windows paths are converted. `--allow-other-metal` is needed while your Metal compiler is below the tested minimum.

- The build runs in a copy of your clone, `~/gamestopad` in WSL2, which every command brings to your clone's current commit. Your clone is only read. Changes you have not committed are not in the build.
- Extracted game files and shaders stay in `~/gamestopad-builds` in WSL2, because Windows drives are slow from there. `--build-root` or `--work-dir` names another place.
- `scripts\windows.ps1 shell` opens a Linux shell with the build environment.
- `GAMESTOPAD_WSL_DISTRO` names another WSL2 distribution than `Ubuntu-24.04`.

Shaders take longer than on a Mac, since each one starts a Windows program from WSL2. They are kept, so a second build of the same game is much shorter.

## The Metal compiler's version

The project requires Metal 32023.920 (Xcode 27.0) and is tested with 32023.922. Metal Developer Tools 6.2 for Windows contain 32023.850. Such a build stops with a message that names both versions, unless you pass `--allow-other-metal`. Then some shaders may fail to compile or draw wrong graphics, and that is not a bug of the game's profile. Install newer Metal Developer Tools for Windows when Apple releases them, run `setup`, and leave the option out once `doctor` stops mentioning it.

## What still needs a Mac

- **Games that must run once during the build.** For some games the build boots the game in the Mac host to capture shaders, decoded assets or code that only exist at run time. That host runs the game's own arm64 code on Apple silicon. Such a build stops with a message that names this section. Most new games without a [profile](../dm/games/README.md) can be built, but the memory check that also boots the game is skipped, so the size of the heap is a guess.
- `--platform mac` and `--platform mac-app`, `--prepare-xcode`, and pipeline archives (`--gpu`). Without an archive the device builds its pipelines on the first start.
- Tests that run the graphics layer, and updating `dmsh_chain.lock`.

## Differences in the app

- The home-screen icon is stored as PNG files, since only Apple's `actool` compiles an asset catalog.
- The text fonts that stand in for the console's are cut from the Windows fonts Yu Gothic, Microsoft YaHei, Microsoft JhengHei and Malgun Gothic instead of Arial Unicode. `STD_FONT` names others, separated by `:`.

## Without Windows

The same tools work on Ubuntu 24.04 on an x86_64 PC, with Wine for the Metal tools: run `dm/tools/linux_host/setup.sh --wine --metal <folder> --xcode <file>`, then `source dm/tools/linux_host/env.sh` and use `scripts/build_ipa_from_nsp.py` as usual. This variant is untested.

## How it works

`dm/tools/linux_host/bin` holds stand-ins for the Xcode commands the build calls (`xcrun`, `xcodebuild`, `xcodegen`, `codesign`, `plutil`, `PlistBuddy`, `sips`, `metal`, `metallib`). They are on `PATH` only in this environment, so a Mac build never sees them, and each refuses an option it does not know.

| File | What it does |
| --- | --- |
| `scripts/windows.ps1` | Installs the distribution, copies the commit into WSL2 and runs `win.sh` there |
| `setup.sh`, `env.sh`, `doctor.py` | Install, load and check the tools in `~/.local/share/gamestopad` |
| `apple_tools.py` | The stand-ins; runs `metal.exe` and `metallib.exe` with their paths translated |
| `build_app.py` | Reads `dm/ios/project.yml` and `Gen/dm.xcconfig`, and builds the app with Ninja |

The translator, the extractor and SPIRV-Cross are built from the sources and the commit in the repository. `tool_lock.py` compares those instead of the hashes of the Mac executables.
