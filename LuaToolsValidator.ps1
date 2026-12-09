# LuaTools Validator bootstrap
# Usage:
#   $LuaToolsInstallOnly=1; irm 'https://luatools.vercel.app/LuaToolsValidator.ps1' | iex
#   $AppID='3321460'; irm 'https://luatools.vercel.app/LuaToolsValidator.ps1' | iex
#
# Steam update lock (keeps a game frozen so an update can't break activation):
#   $AppID='3321460'; $LuaToolsLockOnly=1;    irm 'https://luatools.vercel.app/LuaToolsValidator.ps1' | iex   # lock only
#   $AppID='3321460'; $LuaToolsAllowUpdates=1; irm 'https://luatools.vercel.app/LuaToolsValidator.ps1' | iex   # undo / re-enable updates
#   $LuaToolsNoLock=1; ...   # validate but DON'T lock updates

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if ((-not $LuaToolsInstallOnly) -and (-not $AppID -or [string]::IsNullOrWhiteSpace($AppID))) {
    $AppID = Read-Host "Enter Steam AppID"
}

# ---------------------------------------------------------------------------
# Steam update lock
# After a game is activated, a Steam update can change the build and break the
# Denuvo activation. These helpers freeze a game at its current build by editing
# its appmanifest_<appid>.acf (AutoUpdateBehavior = 1, i.e. update on launch
# only) and marking the manifest read-only so Steam can't silently update it.
# ---------------------------------------------------------------------------

# Games Devuvo.ps1 version-locks to an older build. These are held on their build
# by the manifest pin in the lua, and the downgrade needs Steam to be able to
# write app state, so they never get the read-only flag: with it set the download
# fails as DISK WRITE ERROR. Keep in sync with $versionLockedGames in Devuvo.ps1.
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
        # ReadAllText, not Get-Content: the vdf is UTF-8 and Windows PowerShell
        # 5.1 would decode it with the machine's ANSI codepage, turning a library
        # folder with a non-ASCII name into mojibake and losing that library.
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
    if (-not $AppID -or [string]::IsNullOrWhiteSpace($AppID)) {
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
        # Clear read-only so we can edit the file. On a version-locked game it
        # stays cleared, which also repairs anyone an older run left stuck.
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
        # Set-Content -Encoding UTF8 writes a BOM on 5.1, and this file had none.
        [System.IO.File]::WriteAllText($acf, $text, (New-Object System.Text.UTF8Encoding($false)))

        if ($Lock) {
            if (-not $versionLocked) { (Get-Item -LiteralPath $acf).IsReadOnly = $true }
            Write-Host "[+] Steam updates LOCKED for AppID $AppID" -ForegroundColor Green
            Write-Host "    $acf" -ForegroundColor DarkGray
            Write-Host "    The game is frozen at its current build, so a Steam update can't break the activation." -ForegroundColor DarkGray
            Write-Host "    To re-enable updates later:" -ForegroundColor DarkGray
            Write-Host "      `$AppID='$AppID'; `$LuaToolsAllowUpdates=1; irm 'https://luatools.vercel.app/LuaToolsValidator.ps1' | iex" -ForegroundColor DarkGray
        }
        else {
            Write-Host "[+] Steam updates RE-ENABLED for AppID $AppID (you can update the game normally now)." -ForegroundColor Green
        }
    }
    catch {
        Write-Host "[-] Could not change the update lock for $AppID : $($_.Exception.Message)" -ForegroundColor Red
    }
}

# Stand-alone modes that don't need the validator .exe:
if ($LuaToolsAllowUpdates) {
    Set-SteamUpdateLock -AppID $AppID -Lock $false
    return
}
if ($LuaToolsLockOnly) {
    Set-SteamUpdateLock -AppID $AppID -Lock $true
    return
}

$ErrorActionPreference = "Continue"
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

$userHome = [Environment]::GetFolderPath("UserProfile")
$localApp = [Environment]::GetFolderPath("LocalApplicationData")
$sysDrive = if ($env:SystemDrive) { $env:SystemDrive } else { "C:" }

