#Requires -Version 5.1
<#
.SYNOPSIS
    Validate the QNX SDP 8.0 cross-build environment on native Windows.

.DESCRIPTION
    Finds a Windows QNX SDP 8.0 installation (qnxsdp-env.bat), derives the
    environment its batch file would export directly in PowerShell, adds a QEMU
    install to PATH when qemu-system-x86_64.exe is not already there, and checks
    QNX_HOST, QNX_TARGET, `qcc.exe -V`, mkqnximage, make and
    qemu-system-x86_64.exe.

    Nothing is run through cmd.exe: Windows PowerShell 5.1 strips the inner
    quotes of `cmd.exe /d /s /c "call "<bat>" ... set"`, which silently leaves
    the .bat unexecuted, so the variables are computed from the install root
    instead. license-env.bat, when present, is parsed - never executed.

    When QNX_HOST and QNX_TARGET already point at existing directories the setup
    is skipped, so running this script again (as smoke-test.ps1 does in its
    second step) changes nothing.

    Dot-source it (note the leading dot) to keep the environment in your shell
    for later commands:

        . .\scripts\win\verify-env.ps1
        make

    Run it as a script to get an exit status only.

.PARAMETER Strict
    Fail when qemu-system-x86_64.exe is missing.

.PARAMETER DryRun
    Report what would be set and checked without changing the environment or
    running any tool.

.EXAMPLE
    . .\scripts\win\verify-env.ps1 -Strict

.EXAMPLE
    .\scripts\win\verify-env.ps1            # exit status only

.NOTES
    Exit codes:
      0  environment is ready
      1  QNX SDP 8.0 not found
      2  SDK found but the environment is incomplete
      3  cross-compiler (qcc / ntox86_64-gcc) not usable
      4  qemu-system-x86_64.exe missing (reported by -Strict only)
#>
[CmdletBinding()]
param(
    [switch]$Strict,
    [switch]$DryRun
)

# Native tools report failure through exit codes, not terminating errors.
$ErrorActionPreference = 'Continue'

$script:DotSourced = ($MyInvocation.InvocationName -eq '.')
$script:RepoRoot   = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

function Write-Ok   { param([string]$Message) Write-Host ("  [ OK ]   {0}" -f $Message) }
function Write-Info { param([string]$Message) Write-Host ("  [INFO]   {0}" -f $Message) }
function Write-Warn { param([string]$Message) Write-Host ("  [WARN]   {0}" -f $Message) -ForegroundColor Yellow }
function Write-Fail { param([string]$Message) Write-Host ("  [FAIL]   {0}" -f $Message) -ForegroundColor Red }
function Write-Dry  { param([string]$Message) Write-Host ("  [DRY ]   {0}" -f $Message) }

function Get-Shown {
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '<unset>' }
    return $Value
}

function Write-InstallHelp {
    Write-Host @'

           QNX SDP 8.0 is required but was not found on this machine.
           Install "QNX Software Development Platform 8.0" for Windows so that
           qnxsdp-env.bat exists at one of:

             %USERPROFILE%\qnx800\qnxsdp-env.bat     <- default install location
             C:\qnx800\qnxsdp-env.bat
             D:\qnx800\qnxsdp-env.bat

           Installed somewhere else? Point QNX_SDP_ROOT at the directory that
           holds qnxsdp-env.bat:

             $env:QNX_SDP_ROOT = 'E:\qnx800'
             . .\scripts\win\verify-env.ps1

           Then confirm the ready state with:
             .\scripts\win\verify-env.ps1 -Strict
'@ -ForegroundColor Yellow
}

