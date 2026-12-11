# TokeerDRM setup
# Usage:
#   $AppID='3321460'; $LuaToolsTicket='<ticket>'; irm 'https://luatools.vercel.app/TokeerDRM.ps1' | iex
#   $AppID='3321460'; irm 'https://luatools.vercel.app/TokeerDRM.ps1' | iex
#   $LuaToolsInstallOnly=1; irm 'https://luatools.vercel.app/TokeerDRM.ps1' | iex
#
# Installs TokeerDRM (or updates it), then opens it on the Validate tab for the game.
# With a ticket the report goes straight to the ticket, and on Steam tickets the app
# applies the code and starts the game once the ticket sends it.
#
# Steam update lock:
#   $AppID='3321460'; $LuaToolsLockOnly=1;     irm 'https://luatools.vercel.app/TokeerDRM.ps1' | iex
#   $AppID='3321460'; $LuaToolsAllowUpdates=1; irm 'https://luatools.vercel.app/TokeerDRM.ps1' | iex
#   $LuaToolsNoLock=1; ...   # validate without locking updates

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if ((-not $LuaToolsInstallOnly) -and (-not $AppID -or [string]::IsNullOrWhiteSpace($AppID))) {
    $AppID = Read-Host "Enter Steam AppID"
}
$AppID = "$AppID".Trim()

# Games Devuvo.ps1 version-locks to an older build never get the read-only flag,
# the downgrade fails with DISK WRITE ERROR otherwise. Keep in sync with Devuvo.ps1.
$versionLockedAppIds = @('3405690')
function Get-SteamPath {
    foreach ($k in @('HKCU:\Software\Valve\Steam',
                     'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam',
                     'HKLM:\SOFTWARE\Valve\Steam')) {
        try {
            $item = Get-ItemProperty -Path $k -ErrorAction Stop
            foreach ($name in 'SteamPath', 'InstallPath') {
                if ($item.$name -and (Test-Path -LiteralPath $item.$name)) { return $item.$name }
            }
        }
        catch {}
    }
    return $null
}

function Get-SteamAppManifest {
    param([string]$AppID)
    $steam = Get-SteamPath
    if (-not $steam) { return $null }
    $roots = @((Join-Path $steam 'steamapps'))
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($vdf), '"path"\s+"([^"]+)"')) {
            $roots += (Join-Path ($m.Groups[1].Value -replace '\\\\', '\') 'steamapps')
        }
    }
    foreach ($root in ($roots | Select-Object -Unique)) {
        $acf = Join-Path $root "appmanifest_$AppID.acf"
        if (Test-Path -LiteralPath $acf) { return $acf }
    }
    return $null
}

