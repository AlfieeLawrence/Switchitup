<#
.SYNOPSIS
  Builds a game's IPA on Windows, without a Mac: the Linux build in WSL2, with Apple's Metal compiler for Windows. docs/windows.md
.DESCRIPTION
  .\scripts\windows.ps1 setup [-Xcode <Xcode .xip>] [-Metal <folder>]   install or update everything (run again after each git pull that changes the tools)
  .\scripts\windows.ps1 doctor                                         check the installation
  .\scripts\windows.ps1 smoke                                          compile and link the whole app with made-up game code: needs no game and no keys
  .\scripts\windows.ps1 build <game folder> --keys <prod.keys> [...]   build the IPA; every further option goes to scripts/build_ipa_from_nsp.py
  .\scripts\windows.ps1 shell                                          a Linux shell in the build environment

  The build runs in a copy of this checkout inside WSL2 (~/gamestopad), brought to this checkout's current commit by every command. This folder itself is only read.
  Environment: GAMESTOPAD_WSL_DISTRO names another WSL2 distribution than Ubuntu-24.04.
#>
# No param block: PowerShell would take the builder's own options (-k, -o, --keys) for its parameters
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'   # wsl.exe writes UTF-16 otherwise, which PowerShell reads with a NUL after every letter
$Repo = Split-Path -Parent $PSScriptRoot
$Distro = if ($env:GAMESTOPAD_WSL_DISTRO) { $env:GAMESTOPAD_WSL_DISTRO } else { 'Ubuntu-24.04' }

function Stop-Build([string]$Message) { Write-Host "[RED] $Message" -ForegroundColor Red; exit 1 }

function ConvertTo-LinuxArgument([string]$Text) {   # C:\Games\x becomes C:/Games/x, which win.sh turns into the Linux path: a backslash does not survive every way through wsl.exe
    if ($Text -match '^(--[\w-]+=)?[A-Za-z]:[\\/]') { return $Text.Replace('\', '/') }
    if ($Text -match '^\.{1,2}([\\/]|$)' -and (Test-Path -LiteralPath $Text)) { return (Resolve-Path -LiteralPath $Text).ProviderPath.Replace('\', '/') }
    return $Text
}

# --exec: no shell in between, so spaces and brackets in names arrive as they are. Windows PowerShell 5.1 loses a double quote inside an argument and PowerShell 7 does not,
# so the sh lines below have none: IFS= and set -f keep an unquoted $1 or $@ whole
function Invoke-Linux([string[]]$Command) {
    & wsl.exe -d $Distro --cd '~' --exec @Command
    $script:Code = $LASTEXITCODE
}

function Test-Distro {
    $ErrorActionPreference = 'Continue'   # PowerShell 5.1 stops at a line on a redirected stderr otherwise
    return @(& wsl.exe --list --quiet 2>$null | ForEach-Object { $_.Trim() }) -contains $Distro
}

function Install-Distro {
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { Stop-Build 'WSL is not installed: run "wsl --install" in an administrator PowerShell, restart Windows, and run setup again' }
    if (Test-Distro) { return }
    Write-Host "== WSL2: installing $Distro. Choose a user name and a password when it asks; then type exit to come back here"
    & wsl.exe --install -d $Distro
    if (-not (Test-Distro)) { Stop-Build "$Distro is not installed yet: restart Windows if it asked for that, then run setup again" }
}

function Sync-Checkout {   # by a git bundle of this checkout's commit: works for a private repository without a login, and keeps Windows line endings out
    $head = & git -C $Repo rev-parse HEAD
    if ($LASTEXITCODE) { Stop-Build "$Repo is not a git checkout (clone the repository with git instead of downloading its ZIP)" }
    if (& git -C $Repo status --porcelain --untracked-files=no) { Write-Host 'note: uncommitted changes in this checkout are not part of the build (commit them to include them)' -ForegroundColor Yellow }
    $have = & wsl.exe -d $Distro --cd '~' --exec sh -c 'git -C gamestopad rev-parse HEAD 2>/dev/null || true'
    if ("$have".Trim() -eq $head) { return }
    Write-Host "== copying commit $($head.Substring(0, 12)) into WSL2 (~/gamestopad)"
    $bundle = Join-Path ([IO.Path]::GetTempPath()) "gamestopad-$PID.bundle"
    try {
        & git -C $Repo bundle create --quiet $bundle HEAD
        if ($LASTEXITCODE) { Stop-Build 'git bundle failed (a shallow clone? run git fetch --unshallow)' }
        $script = 'set -ef; IFS=; b=$(wslpath -u $1); [ -d gamestopad/.git ] || git init --quiet gamestopad; cd gamestopad; git fetch --quiet $b HEAD; git -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD'
        Invoke-Linux @('sh', '-c', $script, 'sync', $bundle.Replace('\', '/'))
        if ($Code) { Stop-Build 'the copy in WSL2 (~/gamestopad) could not be brought to this commit: it has changes of its own (see them with: .\scripts\windows.ps1 shell, then git status)' }
    } finally { Remove-Item -LiteralPath $bundle -ErrorAction SilentlyContinue }
}

$Action = if ($args.Count) { [string]$args[0] } else { '' }
$Rest = @(if ($args.Count -gt 1) { $args[1..($args.Count - 1)] | ForEach-Object { ConvertTo-LinuxArgument ([string]$_) } })
switch ($Action) {
    'setup' {
        $Rest = @($Rest | ForEach-Object { switch -Regex ($_) { '^-Xcode$' { '--xcode' } '^-Metal$' { '--metal' } default { $_ } } })
        Install-Distro
        Invoke-Linux @('sh', '-c', 'command -v git > /dev/null || { sudo apt-get update -q && sudo apt-get install -y -q git; }')
        if ($Code) { Stop-Build 'git could not be installed in WSL2' }
    }
    { $_ -in 'doctor', 'smoke', 'build', 'shell' } { if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue) -or -not (Test-Distro)) { Stop-Build "$Distro is not installed in WSL2: run .\scripts\windows.ps1 setup first" } }
    default { Get-Help $PSCommandPath; exit 2 }
}
Sync-Checkout
Invoke-Linux (@('sh', '-c', 'set -f; IFS=; exec $HOME/gamestopad/dm/tools/linux_host/win.sh $@', 'win', $Action) + $Rest)
exit $Code
