# Setup-PowellServerHttps.ps1
# Gives PowellServer a free Let's Encrypt HTTPS certificate for
# caeled.geekgalaxy.com, using win-acme (also free). Run it ON PowellServer.
# Right-click -> Run with PowerShell. It asks for Administrator itself.
# When it finishes, tell Muse - he verifies https from outside and flips
# the Everyday Cool links from http to https.

$ErrorActionPreference = 'Stop'
$HostName   = 'caeled.geekgalaxy.com'
$Email      = 'caeled@gmail.com'
$InstallDir = 'C:\win-acme'

# --- Ask for Administrator if we don't have it ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}
Write-Host "== PowellServer HTTPS setup for $HostName ==" -ForegroundColor Cyan

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# --- 1. Get win-acme (latest release, x64) into C:\win-acme ---
if (-not (Test-Path "$InstallDir\wacs.exe")) {
    New-Item -ItemType Directory -Force $InstallDir | Out-Null
    Write-Host "Downloading win-acme..."
    $rel   = Invoke-RestMethod 'https://api.github.com/repos/win-acme/win-acme/releases/latest' -Headers @{ 'User-Agent' = 'PowellServer-Setup' }
    $asset = $rel.assets | Where-Object { $_.name -match 'x64\.pluggable\.zip$' -and $_.name -notmatch 'trimmed' } | Select-Object -First 1
    if (-not $asset) { throw "Could not find the win-acme x64 download. Screenshot this window to Muse." }
    $zip = "$env:TEMP\win-acme.zip"
    Invoke-WebRequest $asset.browser_download_url -OutFile $zip
    Expand-Archive $zip -DestinationPath $InstallDir -Force
    Write-Host "win-acme installed in $InstallDir"
} else {
    Write-Host "win-acme already in $InstallDir"
}

# --- 2. Find the IIS site that serves the wwwroot ---
Import-Module WebAdministration
$site = Get-Website | Where-Object { $_.PhysicalPath -eq 'C:\inetpub\wwwroot' } | Select-Object -First 1
if (-not $site) { $site = Get-Website | Select-Object -First 1 }
Write-Host "IIS site: $($site.Name) (id $($site.Id), path $($site.PhysicalPath))"

# --- 3. Ask Let's Encrypt for the certificate (unattended) ---
Push-Location $InstallDir
Write-Host "Requesting certificate from Let's Encrypt (free)..."
& .\wacs.exe --target iis --siteid $site.Id --accepttos --emailaddress $Email
$wacsExit = $LASTEXITCODE
Pop-Location
Write-Host "win-acme exit code: $wacsExit"

# --- 4. Check what we got: an https binding on the site ---
$binding = Get-WebBinding -Name $site.Name -Protocol https -ErrorAction SilentlyContinue
if (-not $binding) {
    Write-Host "No https binding from the IIS route - trying the manual route for $HostName..." -ForegroundColor Yellow
    Push-Location $InstallDir
    & .\wacs.exe --target manual --host $HostName --accepttos --emailaddress $Email --store certificatestore --installation iis --siteid $site.Id
    Pop-Location
    $binding = Get-WebBinding -Name $site.Name -Protocol https -ErrorAction SilentlyContinue
}

Write-Host ""
if ($binding) {
    Write-Host "DONE: HTTPS is bound on $($site.Name) -> $($binding.bindingInformation)" -ForegroundColor Green
    Write-Host "Tell Muse it finished - he will test https://$HostName from outside and flip the links."
} else {
    Write-Host "NOT DONE: no HTTPS binding yet." -ForegroundColor Red
    Write-Host "Screenshot the whole output of this window to Muse before closing it."
}
Write-Host "Press Enter to close."
Read-Host
