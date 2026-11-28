#Requires -Version 5.1
<#
.SYNOPSIS
    One-command local end-to-end QNX 8.0 verification on Windows.

.DESCRIPTION
    Windows counterpart of scripts/smoke-test.sh. What it does, in order:

      1. import scripts\win\verify-env.ps1 when QNX_HOST/QNX_TARGET are unset
      2. run scripts\win\verify-env.ps1 -Strict (SDK, qcc, mkqnximage, make, QEMU)
      3. make -> build\hello_qnx
      4. reuse images\qnx800-x86_64.vmdk, or build it with build-qnx-image.ps1
      5. boot QEMU headless with the serial console on tcp:127.0.0.1:<SerialPort>
         and wait for the guest to print 'Startup complete' (a '#' on its own can
         appear mid-boot, long before the root shell is listening on serial)
      6. in the guest: generate a writable Ed25519 host key in /data/home/root
         (/etc/ssh does not exist and /system/etc/ssh is read-only, so
         `ssh-keygen -A` cannot work), write a UsePAM no sshd_config whose
         HostKey points at that key, then start
         /system/bin/sshd -f /data/home/root/sshd_config and echo sshd_rc=$?
      7. pipe build\hello_qnx over ssh (no scp/sftp-server dependency), chmod +x
         and run it, printing the guest's output

    A try/finally block always terminates the QEMU process it started.

.PARAMETER RebuildImage
    Rebuild the image first with build-qnx-image.ps1 -Clean.

.PARAMETER TimeoutSec
    Seconds to wait for 'Startup complete' in the serial console. Default 180.

.PARAMETER SshPort
    Host port forwarded to guest :22. Default 2222.

.PARAMETER SerialPort
    Host TCP port carrying the headless serial console. Default 4444.

.PARAMETER DryRun
    Print every command, touch nothing, exit 0.

.EXAMPLE
    .\scripts\win\smoke-test.ps1

.EXAMPLE
    .\scripts\win\smoke-test.ps1 -RebuildImage -TimeoutSec 300

.NOTES
    Exit codes: 0 ok | 2 bad usage | 3 QNX env missing | 4 verify-env failed
                5 build produced no QNX binary | 6 image build failed
                7 no 'Startup complete' / QEMU died | 8 ssh unreachable or transfer failed
                9 guest program failed
#>
[CmdletBinding()]
param(
    [switch]$RebuildImage,
    [int]$TimeoutSec = 180,
    [int]$SshPort = 2222,
    [int]$SerialPort = 4444,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

$RepoRoot   = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$BinName    = 'build\hello_qnx'
$Target     = Join-Path $RepoRoot $BinName
$ImagePath  = if ($env:QNX_IMAGE_PATH) { $env:QNX_IMAGE_PATH } else { Join-Path $RepoRoot 'images\qnx800-x86_64.vmdk' }
$RemoteBin  = '/data/home/root/hello_qnx'

$TempDir    = if ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }
$SerialLog  = Join-Path $TempDir 'qnx-serial.log'
$QemuOutLog = Join-Path $TempDir 'qnx-qemu.out.log'
$QemuErrLog = Join-Path $TempDir 'qnx-qemu.err.log'

$script:Step        = 0
$script:ExitCode    = 1
$script:QemuProcess = $null
$script:SerialClient = $null

function Write-Step { param([string]$Message) $script:Step++; Write-Host ''; Write-Host ("== [{0}] {1}" -f $script:Step, $Message) }
function Write-Info { param([string]$Message) Write-Host ("   {0}" -f $Message) }
function Write-Dry  { param([string]$Message) Write-Host ("   [DRY ] {0}" -f $Message) }

function Stop-WithError {
    param([int]$Code, [string]$Message)
    $script:ExitCode = $Code
    Write-Host ''
    Write-Host ("error: {0}" -f $Message) -ForegroundColor Red
    throw (New-Object System.OperationCanceledException $Message)
}

function Show-Diagnostics {
    foreach ($path in @($SerialLog, $QemuErrLog)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        Write-Host ("   ---- {0} (last 30 lines) ----" -f $path) -ForegroundColor Yellow
        Get-Content -LiteralPath $path -Tail 30 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ("   {0}" -f $_) }
    }
}

