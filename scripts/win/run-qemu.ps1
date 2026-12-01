#Requires -Version 5.1
<#
.SYNOPSIS
    Boot the QNX Neutrino 8.0 target image under QEMU on Windows.

.DESCRIPTION
    Windows counterpart of scripts/run-qemu.sh. User-mode networking is
    pre-configured so the guest is reachable without any host network setup:

        ssh  -p 2222 root@localhost
        type build\hello_qnx | ssh -p 2222 root@localhost "cat > /tmp/hello_qnx"
        http://localhost:8080/                  (guest app port; 8000 is qconn's)

    With -Headless the VM runs without a window and the QNX serial console is
    exposed on tcp:127.0.0.1:<SerialPort>, e.g.:

        .\scripts\win\run-qemu.ps1 -Headless
        # in another shell
        $c = New-Object System.Net.Sockets.TcpClient('127.0.0.1', 4444)

.PARAMETER Image
    QNX 8.0 target image. Default: $env:QNX_IMAGE_PATH, else
    <repo>\images\qnx800-x86_64.vmdk, else the first .vmdk/.img/.qcow2/.ifs
    found in <repo>\images.

.PARAMETER Ram
    Guest memory for -m. Default 2048M.

.PARAMETER Cpus
    vCPU count for -smp. Default 2.

.PARAMETER Cpu
    CPU model for -cpu. Default $env:QNX_QEMU_CPU, else 'max'. QEMU's legacy
    default (qemu64) stalls QNX 8.0 right after the boot loader prints the .ifs
    name, before the serial console comes up; 'max' boots cleanly.

.PARAMETER Headless
    Pass -display none and -serial tcp:127.0.0.1:<SerialPort>,server,nowait.

.PARAMETER SerialPort
    TCP port for the serial console in headless mode. Default 4444.

.PARAMETER SshPort
    Host port forwarded to guest :22. Default 2222.

.PARAMETER AppPort
    Host port forwarded to guest :8080. Default 8080. (Guest :8000 belongs to
    qconn, which QNX 8.0 images start by default.)

.PARAMETER Payload
    Tar file attached as a second raw IDE disk (index=1 -> /dev/hd1 in the
    guest). Default $env:QNX_PAYLOAD, else <repo>\build\payload.tar when it
    exists - `make package` writes that file. Pass -Payload to point at another
    tar (it must exist).

.PARAMETER NoPayload
    Attach no payload drive at all.

.PARAMETER ExtraArgs
    Extra arguments appended verbatim to the QEMU command line.

.PARAMETER DryRun
    Print the QEMU command line and exit without booting.

.EXAMPLE
    .\scripts\win\run-qemu.ps1

.EXAMPLE
    .\scripts\win\run-qemu.ps1 -Headless -SerialPort 4444 -SshPort 2222

.NOTES
    Exit codes: 0 ok | 2 bad usage | 3 target image missing | 4 QEMU missing
                5 unsupported image format | 6 payload tar missing
#>
[CmdletBinding()]
param(
    [string]$Image,
    [string]$Ram = '2048M',
    [int]$Cpus = 2,
    [string]$Cpu = $(if ($env:QNX_QEMU_CPU) { $env:QNX_QEMU_CPU } else { 'max' }),
    [switch]$Headless,
    [int]$SerialPort = 4444,
    [int]$SshPort = 2222,
    [int]$AppPort = 8080,
    [string]$Payload,
    [switch]$NoPayload,
    [string]$ExtraArgs,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

function Stop-WithError {
    param([int]$Code, [string]$Message)
    Write-Host ("error: {0}" -f $Message) -ForegroundColor Red
    exit $Code
}

function ConvertTo-QuotedArgument {
    param([string]$Value)
    if ($Value -match '[\s"]') { return '"' + ($Value -replace '"', '\"') + '"' }
    return $Value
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
        if (-not (($env:PATH -split ';') -contains $dir)) { $env:PATH = '{0};{1}' -f $dir, $env:PATH }
        return $exe
    }
    return $null
}

