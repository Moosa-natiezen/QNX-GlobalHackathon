#Requires -Version 5.1
<#
.SYNOPSIS
    Build a lightweight QNX 8.0 x86_64 QEMU target image on Windows with mkqnximage.

.DESCRIPTION
    Windows counterpart of scripts/build-qnx-image.sh. mkqnximage assembles the
    boot filesystem from the SDP's own runtime components plus an injected SSH
    public key, so no 20 GB desktop package is downloaded.

        . .\scripts\win\verify-env.ps1
        .\scripts\win\build-qnx-image.ps1
        .\scripts\win\run-qemu.ps1

.PARAMETER Clean
    Wipe an existing build directory first. mkqnximage needs an empty target
    directory, and this destroys the guest's /data.

.PARAMETER VmDir
    mkqnximage build directory. Default: <repo>\images\qnx800-vm
    (or $env:QNX_VM_DIR).

.PARAMETER SshIdent
    Public key injected into the image. Default: %USERPROFILE%\.ssh\id_ed25519.pub,
    falling back to id_rsa.pub, else generated with ssh-keygen.exe.

.PARAMETER DryRun
    Print what would run and exit without touching the filesystem.

.EXAMPLE
    .\scripts\win\build-qnx-image.ps1 -Clean

.NOTES
    Environment:
      QNX_VM_DIR     mkqnximage build directory   [<repo>\images\qnx800-vm]
      QNX_SSH_PUBKEY public key injected into the image
      QNX_IMAGE_OUT  published image path         [<repo>\images\qnx800-x86_64.vmdk]

    Exit codes:
      0 ok | 2 bad usage | 3 QNX SDP 8.0 environment missing | 4 mkqnximage missing
      5 build directory not empty (use -Clean) | 6 mkqnximage failed
      7 build finished but no disk image was produced