# Locate the SDK root: $env:QNX_SDP_ROOT, $env:USERPROFILE\qnx800, C:\qnx800,
# D:\qnx800, then a couple of other common install locations.
function Find-QnxSdk {
    $candidates = New-Object System.Collections.Generic.List[string]

    if ($env:QNX_SDP_ENV)  { $candidates.Add((Split-Path -Parent $env:QNX_SDP_ENV)) }
    if ($env:QNX_SDP_ROOT) { $candidates.Add($env:QNX_SDP_ROOT) }
    if ($env:QNX_SDP_DIR)  { $candidates.Add($env:QNX_SDP_DIR) }
    # An already-active environment names the install root indirectly:
    # QNX_TARGET is <root>\target\qnx800, so two levels up holds qnxsdp-env.bat.
    if ($env:QNX_TARGET)   { $candidates.Add((Split-Path -Parent (Split-Path -Parent $env:QNX_TARGET))) }
    if ($env:USERPROFILE)  { $candidates.Add((Join-Path $env:USERPROFILE 'qnx800')) }

    foreach ($path in @('C:\qnx800', 'D:\qnx800', 'C:\QNX\qnx800', 'D:\QNX\qnx800', 'C:\Program Files\qnx800')) {
        $candidates.Add($path)
    }

    foreach ($dir in $candidates) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        if (Test-Path -LiteralPath (Join-Path $dir 'qnxsdp-env.bat') -PathType Leaf) { return $dir }
    }
    return $null
}

# Configure the QNX SDP 8.0 environment directly in PowerShell.
#
# The stock qnxsdp-env.bat exports a pure function of the install root, so it is
# reproduced here instead of being handed to cmd.exe. That avoids the Windows
# PowerShell 5.1 bug where the inner quotes of
#     cmd.exe /d /s /c "call "<bat>" >nul 2>&1 & set"
# are stripped before cmd.exe sees them, so the .bat is never executed and every
# variable stays unset. No subprocess is started from here at all.
function Set-QnxEnvironment {
    param([Parameter(Mandatory = $true)][string]$SdkRoot)

    $qnxBase = ($SdkRoot -replace '\\', '/').TrimEnd('/')
    $hostDir = "$qnxBase/host/win64/x86_64"

    # SDP 8.0 installs name the target directory after the version
    # (target\qnx800). Keep the unversioned layout when it is the real one, but
    # never point QNX_TARGET at a directory that does not exist.
    $target = "$qnxBase/target/qnx"
    if (-not (Test-Path -LiteralPath $target -PathType Container)) {
        $versioned = Get-ChildItem -LiteralPath "$qnxBase/target" -Directory -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -like 'qnx*' } |
                     Sort-Object Name |
                     Select-Object -First 1
        if ($versioned) {
            $target = ($versioned.FullName -replace '\\', '/')
            Write-Info "QNX target directory is $target (there is no $qnxBase/target/qnx)"
        }
    }

    $configuration = if ($env:USERPROFILE) { "$env:USERPROFILE\.qnx" } else { '' }

    $settings = [ordered]@{
        QNX_BASE                    = $qnxBase
        QNX_TARGET                  = $target
        QNX_HOST                    = $hostDir
        QNX_CONFIGURATION_EXCLUSIVE = $configuration
        QNX_CONFIGURATION           = $configuration
        MAKEFLAGS                   = "-I$target/usr/include"
        PYTHONDONTWRITEBYTECODE     = '1'
        TMPDIR                      = $env:TEMP
    }

    foreach ($name in $settings.Keys) {
        $value = [string]$settings[$name]
        if ([string]::IsNullOrWhiteSpace($value)) {
            Write-Warn "$name not set - this machine has no value for it"
            continue
        }
        [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        Set-Item -LiteralPath "env:$name" -Value $value
        Write-Info "$name=$value"
    }

    # --- host tools on PATH -------------------------------------------------
    $pathDirs = @("$hostDir/usr/bin", "$qnxBase/host/common/bin")
    $missing  = @($pathDirs | Where-Object { ($env:PATH -split ';') -notcontains $_ })
    if ($missing.Count -gt 0) {
        $entry    = $missing -join ';'
        $env:PATH = "$entry;$env:PATH"
        [Environment]::SetEnvironmentVariable('PATH', $env:PATH, 'Process')
        Write-Info "PATH prepended with $entry"
    } else {
        Write-Info 'PATH already contains the QNX host tools'
    }

    # --- license-env.bat: parsed, never executed ----------------------------
    $licenseEnv = Join-Path $SdkRoot 'license-env.bat'
    if (Test-Path -LiteralPath $licenseEnv -PathType Leaf) {
        $count = 0
        foreach ($line in (Get-Content -LiteralPath $licenseEnv -ErrorAction SilentlyContinue)) {
            if ($line -notmatch '^\s*@?set\s+"?([A-Za-z_][A-Za-z0-9_]*)=(.*?)"?\s*$') { continue }
            $name  = $Matches[1]
            $value = $Matches[2]
            if ($value -match '%') {
                Write-Warn "skipping $name from license-env.bat - its value still contains %VAR% references"
                continue
            }
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
            Set-Item -LiteralPath "env:$name" -Value $value
            # Name only: these values can be license keys or key paths.
            Write-Info "license-env.bat: $name"
            $count++
        }
        Write-Info "applied $count variable(s) from $licenseEnv"
    }

    return [bool]($env:QNX_HOST -and $env:QNX_TARGET)
}