function Find-QnxImage {
    if ($Image) { return $Image }
    if ($env:QNX_IMAGE_PATH) { return $env:QNX_IMAGE_PATH }
    $imagesDir = Join-Path $RepoRoot 'images'
    if (Test-Path -LiteralPath $imagesDir -PathType Container) {
        $found = Get-ChildItem -LiteralPath $imagesDir -File -ErrorAction SilentlyContinue |
                 Where-Object { @('.vmdk', '.img', '.qcow2', '.ifs') -contains $_.Extension } |
                 Sort-Object Name | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

$Qemu = Resolve-Qemu
if (-not $Qemu) {
    if ($DryRun) {
        $Qemu = 'qemu-system-x86_64.exe'
    } else {
        Write-Host @'
error: qemu-system-x86_64.exe not found in PATH.

Install QEMU for Windows (qemu.weilnetz.de) and either add
C:\Program Files\qemu to PATH or keep the default install location -
scripts\win\verify-env.ps1 adds it to PATH for the session.
'@
        Stop-WithError 4 'qemu-system-x86_64.exe not found in PATH'
    }
}

$MissingImage = $false
if (-not $Image) { $Image = Find-QnxImage }
if (-not $Image -or -not (Test-Path -LiteralPath $Image -PathType Leaf)) {
    if ($DryRun) {
        $MissingImage = $true
        $Image = '<path\to\qnx800-x86_64.vmdk>'
    } else {
        Stop-WithError 3 @"
no QNX 8.0 target image found.

Build one first:

  .\scripts\win\build-qnx-image.ps1

or point -Image / `$env:QNX_IMAGE_PATH at an existing image, for example the
QNX 8.0 Quick Start Target Image. Disk images are never committed.
"@
    }
}

# --- payload drive ---------------------------------------------------------
# build\payload.tar (make package) ships hello_qnx to the guest on a second raw
# IDE disk, so an interactive session can refresh the binary without ssh:
#   tar -xf /dev/hd1 -C /data/home/root && chmod +x /data/home/root/hello_qnx
# It is attached whenever it exists; -Payload PATH / $env:QNX_PAYLOAD point
# elsewhere and -NoPayload attaches nothing.
$PayloadGiven = $PSBoundParameters.ContainsKey('Payload')
if ($NoPayload) {
    $Payload = ''
} elseif (-not $Payload) {
    if ($env:QNX_PAYLOAD) {
        $Payload = $env:QNX_PAYLOAD
        $PayloadGiven = $true
    } else {
        $Payload = Join-Path $RepoRoot 'build\payload.tar'
    }
}

$PayloadDrive = $null
if ($Payload) {
    if (Test-Path -LiteralPath $Payload -PathType Leaf) {
        # Forward slashes: this string is handed to QEMU verbatim.
        $PayloadDrive = (Resolve-Path -LiteralPath $Payload).Path -replace '\\', '/'
    } elseif ($PayloadGiven) {
        Stop-WithError 6 ("payload tar not found: {0}" -f $Payload)
    }
}

$RepoPrefix = ($RepoRoot -replace '\\', '/') + '/'
$PayloadLabel = if ($PayloadDrive -and $PayloadDrive.StartsWith($RepoPrefix)) {
    $PayloadDrive.Substring($RepoPrefix.Length)
} else {
    $PayloadDrive
}

# --- build the command -----------------------------------------------------
$format = 'raw'
if (-not $MissingImage) {
    switch ([System.IO.Path]::GetExtension($Image).ToLowerInvariant()) {
        '.vmdk'  { $format = 'vmdk' }
        '.qcow2' { $format = 'qcow2' }
        '.img'   { $format = 'raw' }
        '.raw'   { $format = 'raw' }
        '.hdd'   { $format = 'raw' }
        '.iso'   { $format = 'raw' }
        '.ifs'   { $format = 'kernel' }
        default  { Stop-WithError 5 ("unsupported image format: {0} (expected .img, .vmdk, .qcow2, .iso or .ifs)" -f $Image) }
    }
}

$arguments = New-Object System.Collections.Generic.List[string]
$arguments.Add('-name');    $arguments.Add('qnx800')
$arguments.Add('-m');       $arguments.Add($Ram)
$arguments.Add('-smp');     $arguments.Add("$Cpus")
$arguments.Add('-cpu');     $arguments.Add($Cpu)
$arguments.Add('-netdev');  $arguments.Add("user,id=net0,hostfwd=tcp::$SshPort-:22,hostfwd=tcp::$AppPort-:8080")
$arguments.Add('-device');  $arguments.Add('virtio-net-pci,netdev=net0')

if ($format -eq 'kernel') {
    $arguments.Add('-kernel'); $arguments.Add($Image)
} elseif ($format -eq 'raw' -and [System.IO.Path]::GetExtension($Image).ToLowerInvariant() -eq '.iso') {
    $arguments.Add('-drive'); $arguments.Add("file=$Image,format=raw,media=cdrom")
} else {
    $arguments.Add('-drive')
    $arguments.Add("file=$Image,format=$format,if=ide,index=0")
}

if ($PayloadDrive) {
    # Second raw IDE disk: index=1 -> /dev/hd1 in the guest.
    $arguments.Add('-drive')
    $arguments.Add("file=$PayloadDrive,format=raw,if=ide,index=1")
}

if ($Headless) {
    $arguments.Add('-display'); $arguments.Add('none')
    $arguments.Add('-serial');  $arguments.Add("tcp:127.0.0.1:$SerialPort,server,nowait")
} else {
    $arguments.Add('-serial');  $arguments.Add('mon:stdio')
}

if ($ExtraArgs) {
    foreach ($extra in ($ExtraArgs -split '\s+')) {
        if ($extra) { $arguments.Add($extra) }
    }
}

$commandLine = (@($Qemu) + $arguments) | ForEach-Object { ConvertTo-QuotedArgument $_ }
$commandLine = $commandLine -join ' '

if ($DryRun) {
    if ($MissingImage) { Write-Host 'warning: no image found; showing the command with a placeholder path' -ForegroundColor Yellow }
    Write-Host $commandLine
    exit 0
}

Write-Host '== booting QNX 8.0 under QEMU (Windows) =='
Write-Host ("   image : {0}" -f $Image)
Write-Host ("   ram   : {0}   cpus: {1}   cpu: {2}   headless: {3}" -f $Ram, $Cpus, $Cpu, [bool]$Headless)
Write-Host ("   ssh   : ssh -p {0} root@localhost" -f $SshPort)
Write-Host ("   app   : http://localhost:{0}/" -f $AppPort)
if ($PayloadDrive) {
    Write-Host ("   payload: {0} (guest /dev/hd1)" -f $PayloadLabel)
}
if ($Headless) {
    Write-Host ("   serial: tcp:127.0.0.1:{0}" -f $SerialPort)
} else {
    Write-Host '   quit  : close the QEMU window, or Ctrl-C in this console'
}
Write-Host ''

& $Qemu @arguments
exit $LASTEXITCODE