function ConvertTo-QuotedArgument {
    param([string]$Value)
    if ($Value -match '[\s"]') { return '"' + ($Value -replace '"', '\"') + '"' }
    return $Value
}

function Format-Command {
    param([string]$Exe, [string[]]$Arguments)
    return ((@($Exe) + $Arguments) | ForEach-Object { ConvertTo-QuotedArgument $_ }) -join ' '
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

# Drive format for QEMU's -drive file=...,format=... argument.
function Get-DriveFormat {
    param([string]$Path)
    switch ([System.IO.Path]::GetExtension($Path).ToLowerInvariant()) {
        '.vmdk'  { return 'vmdk' }
        '.qcow2' { return 'qcow2' }
        '.img'   { return 'raw' }
        '.raw'   { return 'raw' }
        '.hdd'   { return 'raw' }
        '.iso'   { return 'raw' }
        '.ifs'   { return 'kernel' }
        default  { return 'raw' }
    }
}

function New-QemuArguments {
    param([string]$Path, [int]$Ssh, [int]$Serial, [string]$Format)

    $arguments = New-Object System.Collections.Generic.List[string]
    $arguments.Add('-name');    $arguments.Add('qnx800')
    $arguments.Add('-m');       $arguments.Add('2048M')
    $arguments.Add('-smp');     $arguments.Add('2')
    # QNX 8.0 x86_64 stalls on QEMU's legacy qemu64 default before the serial
    # console comes up, so ask for the widest CPU model available.
    $arguments.Add('-cpu');     $arguments.Add($(if ($env:QNX_QEMU_CPU) { $env:QNX_QEMU_CPU } else { 'max' }))
    $arguments.Add('-netdev');  $arguments.Add("user,id=net0,hostfwd=tcp::$Ssh-:22,hostfwd=tcp::8000-:8000")
    $arguments.Add('-device');  $arguments.Add('virtio-net-pci,netdev=net0')
    if ($Format -eq 'kernel') {
        $arguments.Add('-kernel'); $arguments.Add($Path)
    } else {
        $arguments.Add('-drive');  $arguments.Add("file=$Path,format=$Format,if=ide,index=0")
    }
    $arguments.Add('-display'); $arguments.Add('none')
    $arguments.Add('-serial');  $arguments.Add("tcp:127.0.0.1:$Serial,server,nowait")
    return $arguments.ToArray()
}

# Uploads a file over ssh's stdin; the remote command receives the bytes.
# ssh's stdin is bound to a FileStream rather than a PowerShell pipeline so the
# payload stays byte-identical (no string encoding on the way through).
function Invoke-SshUpload {
    param(
        [Parameter(Mandatory = $true)][string]$SshExe,
        [Parameter(Mandatory = $true)][string[]]$SshArgs,
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$RemoteCommand
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $SshExe
    $psi.Arguments              = (@($SshArgs) + @($RemoteCommand) | ForEach-Object { ConvertTo-QuotedArgument $_ }) -join ' '
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardInput  = $true
    $psi.CreateNoWindow         = $true

    $process = [System.Diagnostics.Process]::Start($psi)
    try {
        $bytes = [System.IO.File]::ReadAllBytes($SourcePath)
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.BaseStream.Flush()
        $process.StandardInput.Close()
        $process.WaitForExit()
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Send-SerialLine {
    param([System.Net.Sockets.NetworkStream]$Stream, [string]$Text)
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($Text + "`n")
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush()
}

# Copies whatever the guest has already written to the serial console into the
# in-memory log and qnx-serial.log. Short ReadTimeout so a quiet console returns
# immediately instead of stalling the step that is waiting on ssh.
function Read-SerialPending {
    param(
        [System.Net.Sockets.NetworkStream]$Stream,
        [System.Text.StringBuilder]$Log
    )

    if (-not $Stream) { return }
    $buffer = New-Object byte[] 8192
    $previousTimeout = $Stream.ReadTimeout
    try {
        $Stream.ReadTimeout = 200
        while ($true) {
            if ($script:QemuProcess -and $script:QemuProcess.HasExited) { return }
            $read = 0
            try {
                $read = $Stream.Read($buffer, 0, $buffer.Length)
            } catch {
                $read = 0
            }
            if ($read -le 0) { return }
            $chunk = [System.Text.Encoding]::ASCII.GetString($buffer, 0, $read)
            if ($Log) { [void]$Log.Append($chunk) }
            [System.IO.File]::AppendAllText($SerialLog, $chunk)
        }
    } finally {
        $Stream.ReadTimeout = $previousTimeout
    }
}

# Waits the given time while keeping the serial log fed, so guest output and
# sshd errors land in qnx-serial.log instead of sitting unread on the socket.
function Wait-SerialQuiet {
    param(
        [System.Net.Sockets.NetworkStream]$Stream,
        [System.Text.StringBuilder]$Log,
        [Parameter(Mandatory = $true)][int]$Milliseconds
    )

    $deadline = (Get-Date).AddMilliseconds($Milliseconds)
    do {
        Read-SerialPending -Stream $Stream -Log $Log
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
}

# Reads the serial console until the guest reports 'Startup complete'.
#
# A '#' alone is NOT readiness: QNX 8.0 prints "# ---> Starting devb" while it
# is still booting, before /system, /data, networking or the root shell exist,
# so matching '#' sends the sshd commands to a console with no shell behind it.
function Wait-SerialStartup {
    param(
        [Parameter(Mandatory = $true)][System.Net.Sockets.NetworkStream]$Stream,
        [Parameter(Mandatory = $true)][int]$TimeoutSec,
        [Parameter(Mandatory = $true)][System.Text.StringBuilder]$Log
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $buffer   = New-Object byte[] 8192

    while ((Get-Date) -lt $deadline) {
        if ($script:QemuProcess -and $script:QemuProcess.HasExited) { return $false }
        $read = 0
        try {
            $read = $Stream.Read($buffer, 0, $buffer.Length)
        } catch [System.IO.IOException] {
            $read = 0
        }
        if ($read -gt 0) {
            $chunk = [System.Text.Encoding]::ASCII.GetString($buffer, 0, $read)
            [void]$Log.Append($chunk)
            [System.IO.File]::AppendAllText($SerialLog, $chunk)
            if ($Log.ToString() -match 'Startup complete') { return $true }
        } else {
            Start-Sleep -Milliseconds 250
        }
    }
    return $false
}

Set-Location -LiteralPath $RepoRoot

if ($TimeoutSec -le 0) { Write-Host 'error: -TimeoutSec must be greater than zero' -ForegroundColor Red; exit 2 }

Write-Host '== QNX 8.0 end-to-end smoke test (Windows) =='
Write-Info "repo:   $RepoRoot"
Write-Info ("mode:   {0}" -f $(if ($DryRun) { 'dry run (nothing is executed)' } else { 'live' }))

try {
    # --- 1. environment ----------------------------------------------------
    Write-Step 'QNX SDP 8.0 environment'
    if (-not $env:QNX_HOST -or -not $env:QNX_TARGET) {
        if ($DryRun) {
            Write-Dry '. .\scripts\win\verify-env.ps1   # QNX_HOST/QNX_TARGET were unset'
        } else {
            Write-Info 'QNX_HOST/QNX_TARGET unset - importing scripts\win\verify-env.ps1'
            . (Join-Path $PSScriptRoot 'verify-env.ps1')
        }
    }
    if ($env:QNX_HOST -and $env:QNX_TARGET) {
        Write-Info "QNX_HOST=$env:QNX_HOST"
        Write-Info "QNX_TARGET=$env:QNX_TARGET"
    } elseif ($DryRun) {
        Write-Dry 'QNX_HOST/QNX_TARGET would still be unset -> exit 3'
    } else {
        Stop-WithError 3 'QNX_HOST/QNX_TARGET still unset - install the QNX SDP 8.0 for Windows (or set QNX_SDP_ROOT to the install root)'
    }

    # --- 2. toolchain / qemu ----------------------------------------------
    Write-Step 'verify-env.ps1 -Strict'
    $verifyScript = Join-Path $PSScriptRoot 'verify-env.ps1'
    if ($DryRun) {
        # Quiet in a dry run: only report the status this machine would get today.
        & $verifyScript -Strict *> $null
        Write-Dry (".\scripts\win\verify-env.ps1 -Strict   # on this machine today: exit {0}; a live run aborts unless 0" -f $LASTEXITCODE)
    } else {
        & $verifyScript -Strict
        if ($LASTEXITCODE -ne 0) {
            Stop-WithError 4 'environment check failed (see the [FAIL] lines above)'
        }
    }

    # --- 3. cross-compile --------------------------------------------------
    Write-Step 'cross-compile the smoke test (make)'
    $makeExe = Get-Command 'make.exe' -ErrorAction SilentlyContinue
    if (-not $makeExe) { $makeExe = Get-Command 'make' -ErrorAction SilentlyContinue }
    if (-not $makeExe) { Stop-WithError 5 'make.exe not found in PATH - install GNU Make for Windows' }

    if ($DryRun) {
        Write-Dry 'make'
        Write-Dry "test -f $BinName"
        Write-Dry "file $BinName   # expect: ELF 64-bit ... for QNX Neutrino"
    } else {
        & $makeExe.Source
        if ($LASTEXITCODE -ne 0) { Stop-WithError 5 'make failed (see the compiler output above)' }
        if (-not (Test-Path -LiteralPath $Target -PathType Leaf)) { Stop-WithError 5 "make finished but $BinName is missing" }
        $fileExe = Get-Command 'file.exe' -ErrorAction SilentlyContinue
        if ($fileExe) {
            Write-Info "file ${BinName}:"
            & $fileExe.Source $BinName | ForEach-Object { Write-Host ("     {0}" -f $_) }
            $fileOutput = & $fileExe.Source $BinName
            if ($fileOutput -notmatch 'QNX') {
                Stop-WithError 5 "$BinName is not a QNX binary (see 'file' above) - it must be built with qcc, not a host compiler"
            }
        } else {
            Write-Info "file.exe is not in PATH - verify the ELF header with: ntox86_64-objdump -p $BinName"
        }
    }

    # --- 4. target image ---------------------------------------------------
    Write-Step 'QEMU target image'
    if ($RebuildImage) {
        $needImage = $true;  $why = '-RebuildImage'
    } elseif (Test-Path -LiteralPath $ImagePath -PathType Leaf) {
        $needImage = $false; $why = ''
    } else {
        $needImage = $true;  $why = 'not built yet'
    }

    if ($needImage) {
        $buildArgs = @()
        if ($RebuildImage) { $buildArgs += '-Clean' }
        $builder = Join-Path $PSScriptRoot 'build-qnx-image.ps1'
        if ($DryRun) {
            Write-Dry (".\scripts\win\build-qnx-image.ps1 {0}   # ({1})" -f ($buildArgs -join ' '), $why)
            Write-Dry "test -f $ImagePath"
        } else {
            Write-Info "building the image ($why) - this takes a few minutes"
            & $builder @buildArgs
            if ($LASTEXITCODE -ne 0) { Stop-WithError 6 'image build failed (see output above)' }
            if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) { Stop-WithError 6 "image build finished but $ImagePath is missing" }
        }
    } else {
        Write-Info "reusing $ImagePath"
    }
    $env:QNX_IMAGE_PATH = $ImagePath

    # --- 5. boot -----------------------------------------------------------
    Write-Step "boot QEMU headless (serial console -> tcp:127.0.0.1:$SerialPort)"
    $format    = Get-DriveFormat -Path $ImagePath
    $qemuArgs  = New-QemuArguments -Path $ImagePath -Ssh $SshPort -Serial $SerialPort -Format $format
    $qemuExe   = Resolve-Qemu

    if ($DryRun) {
        if (-not $qemuExe) { $qemuExe = 'qemu-system-x86_64.exe' }
        Write-Dry "Remove-Item $SerialLog, $QemuOutLog, $QemuErrLog"
        Write-Dry ("Start-Process -FilePath {0} -ArgumentList '{1}' -NoNewWindow -PassThru" -f $qemuExe, ($qemuArgs -join ' '))
        Write-Dry ("connect System.Net.Sockets.TcpClient to 127.0.0.1:{0}" -f $SerialPort)
        Write-Dry ("wait up to {0}s for 'Startup complete' in the serial console" -f $TimeoutSec)
        Write-Dry 'send newline and wait 1000 ms for the root shell prompt'
    } else {
        if (-not $qemuExe) { Stop-WithError 4 'qemu-system-x86_64.exe not found in PATH' }

        Remove-Item -LiteralPath $SerialLog, $QemuOutLog, $QemuErrLog -Force -ErrorAction SilentlyContinue
        $script:QemuProcess = Start-Process -FilePath $qemuExe `
            -ArgumentList ($qemuArgs | ForEach-Object { ConvertTo-QuotedArgument $_ }) `
            -NoNewWindow -PassThru `
            -RedirectStandardOutput $QemuOutLog -RedirectStandardError $QemuErrLog
        Write-Info ("QEMU pid {0}" -f $script:QemuProcess.Id)

        $client    = New-Object System.Net.Sockets.TcpClient
        $connected = $false
        for ($attempt = 0; $attempt -lt 120; $attempt++) {
            try {
                $client.Connect('127.0.0.1', $SerialPort)
                $connected = $true
                break
            } catch {
                if ($script:QemuProcess.HasExited) { break }
                Start-Sleep -Milliseconds 500
            }
        }
        if (-not $connected) {
            Show-Diagnostics
            Stop-WithError 7 ("could not connect to the QEMU serial console on 127.0.0.1:{0} - is the port in use?" -f $SerialPort)
        }
        $script:SerialClient = $client
        $stream = $client.GetStream()
        $stream.ReadTimeout = 1000

        Write-Info ("waiting for 'Startup complete' (timeout {0}s)" -f $TimeoutSec)
        $serialText = New-Object System.Text.StringBuilder
        if (-not (Wait-SerialStartup -Stream $stream -TimeoutSec $TimeoutSec -Log $serialText)) {
            Show-Diagnostics
            Stop-WithError 7 ("no 'Startup complete' in the serial console after {0}s - re-run with -TimeoutSec 300 (serial log: {1})" -f $TimeoutSec, $SerialLog)
        }
        Write-Info 'Startup complete seen'

        # Boot is finished and the shell owns the serial line; a bare newline
        # flushes its prompt so the first command is read cleanly.
        Send-SerialLine -Stream $stream -Text ''
        Wait-SerialQuiet -Stream $stream -Log $serialText -Milliseconds 1000
        Write-Info 'root shell prompt ready'
    }

    # --- 6. sshd in the guest ---------------------------------------------
    Write-Step 'start sshd in the guest without PAM'
    # /etc/ssh does not exist on the QNX 8.0 target and /system/etc/ssh is
    # read-only, so `ssh-keygen -A` fails with "Could not save your private key
    # in /etc/ssh/...: No such file or directory". Generate the host key in the
    # writable /data/home/root instead and point sshd at it explicitly -
    # otherwise it falls back to the read-only /system/etc/ssh paths and dies
    # with "Memory fault (core dumped)".
    $guestCommands = @(
        '[ -f /data/home/root/ssh_host_ed25519_key ] || ssh-keygen -t ed25519 -N "" -f /data/home/root/ssh_host_ed25519_key',
        "grep -v -i -E '^[[:space:]]*(UsePAM|HostKey|PubkeyAuthentication|StrictModes)[[:space:]]' /system/etc/ssh/sshd_config > /data/home/root/sshd_config",
        "printf 'UsePAM no\nHostKey /data/home/root/ssh_host_ed25519_key\nPubkeyAuthentication yes\nStrictModes no\n' >> /data/home/root/sshd_config",
        '/system/bin/sshd -f /data/home/root/sshd_config; echo "sshd_rc=$?"'
    )
    if ($DryRun) {
        foreach ($command in $guestCommands) {
            Write-Dry "guest> $command"
            if ($command -like '*ssh-keygen*') {
                Write-Dry 'pause ~1500 ms for host key generation (draining the serial log)'
            }
        }
    } else {
        foreach ($command in $guestCommands) {
            Write-Info "guest> $command"
            Send-SerialLine -Stream $stream -Text $command
            if ($command -like '*ssh-keygen*') {
                # ssh-keygen is slow under TCG; sshd must not start before the
                # host key exists or it exits and port 22 never opens.
                Wait-SerialQuiet -Stream $stream -Log $serialText -Milliseconds 1500
            } else {
                Wait-SerialQuiet -Stream $stream -Log $serialText -Milliseconds 300
            }
        }
    }

    # --- 7. ssh reachability ----------------------------------------------
    Write-Step "wait for ssh on port $SshPort"
    $sshExe = Get-Command 'ssh.exe' -ErrorAction SilentlyContinue
    if (-not $sshExe) { $sshExe = Get-Command 'ssh' -ErrorAction SilentlyContinue }
    if (-not $sshExe) { Stop-WithError 8 'ssh.exe not found in PATH - install the OpenSSH Client optional feature' }

    $sshArgs = @(
        '-p', "$SshPort",
        '-o', 'StrictHostKeyChecking=no',
        '-o', 'UserKnownHostsFile=NUL',
        '-o', 'BatchMode=yes',
        '-o', 'ConnectTimeout=3',
        '-o', 'LogLevel=ERROR'
    )

    if ($DryRun) {
        Write-Dry ("ssh {0} root@localhost true   # retried for ~30s" -f ($sshArgs -join ' '))
    } else {
        $sshUp = $false
        for ($attempt = 0; $attempt -lt 15; $attempt++) {
            & $sshExe.Source @sshArgs 'root@localhost' 'true' 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { $sshUp = $true; break }
            # Keep the console drained while sshd starts, so its errors are logged.
            Wait-SerialQuiet -Stream $stream -Log $serialText -Milliseconds 2000
        }
        if (-not $sshUp) {
            Show-Diagnostics
            Stop-WithError 8 ("ssh never answered on port {0} - is sshd running in the guest? (serial log: {1})" -f $SshPort, $SerialLog)
        }
        Write-Info 'ssh is up'
    }

    # --- 8. transfer and run ----------------------------------------------
    Write-Step "transfer $BinName into the guest and run it"
    $uploadCommand = "cat > $RemoteBin && chmod +x $RemoteBin"

    if ($DryRun) {
        Write-Dry ("type {0} | ssh {1} root@localhost `"{2}`"" -f $BinName, ($sshArgs -join ' '), $uploadCommand)
        Write-Dry ("ssh {0} root@localhost {1}" -f ($sshArgs -join ' '), $RemoteBin)
        Write-Step 'done (dry run: nothing was executed)'
    } else {
        $uploadExit = Invoke-SshUpload -SshExe $sshExe.Source -SshArgs $sshArgs -SourcePath $Target -RemoteCommand $uploadCommand
        if ($uploadExit -ne 0) { Stop-WithError 8 "transfer of $BinName failed (ssh exited $uploadExit)" }

        Write-Info "running $RemoteBin inside the QNX 8.0 guest:"
        Write-Host '   ---- guest output ----'
        & $sshExe.Source @sshArgs 'root@localhost' $RemoteBin
        $guestExit = $LASTEXITCODE
        Write-Host '   ----------------------'
        if ($guestExit -ne 0) { Stop-WithError 9 "$RemoteBin exited $guestExit inside the guest" }

        Write-Step 'PASS - hello_qnx built for QNX 8.0, booted under QEMU, and ran in the guest'
    }

    $script:ExitCode = 0
}
catch {
    if ($_.Exception -isnot [System.OperationCanceledException]) {
        $script:ExitCode = 1
        Write-Host ''
        Write-Host ("error: {0}" -f $_.Exception.Message) -ForegroundColor Red
        Show-Diagnostics
    }
}
finally {
    if ($script:QemuProcess) {
        try {
            if (-not $script:QemuProcess.HasExited) {
                Write-Info ("cleanup: stopping QEMU pid {0}" -f $script:QemuProcess.Id)
                Stop-Process -Id $script:QemuProcess.Id -Force -ErrorAction SilentlyContinue
                [void]$script:QemuProcess.WaitForExit(5000)
                Write-Info ("cleanup: QEMU pid {0} stopped" -f $script:QemuProcess.Id)
            }
        } catch {
            # The VM is already gone; nothing left to stop.
        }
    }
    if ($script:SerialClient) {
        try { $script:SerialClient.Close() } catch { }
    }
    if ($script:ExitCode -eq 0) {
        Remove-Item -LiteralPath $SerialLog, $QemuOutLog, $QemuErrLog -Force -ErrorAction SilentlyContinue
    } else {
        Write-Info ("serial log: {0}" -f $SerialLog)
    }
}

exit $script:ExitCode
