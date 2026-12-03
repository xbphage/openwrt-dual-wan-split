# Render personalized clash-verge-wwan-dialer.local.js from .env and client/clash-verge-wwan-dialer.js.
$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "common.ps1")

$cfg = Read-RepoEnv -RepoRoot $RepoRoot
$tplPath = Join-Path $RepoRoot "client\clash-verge-wwan-dialer.js"
$outPath = Join-Path $RepoRoot "clash-verge-wwan-dialer.local.js"

$content = [System.IO.File]::ReadAllText($tplPath, [System.Text.Encoding]::UTF8)
$content = $content.Replace("__OPENWRT_LAN_IP__", $cfg["OPENWRT_LAN_IP"])
$content = $content.Replace("__SOCKS5_PORT__", $cfg["SOCKS5_PORT"])
$content = $content.Replace("__SOCKS5_USER__", $cfg["SOCKS5_USER"])
$content = $content.Replace("__SOCKS5_PASS__", $cfg["SOCKS5_PASS"])
$content = $content.Replace("__OPENWRT_LAN_CIDR__", $cfg["OPENWRT_LAN_CIDR"])

[System.IO.File]::WriteAllText($outPath, $content, [System.Text.UTF8Encoding]::new($false))
Write-Host "[+] Generated $outPath"