function Resolve-Qemu {
    foreach ($name in @('qemu-system-x86_64.exe', 'qemu-system-x86_64')) {
        $command = Get-Command $name -ErrorAction SilentlyContinue
        if ($command) { return $command.Source }
    }

    $dirs = New-Object System.Collections.Generic.List[string]
    if ($env:ProgramFiles)        { $dirs.Add((Join-Path $env:ProgramFiles 'qemu')) }
    if (${env:ProgramFiles(x86)}) { $dirs.Add((Join-Path ${env:ProgramFiles(x86)} 'qemu')) }
    if ($env:USERPROFILE)         { $dirs.Add((Join-Path $env:USERPROFILE 'qemu')) }
    $dirs.Add('C:\qemu')

    foreach ($dir in $dirs) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        $exe = Join-Path $dir 'qemu-system-x86_64.exe'
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { continue }
        if (-not (($env:PATH -split ';') -contains $dir)) {
            $env:PATH = '{0};{1}' -f $dir, $env:PATH
            Write-Info "added to PATH for this session: $dir"
        }
        return $exe
    }
    return $null
}

function Resolve-Mkqnximage {
    foreach ($name in @('mkqnximage.exe', 'mkqnximage')) {
        $command = Get-Command $name -ErrorAction SilentlyContinue
        if ($command) { return $command.Source }
    }
    if ($env:QNX_HOST) {
        foreach ($rel in @('usr\bin\mkqnximage.exe', 'usr\bin\mkqnximage', 'bin\mkqnximage.exe')) {
            $path = Join-Path $env:QNX_HOST $rel
            if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        }
    }
    return $null
}

