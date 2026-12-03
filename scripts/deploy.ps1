<#
.SYNOPSIS
One-click remote deployment (or rollback) of the OpenWrt dual-uplink setup from Windows.
Reads settings from .env, bundles openwrt/, executes openwrt/install.sh over SSH,
and renders clash-verge-wwan-dialer.local.js.
#>
param(
    [switch]$Rollback
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "common.ps1")

$cfg = Read-RepoEnv -RepoRoot $RepoRoot
$sshHost = $cfg["OPENWRT_SSH_HOST"]
$sshUser = if ($cfg["OPENWRT_SSH_USER"]) { $cfg["OPENWRT_SSH_USER"] } else { "root" }
$sshPass = $cfg["OPENWRT_SSH_PASS"]

if (-not $sshHost -or -not $sshPass -or $sshPass -eq "YOUR_OPENWRT_ROOT_PASSWORD") {
    throw "Please set OPENWRT_SSH_HOST and OPENWRT_SSH_PASS in .env before running deploy.ps1."
}

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("openwrt_dualwan_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

function Invoke-SshWithInputFile {
    param(
        [string]$PipeHelperPy,
        [string]$InputFile,
        [string[]]$SshArgs,
        [string]$RemoteCmd
    )
    $allArgs = @($PipeHelperPy, $InputFile) + $SshArgs + @($RemoteCmd)
    & python @allArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Remote command '$RemoteCmd' failed with exit code $LASTEXITCODE"
    }
}

try {
    $askpassCmd = Join-Path $tmpDir "askpass.cmd"
    [System.IO.File]::WriteAllText($askpassCmd, "@echo off`r`npython -c `"import os; print(os.environ['OPENWRT_DEPLOY_PASS'])`"`r`n", [System.Text.Encoding]::ASCII)

    $pipeHelperPy = Join-Path $tmpDir "ssh_pipe.py"
    [System.IO.File]::WriteAllText($pipeHelperPy, "import subprocess, sys`nwith open(sys.argv[1], 'rb') as f:`n    data = f.read()`nsys.exit(subprocess.run(['ssh'] + sys.argv[2:], input=data).returncode)`n", [System.Text.UTF8Encoding]::new($false))

    $knownHosts = Join-Path $RepoRoot "known_hosts"
    $env:OPENWRT_DEPLOY_PASS = $sshPass
    $env:SSH_ASKPASS = $askpassCmd
    $env:SSH_ASKPASS_REQUIRE = "force"
    $env:DISPLAY = "1"

    $sshArgs = @(
        "-o", "PubkeyAuthentication=no",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "UserKnownHostsFile=$knownHosts",
        "-o", "ConnectTimeout=20",
        "-o", "ServerAliveInterval=15",
        "$sshUser@$sshHost"
    )

    if ($Rollback) {
        Write-Host "[*] Rolling back OpenWrt on $sshUser@$sshHost..."
        $rbLf = ([System.IO.File]::ReadAllText((Join-Path $RepoRoot "openwrt\rollback.sh"), [System.Text.Encoding]::UTF8)) -replace "`r`n", "`n"
        $rbFile = Join-Path $tmpDir "rollback_lf.sh"
        [System.IO.File]::WriteAllText($rbFile, $rbLf, [System.Text.UTF8Encoding]::new($false))
        Invoke-SshWithInputFile -PipeHelperPy $pipeHelperPy -InputFile $rbFile -SshArgs $sshArgs -RemoteCmd "sh -s"
        Write-Host "[+] Rollback complete."
        return
    }

    # Pack openwrt/ into a tar.gz bundle with LF line endings
    $bundlePath = Join-Path $tmpDir "openwrt-bundle.tar.gz"
    $openwrtDir = Join-Path $RepoRoot "openwrt"
    $pyPack = @"
import os, tarfile, io
root = r'''$openwrtDir'''
out = r'''$bundlePath'''
with tarfile.open(out, 'w:gz') as tf:
    for dirpath, _, filenames in os.walk(root):
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace('\\', '/')
            with open(full, 'rb') as f:
                data = f.read().replace(b'\r\n', b'\n')
            ti = tarfile.TarInfo(rel)
            ti.size = len(data)
            ti.mode = 0o755 if rel.endswith('.sh') or '/bin/' in rel or '/hotplug.d/' in rel or '/pbr.user.' in rel else 0o644
            tf.addfile(ti, io.BytesIO(data))
"@
    python -c $pyPack
    if ($LASTEXITCODE -ne 0) { throw "Failed to pack openwrt bundle." }

    Write-Host "[*] Uploading bundle to ${sshUser}@${sshHost}:/root/dualwan-setup..."
    Invoke-SshWithInputFile -PipeHelperPy $pipeHelperPy -InputFile $bundlePath -SshArgs $sshArgs -RemoteCmd "rm -rf /root/dualwan-setup && mkdir -p /root/dualwan-setup && tar -xzf - -C /root/dualwan-setup"

    $exportKeys = @(
        "OPENWRT_LAN_IP", "OPENWRT_LAN_PREFIX", "MIGRATE_STATIC_LEASES",
        "WWAN_RADIO", "WWAN_SSID", "WWAN_ENCRYPTION", "WWAN_KEY",
        "SOCKS5_PORT", "SOCKS5_USER", "SOCKS5_PASS", "APK_MIRROR_BASE",
        "DOH_DOMESTIC_URL", "DOH_DOMESTIC_BOOTSTRAP",
        "DOH_FOREIGN_1_URL", "DOH_FOREIGN_1_BOOTSTRAP",
        "DOH_FOREIGN_2_URL", "DOH_FOREIGN_2_BOOTSTRAP",
        "CN_IP_URL", "GFW_DOMAIN_URL", "GFW_FALLBACK_URL"
    )
    $envExports = foreach ($k in $exportKeys) {
        if ($cfg.ContainsKey($k) -and $cfg[$k] -ne "") {
            "export $k=" + (ConvertTo-ShSingleQuoted $cfg[$k])
        }
    }
    $runCmd = ($envExports -join "`n") + "`nsh /root/dualwan-setup/install.sh`n"
    $runFile = Join-Path $tmpDir "run_install.sh"
    [System.IO.File]::WriteAllText($runFile, ($runCmd -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))

    Write-Host "[*] Executing install.sh on $sshUser@$sshHost..."
    Invoke-SshWithInputFile -PipeHelperPy $pipeHelperPy -InputFile $runFile -SshArgs $sshArgs -RemoteCmd "sh -s"

    & (Join-Path $PSScriptRoot "render-client.ps1")
    Write-Host "[DONE] Deployment finished cleanly."
}
finally {
    Remove-Item Env:OPENWRT_DEPLOY_PASS -ErrorAction SilentlyContinue
    if (Test-Path $tmpDir) {
        Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