#>
[CmdletBinding()]
param(
    [switch]$Clean,
    [string]$VmDir,
    [string]$SshIdent,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

if (-not $VmDir) {
    $VmDir = if ($env:QNX_VM_DIR) { $env:QNX_VM_DIR } else { Join-Path $RepoRoot 'images\qnx800-vm' }
}
$ImageOut = if ($env:QNX_IMAGE_OUT) { $env:QNX_IMAGE_OUT } else { Join-Path $RepoRoot 'images\qnx800-x86_64.vmdk' }
if (-not $SshIdent -and $env:QNX_SSH_PUBKEY) { $SshIdent = $env:QNX_SSH_PUBKEY }

function Write-Note { param([string]$Message) Write-Host ("  {0}" -f $Message) }
function Write-Dry  { param([string]$Message) Write-Host ("  [DRY ] {0}" -f $Message) }

function Stop-WithError {
    param([int]$Code, [string]$Message)
    Write-Host ("error: {0}" -f $Message) -ForegroundColor Red
    exit $Code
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

# Write LF-only ASCII: mkqnximage's snippet parser is a POSIX tool and must not
# see CRLF line endings or a UTF-8 BOM.
function Write-TextFile {
    param([string]$Path, [string[]]$Lines)
    $text = ($Lines -join "`n") + "`n"
    [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Test-MkqnximageDir {
    param([string]$Path)
    foreach ($name in @('output', 'mkqnximage.config', 'data')) {
        if (Test-Path -LiteralPath (Join-Path $Path $name)) { return $true }
    }
    return $false
}

# Absolute path without a trailing separator, for exact -Clean target checks.
function Get-NormalizedPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/')
}

# mkqnximage's option parser is POSIX getopt(): a Windows backslash is consumed
# as an escape character, so '--ssh-ident=C:\Users\HP\.ssh\id_ed25519.pub'
# arrives as 'C:UsersHP.sshid_ed25519.pub' and the build dies with
# "--ssh-ident refers to non-existent file". Every path handed to mkqnximage
# goes through this first; PowerShell cmdlets keep native Windows paths.
function ConvertTo-MkqnximagePath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    return ($Path -replace '\\', '/')
}

function Get-UserProfilePath {
    if ($env:USERPROFILE) { return $env:USERPROFILE }
    $profile = [Environment]::GetFolderPath('UserProfile')
    if ($profile) { return $profile }
    return $null
}

Write-Host '== QNX 8.0 QEMU target image build (mkqnximage, Windows) =='

# --- 1. QNX SDP 8.0 environment --------------------------------------------
$missing = @()
if (-not $env:QNX_HOST)   { $missing += 'QNX_HOST' }
if (-not $env:QNX_TARGET) { $missing += 'QNX_TARGET' }
if ($missing.Count -gt 0) {
    Write-Host ("error: {0} not set - importing scripts\win\verify-env.ps1" -f ($missing -join ', '))
    $verify = Join-Path $PSScriptRoot 'verify-env.ps1'
    if (-not (Test-Path -LiteralPath $verify -PathType Leaf)) {
        Stop-WithError 3 "verify-env.ps1 is missing next to this script; set QNX_HOST/QNX_TARGET yourself"
    }
    # Dot-sourced so the imported variables stay in this script's session.
    . $verify
}

$missing = @()
if (-not $env:QNX_HOST)   { $missing += 'QNX_HOST' }
if (-not $env:QNX_TARGET) { $missing += 'QNX_TARGET' }
if ($missing.Count -gt 0) {
    Write-Host @'

       fix:
         . .\scripts\win\verify-env.ps1
         .\scripts\win\build-qnx-image.ps1

       (verify-env.ps1 finds the SDK at $env:QNX_SDP_ROOT, %USERPROFILE%\qnx800,
        C:\qnx800 or D:\qnx800)
'@
    Stop-WithError 3 ("{0} still unset - the QNX SDP 8.0 environment is not available" -f ($missing -join ', '))
}
Write-Note "[ OK ] QNX_HOST=$env:QNX_HOST"
Write-Note "[ OK ] QNX_TARGET=$env:QNX_TARGET"

$Mkqnximage = Resolve-Mkqnximage
if (-not $Mkqnximage) {
    if ($DryRun) {
        Write-Dry 'mkqnximage not found - a live run would exit 4'
        $Mkqnximage = 'mkqnximage'
    } else {
        Write-Host @'

error: mkqnximage not found in PATH.

mkqnximage ships with the QNX SDP 8.0 host tools, so this normally means the
environment is stale or only partially sourced:

  . .\scripts\win\verify-env.ps1
  Get-Command mkqnximage      # expect $env:QNX_HOST\usr\bin\mkqnximage.exe

If it is genuinely absent, reinstall the QNX SDP 8.0 host tools component
(mkqnximage is part of the base SDP, not the 20 GB desktop package).
'@
        Stop-WithError 4 'mkqnximage not found in PATH'
    }
} else {
    Write-Note "[ OK ] mkqnximage: $Mkqnximage"
}

# --- 2. SSH key injected into the image ------------------------------------
$SshExplicit = [bool]$SshIdent
$Profile     = Get-UserProfilePath

if (-not $SshIdent) {
    if (-not $Profile) {
        Stop-WithError 2 'USERPROFILE is not set - pass -SshIdent with the public key to inject into the image'
    }
    $SshIdent = Join-Path $Profile '.ssh\id_ed25519.pub'
}

if (-not (Test-Path -LiteralPath $SshIdent -PathType Leaf)) {
    $rsaKey = if ($Profile) { Join-Path $Profile '.ssh\id_rsa.pub' } else { $null }
    if (-not $SshExplicit -and $rsaKey -and (Test-Path -LiteralPath $rsaKey -PathType Leaf)) {
        $SshIdent = $rsaKey
    } elseif ($SshExplicit) {
        Stop-WithError 2 ("SSH public key not found: {0} (pass -SshIdent, or generate one with ssh-keygen -t ed25519)" -f $SshIdent)
    } elseif ($DryRun) {
        Write-Dry ("no SSH key found - a real run would generate ed25519 at {0}" -f ($SshIdent -replace '\.pub$', ''))
    } else {
        $keygen = Get-Command 'ssh-keygen.exe' -ErrorAction SilentlyContinue
        if (-not $keygen) { $keygen = Get-Command 'ssh-keygen' -ErrorAction SilentlyContinue }
        if (-not $keygen) {
            Stop-WithError 2 ("no SSH key at {0} and ssh-keygen is not installed (install the OpenSSH Client optional feature, or pass -SshIdent)" -f $SshIdent)
        }
        $privateKey = $SshIdent -replace '\.pub$', ''
        $keyDir = Split-Path -Parent $privateKey
        if (-not (Test-Path -LiteralPath $keyDir -PathType Container)) {
            New-Item -ItemType Directory -Path $keyDir -Force | Out-Null
        }
        Write-Note "no SSH key found - generating an ed25519 key at $privateKey"
        # PowerShell drops a truly empty argument, so the Win32-OpenSSH way to
        # pass an empty passphrase is the quoted-empty pair.
        & $keygen.Source -q -t ed25519 -N '""' -C 'qnx800-qemu' -f $privateKey
        if ($LASTEXITCODE -ne 0) {
            Stop-WithError 2 'ssh-keygen failed; generate a key manually and pass -SshIdent'
        }
    }
}

if ($DryRun) {
    Write-Dry "SSH key: $SshIdent (used only if it exists)"
} else {
    if (-not (Test-Path -LiteralPath $SshIdent -PathType Leaf)) {
        Stop-WithError 2 "SSH public key missing: $SshIdent"
    }
    Write-Note "[ OK ] SSH key: $SshIdent"
}

# --- 3. Build directory (mkqnximage requires an empty one) -----------------
if (Test-Path -LiteralPath $VmDir -PathType Container) {
    $entries = @(Get-ChildItem -LiteralPath $VmDir -Force -ErrorAction SilentlyContinue)
} else {
    $entries = @()
}

if ($entries.Count -gt 0) {
    if (-not $Clean) {
        Write-Host @"

error: build directory is not empty: $VmDir

mkqnximage needs an empty target directory. Choose one of:

  .\scripts\win\build-qnx-image.ps1 -Clean        # wipe it and rebuild (deletes the guest /data)
  .\scripts\win\build-qnx-image.ps1 -VmDir DIR    # build somewhere else
  Remove-Item -Recurse -Force "$VmDir"            # or remove it yourself
"@
        Stop-WithError 5 "build directory is not empty: $VmDir"
    }

    $full = Get-NormalizedPath $VmDir
    if (Test-Path -LiteralPath (Join-Path $full '.git')) {
        Stop-WithError 2 "refusing to -Clean $VmDir - it holds .git, so it is a repository, not an mkqnximage build directory"
    }
    $forbidden = @(
        (Get-NormalizedPath ([System.IO.Path]::GetPathRoot($full))),
        (Get-NormalizedPath $RepoRoot)
    )
    if ($Profile) { $forbidden += (Get-NormalizedPath $Profile) }
    if ($forbidden -contains $full) {
        Stop-WithError 2 "refusing to -Clean $VmDir - that is not a build directory"
    }
    if (-not (Test-MkqnximageDir -Path $VmDir)) {
        Stop-WithError 2 "refusing to -Clean $VmDir - no mkqnximage output\ or config there (delete it manually if you are sure)"
    }

    Write-Note "wiping existing build directory ($VmDir)"
    if (-not $DryRun) { Remove-Item -LiteralPath $VmDir -Recurse -Force }
}

if (-not $DryRun -and -not (Test-Path -LiteralPath $VmDir -PathType Container)) {
    New-Item -ItemType Directory -Path $VmDir -Force | Out-Null
}

# --- 4. Local snippets: ship the sshd-auth helper --------------------------
# QNX 8.0 OpenSSH keeps the privilege-separation helper at
# usr/libexec/sshd-auth, while the generated IFS only carries /system/bin/sshd.
# Without it sshd dies with "sshd-auth: No such file or directory". Map the
# helper into the image and recreate the /usr/libexec path at boot. Written only
# when the SDP actually ships it, so both the 8.0.0 and 8.0.2+ layouts build.
$SnippetDir = Join-Path $VmDir 'local\snippets'
$SshdAuth   = if ($env:QNX_TARGET) { Join-Path $env:QNX_TARGET 'x86_64\usr\libexec\sshd-auth' } else { $null }

if ($DryRun) {
    Write-Dry "New-Item -ItemType Directory -Path `"$SnippetDir`" -Force"
    Write-Dry "if $SshdAuth exists:"
    Write-Dry '  local\snippets\system_files.custom: bin/sshd-auth=usr/libexec/sshd-auth'
    Write-Dry '  local\snippets\ifs_env.custom:      procmgr_symlink /system/bin/sshd-auth /usr/libexec/sshd-auth'
} else {
    if (-not (Test-Path -LiteralPath $SnippetDir -PathType Container)) {
        New-Item -ItemType Directory -Path $SnippetDir -Force | Out-Null
    }
    if ($SshdAuth -and (Test-Path -LiteralPath $SshdAuth -PathType Leaf)) {
        Write-TextFile -Path (Join-Path $SnippetDir 'system_files.custom') -Lines @('bin/sshd-auth=usr/libexec/sshd-auth')
        Write-TextFile -Path (Join-Path $SnippetDir 'ifs_env.custom') -Lines @('procmgr_symlink /system/bin/sshd-auth /usr/libexec/sshd-auth')
        Write-Note "[ OK ] sshd-auth snippets written to $SnippetDir"
    } else {
        Write-Note "[SKIP] $SshdAuth not shipped by this SDP - no sshd-auth snippets needed"
    }
}

# --- 5. Build --------------------------------------------------------------
# --ssh-ident is the only path-bearing flag this script passes, and it must use
# forward slashes: see ConvertTo-MkqnximagePath.
$mkqnxArgs = @('--type=qemu', '--arch=x86_64', ('--ssh-ident={0}' -f (ConvertTo-MkqnximagePath $SshIdent)), '--build')

if ($DryRun) {
    Write-Dry "cd `"$VmDir`""
    Write-Dry ("{0} {1}" -f $Mkqnximage, ($mkqnxArgs -join ' '))
    Write-Dry ("copy {0} -> {1}" -f (Join-Path $VmDir 'output\disk-qemu.vmdk'), $ImageOut)
    exit 0
}

Write-Note ("building: mkqnximage {0}" -f ($mkqnxArgs -join ' '))
Write-Note "in:       $VmDir"

Push-Location -LiteralPath $VmDir
try {
    & $Mkqnximage @mkqnxArgs
    $mkqnxExit = $LASTEXITCODE
} finally {
    Pop-Location
}

if ($mkqnxExit -ne 0) {
    Write-Host ''
    Write-Host 'error: mkqnximage failed.' -ForegroundColor Red
    Write-Host '       re-run with -Clean to rebuild from scratch (this deletes the guest /data),'
    Write-Host '       and check the SDK components listed in the mkqnximage output above.'
    exit 6
}

# --- 6. Publish the disk image where run-qemu.ps1 looks for it -------------
$disk = $null
foreach ($candidate in @(
    (Join-Path $VmDir 'output\disk-qemu.vmdk'),
    (Join-Path $VmDir 'output\disk-qemu.img'),
    (Join-Path $VmDir 'disk-qemu.vmdk'),
    (Join-Path $VmDir 'disk-qemu.img')
)) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $disk = $candidate; break }
}