function Find-QnxImage {
    if ($env:QNX_IMAGE_PATH -and (Test-Path -LiteralPath $env:QNX_IMAGE_PATH -PathType Leaf)) {
        return $env:QNX_IMAGE_PATH
    }
    $dirs = New-Object System.Collections.Generic.List[string]
    if ($script:RepoRoot) { $dirs.Add((Join-Path $script:RepoRoot 'images')) }
    if ($env:QNX_SDP_ROOT) { $dirs.Add($env:QNX_SDP_ROOT) }

    foreach ($dir in $dirs) {
        if ([string]::IsNullOrWhiteSpace($dir)) { continue }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        $found = Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
                 Where-Object { @('.vmdk', '.img', '.qcow2', '.ifs') -contains $_.Extension } |
                 Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

function Invoke-EnvCheck {
    $rc = 0

    Write-Host '== QNX SDP 8.0 environment check (Windows) =='

    $sdkRoot = Find-QnxSdk
    if (-not $sdkRoot) {
        Write-Fail 'QNX SDP 8.0 not found (searched $env:QNX_SDP_ROOT, $env:USERPROFILE\qnx800, C:\qnx800, D:\qnx800).'
        Write-InstallHelp
        return 1
    }
    Write-Ok "SDK root found: $sdkRoot"

    # Re-exporting is pointless when the environment is already live (an earlier
    # dot-source of this script, a shell profile, or build-qnx-image.ps1 did it).
    $envActive = [bool](
        $env:QNX_HOST -and (Test-Path -LiteralPath $env:QNX_HOST -PathType Container) -and
        $env:QNX_TARGET -and (Test-Path -LiteralPath $env:QNX_TARGET -PathType Container)
    )

    if ($DryRun) {
        if ($envActive) {
            Write-Ok 'QNX environment already active (nothing is re-exported)'
        } else {
            $qnxBase = ($sdkRoot -replace '\\', '/').TrimEnd('/')
            Write-Dry "QNX_BASE=$qnxBase"
            Write-Dry "QNX_TARGET=$qnxBase/target/qnx   QNX_HOST=$qnxBase/host/win64/x86_64"
            Write-Dry 'QNX_CONFIGURATION and QNX_CONFIGURATION_EXCLUSIVE=%USERPROFILE%\.qnx   MAKEFLAGS=-I<target>/usr/include   PYTHONDONTWRITEBYTECODE=1   TMPDIR=%TEMP%'
            Write-Dry "prepend $qnxBase/host/win64/x86_64/usr/bin and $qnxBase/host/common/bin to PATH"
            Write-Dry 'parse the `set KEY=VALUE` lines of license-env.bat in PowerShell (never executed)'
        }
        Write-Dry 'add C:\Program Files\qemu to PATH when qemu-system-x86_64.exe is missing'
        Write-Dry 'check QNX_HOST, QNX_TARGET, qcc.exe -V, ntox86_64-gcc.exe, mkqnximage, make, qemu-system-x86_64.exe'
        Write-Ok 'dry run complete - nothing was set, imported or executed'
        return 0
    }

    if ($envActive) {
        Write-Ok 'QNX environment already active'
    } else {
        Write-Info "configuring the QNX environment from $sdkRoot (no cmd.exe, no batch file executed)"
        if (-not (Set-QnxEnvironment -SdkRoot $sdkRoot)) {
            Write-Fail "could not derive QNX_HOST and QNX_TARGET from $sdkRoot - is this a QNX SDP 8.0 install?"
            return 2
        }
    }

    if ($env:QNX_HOST -and (Test-Path -LiteralPath $env:QNX_HOST -PathType Container)) {
        Write-Ok "QNX_HOST=$env:QNX_HOST"
    } else {
        Write-Fail ("QNX_HOST is {0} (expected a directory set by qnxsdp-env.bat)" -f (Get-Shown $env:QNX_HOST))
        $rc = 2
    }

    if ($env:QNX_TARGET -and (Test-Path -LiteralPath $env:QNX_TARGET -PathType Container)) {
        Write-Ok "QNX_TARGET=$env:QNX_TARGET"
    } else {
        Write-Fail ("QNX_TARGET is {0} (expected a directory set by qnxsdp-env.bat)" -f (Get-Shown $env:QNX_TARGET))
        $rc = 2
    }

    if ($env:QNX_SDP_VERSION) {
        Write-Ok "QNX_SDP_VERSION=$env:QNX_SDP_VERSION"
        if ($env:QNX_SDP_VERSION -notmatch '^8\.') {
            Write-Warn "this repository targets QNX 8.0; QNX_SDP_VERSION=$env:QNX_SDP_VERSION may not be QNX SDP 8.0"
        }
    } else {
        Write-Warn 'QNX_SDP_VERSION is unset (harmless, but version 8.0 cannot be confirmed from the environment)'
    }

    if ($env:QNX_TARGET) {
        $x86_64 = Join-Path $env:QNX_TARGET 'x86_64'
        if (Test-Path -LiteralPath $x86_64 -PathType Container) {
            Write-Ok "x86_64 target libraries present: $x86_64"
        } else {
            Write-Warn "no $x86_64 directory - x86_64 support may be missing from this SDP install"
        }
    }

    # --- cross-compiler ----------------------------------------------------
    $qcc = Get-Command 'qcc.exe' -ErrorAction SilentlyContinue
    if (-not $qcc) { $qcc = Get-Command 'qcc' -ErrorAction SilentlyContinue }
    if ($qcc) {
        $variantOutput = & $qcc.Source -V 2>$null
        $variantExit   = $LASTEXITCODE
        $variant       = ''
        if ($variantOutput) { $variant = ($variantOutput | Select-Object -Last 1) }
        if ($variantExit -eq 0) {
            Write-Ok ("qcc: {0} [{1}]" -f $qcc.Source, (Get-Shown $variant))
        } else {
            Write-Fail ("qcc exists at {0} but 'qcc -V' failed" -f $qcc.Source)
            if ($variantOutput) { $variantOutput | ForEach-Object { Write-Host ("           {0}" -f $_) } }
            $rc = 3
        }
    } else {
        Write-Fail 'qcc.exe not in PATH - the SDK environment did not export QNX_HOST\usr\bin\qcc.exe'
        $rc = 3
    }

    $gcc = Get-Command 'ntox86_64-gcc.exe' -ErrorAction SilentlyContinue
    if ($gcc) {
        $gccVersion = & $gcc.Source -dumpversion 2>$null
        Write-Ok ("ntox86_64-gcc: {0} [{1}]" -f $gcc.Source, (Get-Shown $gccVersion))
    } else {
        Write-Fail 'ntox86_64-gcc.exe not in PATH'
        $rc = 3
    }

    # --- host tools --------------------------------------------------------
    $mkqnximage = Resolve-Mkqnximage
    if ($mkqnximage) {
        Write-Ok "mkqnximage: $mkqnximage"
    } else {
        Write-Warn 'mkqnximage not found - scripts\win\build-qnx-image.ps1 needs it (it ships with the SDP host tools)'
    }

    $make = Get-Command 'make.exe' -ErrorAction SilentlyContinue
    if (-not $make) { $make = Get-Command 'make' -ErrorAction SilentlyContinue }
    if ($make) {
        Write-Ok "make: $($make.Source)"
    } else {
        Write-Warn 'make.exe not in PATH - install GNU Make for Windows to use the Makefile'
    }

    # --- QEMU --------------------------------------------------------------
    $qemu = Resolve-Qemu
    if ($qemu) {
        $qemuVersion = (& $qemu --version 2>$null | Select-Object -First 1)
        Write-Ok ("qemu-system-x86_64: {0} [{1}]" -f $qemu, (Get-Shown $qemuVersion))
    } elseif ($Strict) {
        Write-Fail 'qemu-system-x86_64.exe not in PATH (required by -Strict)'
        Write-Host '           Install QEMU for Windows (qemu.weilnetz.de) and add C:\Program Files\qemu to PATH.'
        if ($rc -eq 0) { $rc = 4 }
    } else {
        Write-Warn 'qemu-system-x86_64.exe not in PATH - scripts\win\run-qemu.ps1 needs it (install QEMU for Windows)'
    }

    # --- target image ------------------------------------------------------
    $image = Find-QnxImage
    if ($image) {
        Write-Ok "QNX target image: $image"
    } else {
        Write-Warn 'no QNX 8.0 target image found - build one with scripts\win\build-qnx-image.ps1'
    }

    if ($rc -eq 0) {
        Write-Host '== READY: QNX SDP 8.0 cross-build environment verified =='
        Write-Host '   build with: make'
        Write-Host '   run with:   .\scripts\win\run-qemu.ps1'
    } else {
        Write-Host '== NOT READY: see the [FAIL] lines above =='
    }

    # Remember the root so later shells do not need to repeat the search.
    if (-not $env:QNX_SDP_ROOT) { $env:QNX_SDP_ROOT = $sdkRoot }
    return $rc
}

$script:ExitCode = Invoke-EnvCheck

if ($script:DotSourced) {
    # Dot-sourced: expose the status but keep the caller's shell alive.
    $global:QNX_VERIFY_EXIT = $script:ExitCode
    return
}
exit $script:ExitCode