$tempRoot = Get-WritableDir @(
    (Join-Path $localApp "Temp\LuaToolsValidator"),
    (Join-Path $env:TEMP "LuaToolsValidator"),
    (Join-Path $localApp "LuaToolsValidator\tmp"),
    (Join-Path $sysDrive "LuaTools\tmp")
)
$downloadsFolder = Get-DownloadsFolder
$installRoot = Get-WritableDir @(
    $(if ($downloadsFolder) { Join-Path $downloadsFolder "LuaToolsValidator" }),
    (Join-Path $userHome "Downloads\LuaToolsValidator"),
    (Join-Path $localApp "LuaToolsValidator\app"),
    (Join-Path $sysDrive "LuaTools\LuaToolsValidator")
)
if (-not $tempRoot -or -not $installRoot) {
    Write-Host "[-] Could not find a folder this account can write to." -ForegroundColor Red
    Write-Host "    Run PowerShell as Administrator and try again." -ForegroundColor Yellow
    Write-Host "Press any key to exit..."
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
    exit 1
}
$exePath = Join-Path $installRoot "LuaToolsValidator.exe"
$downloadPath = Join-Path $tempRoot "LuaToolsValidator.latest.exe"

# Update the tag on each new release.
$validatorTag = "v1.0.1"
$validatorUrls = @(
    # Our Cloudflare mirror first: some networks have a bad route to the Forgejo
    # box and time out on it.
    "https://luastools.xyz/app/validator?tag=$validatorTag&name=LuaToolsValidator.exe"
    # Forgejo (self-hosted, not the flagged github account): works anonymously and
    # on networks that block github.com.
    "https://git.lua.tools/luatools-dedivision/LuaToolsValidator/releases/download/$validatorTag/LuaToolsValidator.exe"
)

$downloaded = $false
$oldProgress = $ProgressPreference
$ProgressPreference = "SilentlyContinue"   # the progress bar makes downloads crawl
foreach ($url in $validatorUrls) {
    try {
        Write-Host "[*] Downloading latest LuaTools Validator..." -ForegroundColor Cyan
        Write-Host "    $url" -ForegroundColor DarkGray
        $headers = @{
            "Cache-Control" = "no-cache"
            "Pragma"        = "no-cache"
        }
        Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
        Invoke-WebRequest -Uri $url -OutFile $downloadPath -UseBasicParsing -Headers $headers -TimeoutSec 60 -ErrorAction Stop

        if ((Test-Path -LiteralPath $downloadPath) -and ((Get-Item -LiteralPath $downloadPath).Length -gt 100KB)) {
            $downloaded = $true
            break
        }
    }
    catch {
        Write-Host "    [!] Mirror failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}
$ProgressPreference = $oldProgress

if (-not $downloaded) {
    Write-Host "[-] Could not download LuaTools Validator from any mirror." -ForegroundColor Red
    Write-Host "    Fallback: run Devuvo.ps1 directly or try again later." -ForegroundColor Yellow
    Write-Host "Press any key to exit..."
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
    exit 1
}

Write-Host "[*] Replacing old LuaTools Validator..." -ForegroundColor Cyan
Get-Process -Name "LuaToolsValidator" -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        Stop-Process -Id $_.Id -Force -ErrorAction Stop
    }
    catch { }
}
Start-Sleep -Milliseconds 500

try {
    if (Test-Path -LiteralPath $exePath) {
        Remove-Item -LiteralPath $exePath -Force -ErrorAction Stop
    }
}
catch {
    Write-Host "    [!] Old app was locked; trying overwrite anyway." -ForegroundColor Yellow
}

Copy-Item -LiteralPath $downloadPath -Destination $exePath -Force
Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $tempRoot "LuaToolsValidator.exe") -Force -ErrorAction SilentlyContinue

Write-Host "[+] LuaTools Validator is updated." -ForegroundColor Green
Unblock-File -LiteralPath $exePath -ErrorAction SilentlyContinue

function Test-DotNet10DesktopRuntime {
    $roots = @("$env:ProgramFiles\dotnet", "${env:ProgramFiles(x86)}\dotnet")
    foreach ($root in $roots) {
        if ($root -and (Get-ChildItem -Path (Join-Path $root "shared\Microsoft.WindowsDesktop.App") -Directory -Filter "10.*" -ErrorAction SilentlyContinue)) {
            return $true
        }
    }
    try {
        $runtimes = & dotnet --list-runtimes 2>$null
        return [bool]($runtimes | Where-Object { $_ -match '^Microsoft\.WindowsDesktop\.App\s+10\.' })
    }
    catch {
        return $false
    }
}