function Set-SteamUpdateLock {
    param([string]$AppID, [bool]$Lock = $true)
    if (-not $AppID) {
        Write-Host "[!] No AppID provided for the update lock." -ForegroundColor Yellow
        return
    }
    $acf = Get-SteamAppManifest -AppID $AppID
    if (-not $acf) {
        Write-Host "[!] appmanifest_$AppID.acf not found - is the game installed through Steam?" -ForegroundColor Yellow
        return
    }
    $versionLocked = $versionLockedAppIds -contains "$AppID"
    try {
        $file = Get-Item -LiteralPath $acf
        if ($file.IsReadOnly) { $file.IsReadOnly = $false }

        $behavior = if ($Lock) { '1' } else { '0' }
        $text = [System.IO.File]::ReadAllText($acf)
        if ($text -match '"AutoUpdateBehavior"\s+"\d+"') {
            $text = [regex]::Replace($text, '("AutoUpdateBehavior"\s+")\d+(")', "`${1}$behavior`${2}")
        }
        else {
            $text = [regex]::Replace($text, '("appid"\s+"\d+"\s*\r?\n)',
                "`$1`t`"AutoUpdateBehavior`"`t`t`"$behavior`"`r`n", 1)
        }
        [System.IO.File]::WriteAllText($acf, $text, (New-Object System.Text.UTF8Encoding($false)))

        if ($Lock) {
            if (-not $versionLocked) { (Get-Item -LiteralPath $acf).IsReadOnly = $true }
            Write-Host "[+] Steam updates LOCKED for AppID $AppID" -ForegroundColor Green
            Write-Host "    To re-enable updates later:" -ForegroundColor DarkGray
            Write-Host "      `$AppID='$AppID'; `$LuaToolsAllowUpdates=1; irm 'https://luatools.vercel.app/TokeerDRM.ps1' | iex" -ForegroundColor DarkGray
        }
        else {
            Write-Host "[+] Steam updates RE-ENABLED for AppID $AppID (you can update the game normally now)." -ForegroundColor Green
        }
    }
    catch {
        Write-Host "[-] Could not change the update lock for $AppID : $($_.Exception.Message)" -ForegroundColor Red
    }
}

if ($LuaToolsAllowUpdates) {
    Set-SteamUpdateLock -AppID $AppID -Lock $false
    return
}
if ($LuaToolsLockOnly) {
    Set-SteamUpdateLock -AppID $AppID -Lock $true
    return
}

$ErrorActionPreference = "Continue"

function Stop-WithMessage {
    param([string]$Text)
    Write-Host $Text -ForegroundColor Red
    Write-Host "Press any key to exit..."
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
}

function Get-WritableDir {
    param([string[]]$Candidates)
    foreach ($dir in $Candidates) {
        if ([string]::IsNullOrWhiteSpace($dir) -or $dir -match '~\d') { continue }
        try {
            New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
            $probe = Join-Path $dir ".lt_write_test"
            [IO.File]::WriteAllText($probe, "ok")
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            return $dir
        }
        catch { }
    }
    return $null
}

function Get-DownloadsFolder {
    try {
        $p = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if ($p) { return [Environment]::ExpandEnvironmentVariables($p) }
    }
    catch { }
    return $null
}

# Where TokeerDRM already lives: it registers tokeerdrm:// to its own exe on every start.
function Get-InstalledTokeerDRM {
    try {
        $key = Get-Item -LiteralPath 'HKCU:\Software\Classes\tokeerdrm\shell\open\command' -ErrorAction Stop
        $cmd = "$($key.GetValue(''))"
        if ($cmd -match '^\s*"([^"]+\.exe)"' -and (Test-Path -LiteralPath $Matches[1])) { return $Matches[1] }
    }
    catch { }
    return $null
}

function ConvertTo-Version {
    param([string]$Text)
    $t = ("$Text" -replace '^[vV]', '').Trim()
    $parts = @($t.Split('.') | ForEach-Object { [int]("0" + ($_ -replace '\D', '')) })
    while ($parts.Count -lt 4) { $parts += 0 }
    return New-Object Version($parts[0], $parts[1], $parts[2], $parts[3])
}

function Get-ExeVersion {
    param([string]$Path)
    try { return ConvertTo-Version (Get-Item -LiteralPath $Path).VersionInfo.FileVersion }
    catch { return ConvertTo-Version "0" }
}

$userHome = [Environment]::GetFolderPath("UserProfile")
$localApp = [Environment]::GetFolderPath("LocalApplicationData")
$sysDrive = if ($env:SystemDrive) { $env:SystemDrive } else { "C:" }

$exePath = Get-InstalledTokeerDRM
if (-not $exePath) {
    $downloadsFolder = Get-DownloadsFolder
    $installRoot = Get-WritableDir @(
        $(if ($downloadsFolder) { Join-Path $downloadsFolder "TokeerDRM" }),
        (Join-Path $userHome "Downloads\TokeerDRM"),
        (Join-Path $localApp "TokeerDRM\app"),
        (Join-Path $sysDrive "LuaTools\TokeerDRM")
    )
    if (-not $installRoot) {
        Stop-WithMessage "[-] Could not find a folder this account can write to. Run PowerShell as Administrator and try again."
        return
    }
    $exePath = Join-Path $installRoot "TokeerDRM.exe"
}
$tempRoot = Get-WritableDir @(
    (Join-Path $localApp "Temp\TokeerDRM"),
    (Join-Path $env:TEMP "TokeerDRM"),
    (Split-Path -Parent $exePath)
)

Write-Host "[*] Checking for the latest TokeerDRM..." -ForegroundColor Cyan
$release = $null
foreach ($u in @('https://luastools.xyz/app/latest',
                 'https://git.lua.tools/api/v1/repos/luatools-dedivision/TokeerDRM-App/releases/latest')) {
    try {
        $r = Invoke-RestMethod -Uri $u -TimeoutSec 20 -Headers @{ "User-Agent" = "TokeerDRM"; "Cache-Control" = "no-cache" }
        if ($r.tag_name -and $r.assets) { $release = $r; break }
    }
    catch { }
}

$haveExe = Test-Path -LiteralPath $exePath
$needDownload = -not $haveExe
$asset = $null
if ($release) {
    $asset = @($release.assets | Where-Object { $_.name -like '*.exe' })[0]
    if ($haveExe -and $asset -and ((Get-ExeVersion $exePath) -lt (ConvertTo-Version $release.tag_name))) {
        $needDownload = $true
    }
}
elseif (-not $haveExe) {
    Stop-WithMessage "[-] Couldn't reach the TokeerDRM download server. Check your connection (or turn on Cloudflare WARP) and run the command again."
    return
}

if ($needDownload) {
    if (-not $asset -or -not $tempRoot) {
        Stop-WithMessage "[-] Couldn't find the TokeerDRM download. Try again in a minute."
        return
    }
    $tag = [uri]::EscapeDataString($release.tag_name)
    $name = [uri]::EscapeDataString($asset.name)
    $sources = @("https://luastools.xyz/app/asset?tag=$tag&name=$name")
    if ($asset.browser_download_url) { $sources += $asset.browser_download_url }
    $sources += "https://git.lua.tools/luatools-dedivision/TokeerDRM-App/releases/download/$tag/$name"
    $want = [long]("0" + $asset.size)
    $tmpExe = Join-Path $tempRoot "TokeerDRM.download.exe"

    $downloaded = $false
    $oldProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"   # the progress bar makes downloads crawl
    foreach ($url in ($sources | Select-Object -Unique)) {
        try {
            Write-Host "[*] Downloading TokeerDRM $($release.tag_name)..." -ForegroundColor Cyan
            Write-Host "    $url" -ForegroundColor DarkGray
            Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
            Invoke-WebRequest -Uri $url -OutFile $tmpExe -UseBasicParsing -TimeoutSec 300 -Headers @{ "User-Agent" = "TokeerDRM" } -ErrorAction Stop
            $got = (Get-Item -LiteralPath $tmpExe).Length
            if (($want -gt 0 -and $got -eq $want) -or ($want -le 0 -and $got -gt 5MB)) { $downloaded = $true; break }
            Write-Host "    [!] Download came back incomplete, trying the next server." -ForegroundColor Yellow
        }
        catch {
            Write-Host "    [!] $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    $ProgressPreference = $oldProgress

    if (-not $downloaded) {
        Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
        if (-not $haveExe) {
            Stop-WithMessage "[-] Could not download TokeerDRM. Turn on Cloudflare WARP or pause your antivirus web protection, then run the command again."
            return
        }
        Write-Host "[!] Couldn't update TokeerDRM, opening the copy you already have." -ForegroundColor Yellow
    }
    else {
        Get-Process -Name "TokeerDRM" -ErrorAction SilentlyContinue | ForEach-Object {
            try { Stop-Process -Id $_.Id -Force -ErrorAction Stop } catch { }
        }
        $placed = $false
        for ($i = 0; $i -lt 6 -and -not $placed; $i++) {
            Start-Sleep -Milliseconds 700
            try {
                Copy-Item -LiteralPath $tmpExe -Destination $exePath -Force -ErrorAction Stop
                $placed = $true
            }
            catch { }
        }
        Remove-Item -LiteralPath $tmpExe -Force -ErrorAction SilentlyContinue
        if (-not $placed -and -not $haveExe) {
            Stop-WithMessage "[-] Couldn't save TokeerDRM to $exePath. Your antivirus may be blocking it."
            return
        }
        Write-Host "[+] TokeerDRM $($release.tag_name) is ready." -ForegroundColor Green
    }
}
Unblock-File -LiteralPath $exePath -ErrorAction SilentlyContinue

$ticket = "$LuaToolsTicket".Trim().ToLower()
if ($ticket -notmatch '^[a-z0-9]{20,40}$') { $ticket = "" }

$launchArgs = @()
if (-not $LuaToolsInstallOnly -and $AppID -match '^\d+$') {
    $uri = "tokeerdrm://validate?appid=$AppID"
    if ($ticket) { $uri += "&ticket=$ticket" }
    $launchArgs = @("`"$uri`"")
}

try {
    $startInfo = @{
        FilePath         = $exePath
        WorkingDirectory = (Split-Path -Parent $exePath)
        PassThru         = $true
        ErrorAction      = "Stop"
    }
    if ($launchArgs.Count) { $startInfo.ArgumentList = $launchArgs }
    $proc = Start-Process @startInfo
    Start-Sleep -Seconds 3
    if ($proc.HasExited -and $proc.ExitCode -ne 0) {
        $dir = Split-Path -Parent $exePath
        Stop-WithMessage ("[-] TokeerDRM closed right after starting (exit $($proc.ExitCode)). This is almost always your antivirus. " +
            "Add this folder to its exclusions and run the command again:`n    $dir")
        return
    }
}
catch {
    Stop-WithMessage "[-] Couldn't start TokeerDRM: $($_.Exception.Message)`n    File: $exePath"
    return
}

if ($launchArgs.Count) {
    Write-Host "[+] TokeerDRM is open and checking AppID $AppID." -ForegroundColor Green
    if ($ticket) {
        Write-Host "    Approve the Windows prompt. The result goes to your ticket by itself." -ForegroundColor Green
    }
    if (-not $ticket -and -not $LuaToolsNoLock) {
        Set-SteamUpdateLock -AppID $AppID -Lock $true
    }
}
else {
    Write-Host "[+] TokeerDRM is open." -ForegroundColor Green
}
Write-Host "    You can close this window." -ForegroundColor DarkGray