if (-not $disk) {
    Write-Host 'error: mkqnximage finished but no disk image was produced.' -ForegroundColor Red
    Write-Host ("       looked for output\disk-qemu.vmdk and output\disk-qemu.img under {0}" -f $VmDir)
    Get-ChildItem -LiteralPath (Join-Path $VmDir 'output') -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ("       {0}" -f $_.Name) }
    exit 7
}

$imageDir = Split-Path -Parent $ImageOut
if (-not (Test-Path -LiteralPath $imageDir -PathType Container)) {
    New-Item -ItemType Directory -Path $imageDir -Force | Out-Null
}
Copy-Item -LiteralPath $disk -Destination $ImageOut -Force
$sizeMb = '{0:N1} MB' -f ((Get-Item -LiteralPath $ImageOut).Length / 1MB)
Write-Note "[ OK ] $disk copied -> $ImageOut ($sizeMb)"

# --- 7. Next steps ---------------------------------------------------------
Write-Host @"

== image ready ==
   build dir : $VmDir
   image     : $ImageOut

1) Boot it (run-qemu.ps1 auto-detects images\qnx800-x86_64.vmdk):
     .\scripts\win\run-qemu.ps1

2) On the serial console (tcp:127.0.0.1:4444, or the QEMU window) start sshd
   WITHOUT PAM. The stock QNX 8.0 sshd aborts on startup when PAM is enabled,
   so derive a patched config:

     sed 's/UsePAM yes/UsePAM no/' /system/etc/ssh/sshd_config > /data/home/root/sshd_config
     /system/bin/sshd -f /data/home/root/sshd_config

   sshd lives at /system/bin/sshd, not /usr/sbin/sshd. If it reports missing
   host keys, generate them first with ssh-keygen -A.

3) From Windows:
     ssh -p 2222 root@localhost
     type build\hello_qnx | ssh -p 2222 root@localhost "cat > /data/home/root/hello_qnx && chmod +x /data/home/root/hello_qnx"
     ssh -p 2222 root@localhost /data/home/root/hello_qnx
   The guest app port is forwarded too: http://localhost:8000/

Notes:
   - the VM disk is never committed (images\ is gitignored)
   - -Clean deletes the guest's /data; back up anything you need first
"@
exit 0