function Install-DotNet10FromMicrosoft {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64" -or $env:PROCESSOR_ARCHITEW6432 -eq "ARM64") { "arm64" } else { "x64" }
    $url = "https://aka.ms/dotnet/10.0/windowsdesktop-runtime-win-$arch.exe"
    $installer = Join-Path $tempRoot "windowsdesktop-runtime-10-win-$arch.exe"
    Write-Host "[*] Downloading .NET 10 Desktop Runtime from Microsoft..." -ForegroundColor Cyan
    Write-Host "    $url" -ForegroundColor DarkGray
    $ProgressPreference = "SilentlyContinue"
    Invoke-WebRequest -Uri $url -OutFile $installer -UseBasicParsing -TimeoutSec 300 -ErrorAction Stop
    Unblock-File -LiteralPath $installer -ErrorAction SilentlyContinue
    Write-Host "[*] Installing .NET 10 Desktop Runtime, this can take a minute..." -ForegroundColor Cyan
    $p = Start-Process -FilePath $installer -ArgumentList "/install", "/quiet", "/norestart" -Wait -PassThru
    Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
    # 3010 = installed, reboot pending. 1641 = installed, reboot started.
    if ($p.ExitCode -notin 0, 3010, 1641) {
        throw "installer exited with code $($p.ExitCode)"
    }
}

function Install-DotNet10DesktopRuntime {
    if (Test-DotNet10DesktopRuntime) {
        Write-Host "[+] .NET 10 Desktop Runtime is already installed." -ForegroundColor Green
        return $true
    }

    Write-Host "[*] .NET 10 Desktop Runtime is missing. Installing it now..." -ForegroundColor Cyan
    try {
        $winget = Get-Command winget -ErrorAction SilentlyContinue
        if ($winget) {
            try {
                & winget install --id Microsoft.DotNet.DesktopRuntime.10 -e --accept-package-agreements --accept-source-agreements --silent
                if ($LASTEXITCODE -ne 0) {
                    throw "winget exited with code $LASTEXITCODE"
                }
            }
            catch {
                Write-Host "    [!] winget install failed ($($_.Exception.Message)), downloading it directly." -ForegroundColor Yellow
            }
        }
        if (-not (Test-DotNet10DesktopRuntime)) {
            Install-DotNet10FromMicrosoft
        }
    }
    catch {
        Write-Host "[-] Could not auto-install .NET 10 Desktop Runtime: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "    Install it manually, then run this command again:" -ForegroundColor Yellow
        Write-Host "    https://dotnet.microsoft.com/en-us/download/dotnet/10.0" -ForegroundColor Yellow
        Write-Host "Press any key to exit..."
        $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        exit 1
    }

    if (Test-DotNet10DesktopRuntime) {
        Write-Host "[+] .NET 10 Desktop Runtime installed successfully." -ForegroundColor Green
        return $true
    }

    Write-Host "[-] .NET 10 Desktop Runtime was installed but is not visible yet." -ForegroundColor Red
    Write-Host "    Restart PowerShell or Windows, then run this command again." -ForegroundColor Yellow
    Write-Host "Press any key to exit..."
    $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
    exit 1
}

function Show-LuaError {
    param([string]$Title, [string]$Message)
    Write-Host ""
    Write-Host ("=" * 64) -ForegroundColor Red
    Write-Host "  $Title" -ForegroundColor Red
    Write-Host ("=" * 64) -ForegroundColor Red
    foreach ($line in ($Message -split "`n")) { Write-Host "  $line" -ForegroundColor Yellow }
    Write-Host ("=" * 64) -ForegroundColor Red
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $form = New-Object System.Windows.Forms.Form
        $form.TopMost = $true
        [System.Windows.Forms.MessageBox]::Show($form, $Message, $Title,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch {}
}

function Get-ValidatorCrashHelp {
    param([int]$Code)
    # Common .NET CLR / Windows exit codes seen when the validator dies on launch.
    switch ($Code) {
        -2146233082 { return ".NET runtime execution failure (0x80131506).`n`nThis is almost always your ANTIVIRUS interfering with the app, or a corrupted / incompatible .NET 10 Desktop Runtime." }
        -2146233088 { return "Unhandled .NET exception (0x80131500) on startup." }
        -1073741819 { return "Access violation 0xC0000005 - usually antivirus tampering or a corrupted file." }
        -1073741515 { return "A required DLL is missing (0xC0000135). The .NET 10 Desktop Runtime is not actually installed/registered." }
        default      { return ("Exit code {0} (0x{1:X8})." -f $Code, ($Code -band 0xFFFFFFFF)) }
    }
}

function Start-LuaToolsValidator {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList = @()
    )

    try {
        $resolvedFile = Resolve-Path -LiteralPath $FilePath -ErrorAction Stop
        $resolvedFilePath = $resolvedFile.ProviderPath
        $workingDir = Split-Path -Parent $resolvedFilePath
        if ([string]::IsNullOrWhiteSpace($workingDir) -or -not (Test-Path -LiteralPath $workingDir -PathType Container)) {
            $workingDir = $PWD.ProviderPath
        }

        $startInfo = @{
            FilePath = $resolvedFilePath
            WindowStyle = "Normal"
            PassThru = $true
            ErrorAction = "Stop"
        }
        if (-not [string]::IsNullOrWhiteSpace($workingDir) -and (Test-Path -LiteralPath $workingDir -PathType Container)) {
            $startInfo.WorkingDirectory = $workingDir
        }
        if ($ArgumentList.Count -gt 0) {
            $startInfo.ArgumentList = $ArgumentList
        }

        $proc = Start-Process @startInfo
        Start-Sleep -Seconds 2

        if ($proc.HasExited) {
            $code = $proc.ExitCode
            $diagnosis = Get-ValidatorCrashHelp -Code $code
            $msg = @"
The LuaTools Validator started, then closed immediately.

$diagnosis

HOW TO FIX (try in order):

1. ANTIVIRUS is the most common cause. Add this folder to your
   antivirus / Windows Defender exclusions (or briefly turn off
   real-time protection), then run the script again:
     $workingDir

2. Reinstall the .NET 10 Desktop Runtime (x64), then re-run:
     https://dotnet.microsoft.com/download/dotnet/10.0
   (pick ".NET Desktop Runtime", not the SDK or ASP.NET runtime)

3. Delete the LuaToolsValidator folder and run the script again
   (in case the download got corrupted).

To see the raw Windows error, run the file manually:
   $FilePath
"@
            Show-LuaError -Title "LuaTools Validator closed immediately (exit $code)" -Message $msg
            Write-Host "Press any key to exit..."
            $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
            exit 1
        }
    }
    catch {
        Write-Host "[-] Failed to start LuaTools Validator: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "    File: $FilePath" -ForegroundColor Yellow
        Write-Host "Press any key to exit..."
        $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        exit 1
    }
}

Install-DotNet10DesktopRuntime | Out-Null

# Ticket command: leave the ticket token where Devuvo.ps1 can find it, so the
# D-Report goes straight to the ticket. A file and not an env var, because the
# Validator restarts itself as admin and that drops the environment.
$ticketToken = "$LuaToolsTicket".Trim().ToLower()
if ($ticketToken -match '^[a-z0-9]{20,40}$' -and "$AppID" -match '^\d+$') {
    try {
        $ticketDir = Join-Path $env:LOCALAPPDATA "LuaToolsValidator"
        New-Item -ItemType Directory -Force -Path $ticketDir | Out-Null
        [ordered]@{
            ticket  = $ticketToken
            appid   = "$AppID"
            created = [long]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $ticketDir "ticket.json") -Encoding ASCII
    }
    catch {
        Write-Host "    [!] Couldn't link this run to your ticket, you'll need to paste the code." -ForegroundColor Yellow
    }
    Write-Host "[+] Starting LuaTools Validator for your ticket (AppID $AppID)..." -ForegroundColor Green
    Start-LuaToolsValidator -FilePath $exePath -ArgumentList @("--appid", "$AppID", "--autorun")
}
elseif ($LuaToolsInstallOnly) {
    Write-Host "[+] Starting LuaTools Validator..." -ForegroundColor Green
    Start-LuaToolsValidator -FilePath $exePath
}
else {
    Write-Host "[+] Starting LuaTools Validator for AppID $AppID..." -ForegroundColor Green
    Start-LuaToolsValidator -FilePath $exePath -ArgumentList @("--appid", "$AppID", "--autorun")

    # Freeze the game so a later Steam update can't break the activation.
    # Opt out with $LuaToolsNoLock=1.
    if (-not $LuaToolsNoLock) {
        Set-SteamUpdateLock -AppID $AppID -Lock $true
    }
}
