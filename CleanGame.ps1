# CleanGame.ps1
# Staff send this from a ticket with /cleangame. It takes every file that isn't
# part of the game out of the game folder (saves stay, and dinput8.dll on games
# that need it), then has Steam verify the game so changed or missing files are
# downloaded again. Removed files are kept in a backup folder, not deleted.
#
# Vars set by the command: $AppID, optional $KeepDinput8 = 1

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = 'Continue'

function Stop-Clean([string]$msg) {
    Write-Host ""
    Write-Host "[-] $msg" -ForegroundColor Red
    Write-Host "    Send a screenshot of this window in your ticket." -ForegroundColor Yellow
    throw 'LTCLEAN_STOP'
}

try {
Write-Host ""
Write-Host "LuaTools game cleaner" -ForegroundColor Cyan
Write-Host "---------------------" -ForegroundColor Cyan

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Stop-Clean "Run PowerShell as administrator (right-click it, Run as administrator), then paste the command again." }

try {
    if (-not ('LtConsole' -as [type])) {
        Add-Type -Name LtConsole -Namespace '' -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int h);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr h, out uint m);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr h, uint m);
'@ -ErrorAction Stop
    }
    $hIn = [LtConsole]::GetStdHandle(-10)
    $ltConMode = 0
    if ([LtConsole]::GetConsoleMode($hIn, [ref]$ltConMode)) { [void][LtConsole]::SetConsoleMode($hIn, (($ltConMode -band (-bnot 0x40)) -bor 0x80)) }
}
catch {}

$AppID = "$AppID".Trim()
if ($AppID -notmatch '^\d{1,10}$') { Stop-Clean "No game was given. Copy the whole command from your ticket." }

# --- Steam and the game folder ---------------------------------------------
$steamPath = $null
foreach ($k in @('HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam')) {
    try {
        $p = Get-ItemProperty -Path $k -ErrorAction Stop
        foreach ($v in @($p.SteamPath, $p.InstallPath)) {
            if ($v -and (Test-Path -LiteralPath (Join-Path $v 'steam.exe'))) { $steamPath = (Resolve-Path -LiteralPath $v).Path; break }
        }
    }
    catch {}
    if ($steamPath) { break }
}
if (-not $steamPath) { Stop-Clean "Couldn't find Steam on this PC." }

$libraries = New-Object System.Collections.Generic.List[string]
$libraries.Add($steamPath)
$vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
if (Test-Path -LiteralPath $vdf) {
    foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s*"([^"]+)"')) {
        $lib = $m.Groups[1].Value.Replace('\\', '\')
        if ((Test-Path -LiteralPath $lib) -and -not ($libraries -contains $lib)) { $libraries.Add($lib) }
    }
}

$acf = $null; $gameLib = $null
foreach ($lib in $libraries) {
    $c = Join-Path $lib "steamapps\appmanifest_$AppID.acf"
    if (Test-Path -LiteralPath $c) { $acf = $c; $gameLib = $lib; break }
}
if (-not $acf) { Stop-Clean "This game isn't installed in Steam on this PC." }

$acfText = Get-Content -LiteralPath $acf -Raw
$dirName = [regex]::Match($acfText, '"installdir"\s*"([^"]+)"').Groups[1].Value
$gameName = [regex]::Match($acfText, '"name"\s*"([^"]+)"').Groups[1].Value
$installDir = Join-Path $gameLib "steamapps\common\$dirName"
if (-not $dirName -or -not (Test-Path -LiteralPath $installDir)) { Stop-Clean "Couldn't find the game folder." }
$installDir = (Resolve-Path -LiteralPath $installDir).Path.TrimEnd('\')
Write-Host "[+] Game: $gameName" -ForegroundColor Green
Write-Host "[+] Folder: $installDir" -ForegroundColor Green

# --- Steam's file list for the installed build -------------------------------
function Get-InstalledDepots([string]$Text) {
    $result = @{}
    $m = [regex]::Match($Text, '(?s)"InstalledDepots"\s*\{')
    if (-not $m.Success) { return $result }
    $i = $m.Index + $m.Length; $depth = 1
    while ($i -lt $Text.Length -and $depth -gt 0) {
        if ($Text[$i] -eq '{') { $depth++ } elseif ($Text[$i] -eq '}') { $depth-- }
        $i++
    }
    $block = $Text.Substring($m.Index + $m.Length, $i - ($m.Index + $m.Length))
    foreach ($dm in [regex]::Matches($block, '(?s)"(\d+)"\s*\{([^{}]*)\}')) {
        $gm = [regex]::Match($dm.Groups[2].Value, '"manifest"\s*"(\d+)"')
        if ($gm.Success) { $result[$dm.Groups[1].Value] = $gm.Groups[1].Value }
    }
    return $result
}

function Get-DepotKey([string]$Depot) {
    foreach ($dir in @((Join-Path $steamPath 'config\stplug-in'), (Join-Path $steamPath 'config\lua'))) {
        $lua = Join-Path $dir "$AppID.lua"
        if (-not (Test-Path -LiteralPath $lua)) { continue }
        $m = [regex]::Match((Get-Content -LiteralPath $lua -Raw), "addappid\(\s*$Depot\s*,\s*\d+\s*,\s*""([0-9a-fA-F]{64})""")
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return ""
}

function Read-ManifestFiles([string]$Path, [string]$KeyHex) {
    # Relative path -> entry (Dir, Size, Sha, Flags) for every file of a depot
    # manifest. Encrypted names are decrypted with the depot key.
    try { $b = [System.IO.File]::ReadAllBytes($Path) } catch { return $null }
    if ($b.Length -gt 4 -and $b[0] -eq 0x50 -and $b[1] -eq 0x4B) {
        try {
            Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
            $zip = New-Object System.IO.Compression.ZipArchive((New-Object System.IO.MemoryStream(, $b)))
            $ms = New-Object System.IO.MemoryStream
            $zip.Entries[0].Open().CopyTo($ms)
            $b = $ms.ToArray()
            $zip.Dispose()
        }
        catch { return $null }
    }

    $raw = New-Object System.Collections.Generic.List[object]
    $encrypted = $false
    $pos = 0
    while ($pos + 8 -le $b.Length) {
        $magic = [BitConverter]::ToUInt32($b, $pos)
        $len = [int][BitConverter]::ToUInt32($b, $pos + 4)
        $pos += 8
        if ($magic -eq 0x32C415AB -or $pos + $len -gt $b.Length) { break }
        $end = $pos + $len
        if ($magic -eq 0x71F617D0 -or $magic -eq 0x1F4812BE) {
            $i = $pos
            while ($i -lt $end) {
                $key = [uint64]0; $sh = 0
                do { $c = $b[$i]; $i++; $key = $key -bor ([uint64]($c -band 0x7F) -shl $sh); $sh += 7 } while ($c -ge 0x80)
                $field = [int]($key -shr 3); $wire = [int]($key -band 7)
                if ($wire -eq 0) {
                    $v = [uint64]0; $sh = 0
                    do { $c = $b[$i]; $i++; $v = $v -bor ([uint64]($c -band 0x7F) -shl $sh); $sh += 7 } while ($c -ge 0x80)
                    if ($magic -eq 0x1F4812BE -and $field -eq 4 -and $v -ne 0) { $encrypted = $true }
                    continue
                }
                if ($wire -eq 1) { $i += 8; continue }
                if ($wire -eq 5) { $i += 4; continue }
                if ($wire -ne 2) { return $null }
                $n = [uint64]0; $sh = 0
                do { $c = $b[$i]; $i++; $n = $n -bor ([uint64]($c -band 0x7F) -shl $sh); $sh += 7 } while ($c -ge 0x80)
                $mStart = $i; $mEnd = $i + [int]$n; $i = $mEnd
                if ($magic -ne 0x71F617D0 -or $field -ne 1) { continue }

                $name = $null; $flags = [uint64]0; $size = [uint64]0; $sha = $null
                $j = $mStart
                while ($j -lt $mEnd) {
                    $k = [uint64]0; $sh = 0
                    do { $c = $b[$j]; $j++; $k = $k -bor ([uint64]($c -band 0x7F) -shl $sh); $sh += 7 } while ($c -ge 0x80)
                    $f2 = [int]($k -shr 3); $w2 = [int]($k -band 7)
                    if ($w2 -eq 0) {
                        $v = [uint64]0; $sh = 0
                        do { $c = $b[$j]; $j++; $v = $v -bor ([uint64]($c -band 0x7F) -shl $sh); $sh += 7 } while ($c -ge 0x80)
                        if ($f2 -eq 2) { $size = $v }
                        elseif ($f2 -eq 3) { $flags = $v }
                    }
                    elseif ($w2 -eq 2) {
                        $n2 = [uint64]0; $sh = 0
                        do { $c = $b[$j]; $j++; $n2 = $n2 -bor ([uint64]($c -band 0x7F) -shl $sh); $sh += 7 } while ($c -ge 0x80)
                        if ($f2 -eq 1) { $name = [System.Text.Encoding]::UTF8.GetString($b, $j, [int]$n2) }
                        elseif ($f2 -eq 5 -and $n2 -eq 20) { $sha = [BitConverter]::ToString($b, $j, 20).Replace('-', '') }
                        $j += [int]$n2
                    }
                    elseif ($w2 -eq 1) { $j += 8 }
                    elseif ($w2 -eq 5) { $j += 4 }
                    else { break }
                }
                if ($name) { $raw.Add([pscustomobject]@{ Name = $name; Dir = (($flags -band 64) -ne 0); Size = $size; Sha = $sha; Flags = $flags }) }
            }
        }
        $pos = $end
    }

    $aes = $null
    if ($encrypted) {
        if ($KeyHex -notmatch '^[0-9a-fA-F]{64}$') { return $null }
        $keyBytes = New-Object byte[] 32
        for ($x = 0; $x -lt 32; $x++) { $keyBytes[$x] = [Convert]::ToByte($KeyHex.Substring($x * 2, 2), 16) }
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Key = $keyBytes
    }
    $files = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($r in $raw) {
            $name = $r.Name
            if ($aes) {
                $enc = [Convert]::FromBase64String($name.Trim())
                $aes.Mode = 'ECB'; $aes.Padding = 'None'
                $iv = $aes.CreateDecryptor().TransformFinalBlock($enc, 0, 16)
                $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'; $aes.IV = $iv
                $plain = $aes.CreateDecryptor().TransformFinalBlock($enc, 16, $enc.Length - 16)
                $name = [System.Text.Encoding]::UTF8.GetString($plain).TrimEnd([char]0)
            }
            $files[$name.Replace('/', '\').Trim('\')] = $r
        }
    }
    catch { return $null }
    finally { if ($aes) { $aes.Dispose() } }
    if ($files.Count -eq 0) { return $null }
    return $files
}

$depots = Get-InstalledDepots $acfText
$manifestDirs = @(
    (Join-Path $steamPath 'depotcache'),
    (Join-Path $gameLib 'steamapps\depotcache'),
    (Join-Path $env:LOCALAPPDATA "LuaTools\manifest-vault\$AppID")
)
$expected = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::OrdinalIgnoreCase)
$listOk = $depots.Count -gt 0
foreach ($depot in $depots.Keys) {
    $file = $null
    foreach ($d in $manifestDirs) {
        $p = Join-Path $d "$depot`_$($depots[$depot]).manifest"
        if (Test-Path -LiteralPath $p) { $file = $p; break }
    }
    $list = if ($file) { Read-ManifestFiles $file (Get-DepotKey $depot) } else { $null }
    if ($null -eq $list) {
        Write-Host "[!] Couldn't read Steam's file list for depot $depot." -ForegroundColor Yellow
        $listOk = $false
        break
    }
    foreach ($k in $list.Keys) { if (-not $expected.ContainsKey($k)) { $expected[$k] = $list[$k] } }
}

# --- Close the game ----------------------------------------------------------
$running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
    try { $_.Path -and $_.Path.StartsWith($installDir + '\', [System.StringComparison]::OrdinalIgnoreCase) } catch { $false }
})
if ($running.Count -gt 0) {
    Write-Host "[*] Closing the game..." -ForegroundColor Cyan
    $running | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
}

# --- Move out everything that isn't part of the game -------------------------
$moved = 0
if ($listOk) {
    Write-Host ""
    Write-Host "[*] Checking the game folder against Steam's file list ($($expected.Count) entries)..." -ForegroundColor Cyan
    $keepDinput = "$KeepDinput8" -eq '1'
    # Saves: anything inside a save folder (userdata, remote, Saves, SaveGames,
    # steam_saves ...) or a file that is clearly a save (slot1.sl2, autosave.dat).
    $saveDir = '(?i)(^|\\)(userdata|remote|(steam_|game_?|game )?(save|saves|saved|savegame|savegames|savedata|save_data|savefiles|saved games))\\|\.(sav|save|sl2|es3|savegame)$|(^|\\)(auto)?save[\w \-]*\.(dat|bin|json)$'
    $foreign = New-Object System.Collections.Generic.List[string]
    $changed = New-Object System.Collections.Generic.List[string]
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    $gameFiles = 0
    foreach ($full in [System.IO.Directory]::EnumerateFiles($installDir, '*', [System.IO.SearchOption]::AllDirectories)) {
        $rel = $full.Substring($installDir.Length + 1)
        if ($rel -match $saveDir) { continue }
        if ($expected.ContainsKey($rel)) {
            $e = $expected[$rel]
            if ($e.Dir) { continue }
            $gameFiles++
            $code = $rel -match '(?i)\.(exe|dll|so|bin|asi)$'
            # Config files the game writes to itself (settings) are left alone.
            if ((($e.Flags -band 3) -ne 0) -and -not $code) { continue }
            try {
                $len = (New-Object System.IO.FileInfo($full)).Length
                if ([uint64]$len -ne $e.Size) { $changed.Add($rel); continue }
                if ($e.Sha -and $len -gt 0 -and ($code -or $len -le 64MB)) {
                    $fs = [System.IO.File]::Open($full, 'Open', 'Read', 'ReadWrite')
                    try { $h = [BitConverter]::ToString($sha1.ComputeHash($fs)).Replace('-', '') } finally { $fs.Dispose() }
                    if ($h -ne $e.Sha) { $changed.Add($rel) }
                }
            }
            catch {}
            continue
        }
        if ($keepDinput -and ($rel -ieq 'dinput8.dll' -or $rel -match '(?i)^reframework(\\|$)' -or $rel -match '(?i)framework_log\.txt$')) { continue }
        $foreign.Add($rel)
    }
    $sha1.Dispose()

    if ($changed.Count -gt 0) {
        if ($changed.Count -gt [Math]::Max(50, [int]($gameFiles / 4))) {
            Write-Host "[!] $($changed.Count) game files don't match Steam's list, so the game is probably mid-update. Leaving them for Steam's check." -ForegroundColor Yellow
        }
        else {
            Write-Host "[*] $($changed.Count) game file(s) were changed, Steam will download the originals:" -ForegroundColor Yellow
            foreach ($rel in ($changed | Select-Object -First 30)) { Write-Host "    - $rel" -ForegroundColor DarkGray }
            foreach ($rel in $changed) { $foreign.Add($rel) }
        }
    }

    if ($foreign.Count -eq 0) {
        Write-Host "[+] No extra or changed files in the game folder." -ForegroundColor Green
    }
    else {
        $backup = Join-Path $env:LOCALAPPDATA ("LuaTools\removed\$AppID\" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
        Write-Host "[*] Moving $($foreign.Count) file(s) out of the game folder:" -ForegroundColor Yellow
        $failed = New-Object System.Collections.Generic.List[string]
        $shown = 0
        foreach ($rel in $foreign) {
            $dest = Join-Path $backup $rel
            try {
                $parent = Split-Path -Parent $dest
                if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                Move-Item -LiteralPath (Join-Path $installDir $rel) -Destination $dest -Force -ErrorAction Stop
                $moved++
                if ($shown -lt 60) { Write-Host "    - $rel" -ForegroundColor DarkGray; $shown++ }
            }
            catch { $failed.Add($rel) }
        }
        if ($moved -gt $shown) { Write-Host "    ...and $($moved - $shown) more" -ForegroundColor DarkGray }

        $dirs = @([System.IO.Directory]::EnumerateDirectories($installDir, '*', [System.IO.SearchOption]::AllDirectories)) | Sort-Object { $_.Length } -Descending
        foreach ($d in $dirs) {
            $relDir = $d.Substring($installDir.Length + 1)
            if (($expected.ContainsKey($relDir) -and $expected[$relDir].Dir) -or "$relDir\" -match $saveDir) { continue }
            try {
                if (-not [System.IO.Directory]::EnumerateFileSystemEntries($d).GetEnumerator().MoveNext()) { [System.IO.Directory]::Delete($d) }
            }
            catch {}
        }

        if ($moved -gt 0) {
            Write-Host "[+] Removed $moved file(s). A copy is kept in:" -ForegroundColor Green
            Write-Host "    $backup" -ForegroundColor DarkGray
        }
        if ($failed.Count -gt 0) {
            Write-Host "[!] Couldn't remove $($failed.Count) file(s), something still has them open:" -ForegroundColor Yellow
            foreach ($f in ($failed | Select-Object -First 15)) { Write-Host "    - $f" -ForegroundColor Yellow }
        }
    }
}
else {
    Write-Host "[!] Skipping the extra-file cleanup. Steam will still put back any changed or missing game files." -ForegroundColor Yellow
}

# --- Steam puts the original files back --------------------------------------
Write-Host ""
Write-Host "[*] Asking Steam to verify the game and download the original files..." -ForegroundColor Cyan
Write-Host "    Don't click inside this window while it runs." -ForegroundColor DarkGray

function Get-StateFlags {
    $m = [regex]::Match((Get-Content -LiteralPath $acf -Raw -ErrorAction SilentlyContinue), '"StateFlags"\s*"(\d+)"')
    if ($m.Success) { return [int64]$m.Groups[1].Value } else { return -1 }
}
function Get-Updating {
    try { return [int](Get-ItemProperty -Path "HKCU:\Software\Valve\Steam\Apps\$AppID" -ErrorAction Stop).Updating } catch { return -1 }
}
$busy = 2 -bor 32 -bor 128 -bor 256 -bor 512 -bor 1024 -bor 65536 -bor 131072 -bor 262144 -bor 524288 -bor 1048576 -bor 2097152 -bor 4194304

$contentLog = Join-Path $steamPath 'logs\content_log.txt'
$logPos = 0
if (Test-Path -LiteralPath $contentLog) { $logPos = (Get-Item -LiteralPath $contentLog).Length }
function Read-NewLogLines {
    if (-not (Test-Path -LiteralPath $contentLog)) { return @() }
    try {
        $fs = [IO.File]::Open($contentLog, 'Open', 'Read', 'ReadWrite,Delete')
        try {
            if ($fs.Length -lt $script:logPos) { $script:logPos = 0 }
            if ($fs.Length -eq $script:logPos) { return @() }
            [void]$fs.Seek($script:logPos, 'Begin')
            $buf = New-Object byte[] ($fs.Length - $script:logPos)
            $n = $fs.Read($buf, 0, $buf.Length)
            $script:logPos += $n
            $text = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
            return @($text -split "`r?`n" | Where-Object { $_ -match "AppID $AppID " })
        }
        finally { $fs.Dispose() }
    }
    catch { return @() }
}

$acfBefore = (Get-Item -LiteralPath $acf).LastWriteTimeUtc
try { Start-Process "steam://validate/$AppID" } catch { Stop-Clean "Couldn't start Steam's file check. In Steam: right-click the game, Properties, Installed Files, Verify integrity of game files." }

$started = $false
$done = $false
$result = $null
$sawBusy = $false
$startBy = (Get-Date).AddSeconds(120)
$deadline = (Get-Date).AddMinutes(90)
while ((Get-Date) -lt $deadline) {
    foreach ($line in (Read-NewLogLines)) {
        if ($line -match 'Running Update|Verifying|Update Running|Update Queued') { $started = $true }
        if ($line -match 'scheduler finished.*\(result ([^,]+)') { $started = $true; $done = $true; $result = $Matches[1].Trim() }
        elseif ($started -and $line -match 'App update changed : None') { $done = $true }
    }
    if ($done) { break }

    $f = Get-StateFlags
    $u = Get-Updating
    if ($u -eq 1 -or ($f -ge 0 -and ($f -band $busy) -ne 0)) { $started = $true; $sawBusy = $true }
    $acfNow = (Get-Item -LiteralPath $acf -ErrorAction SilentlyContinue).LastWriteTimeUtc
    $idle = $u -ne 1 -and $f -ge 0 -and ($f -band 4) -ne 0 -and ($f -band $busy) -eq 0
    if ($idle -and ($sawBusy -or ($acfNow -and $acfNow -gt $acfBefore))) { $started = $true; $done = $true; break }

    if (-not $started -and (Get-Date) -gt $startBy) { break }
    if (-not $saidChecking -and $started) {
        Write-Host "[*] Steam is checking the files. Leave this window open until it's done..." -ForegroundColor Cyan
        $saidChecking = $true
    }
    Start-Sleep -Seconds 2
}

if (-not $started) {
    Write-Host "[!] Steam didn't start the check by itself. Do it in Steam:" -ForegroundColor Yellow
    Write-Host "    right-click the game, Properties, Installed Files, Verify integrity of game files." -ForegroundColor Yellow
}
elseif (-not $done) {
    Write-Host "[!] Steam is still busy. Let it finish before starting the game." -ForegroundColor Yellow
}
elseif ($result -and $result -ne 'No Error') {
    Write-Host "[!] Steam finished the check with an error: $result" -ForegroundColor Yellow
    Write-Host "    Look at the game's page in Steam. If it shows an error, send a screenshot of it in your ticket." -ForegroundColor Yellow
}
else {
    Write-Host "[+] Steam finished. The game files are back to the originals." -ForegroundColor Green
}

Write-Host ""
Write-Host "Done. Send a screenshot of this window in your ticket." -ForegroundColor Cyan
}
catch {
    if ("$($_.Exception.Message)" -ne 'LTCLEAN_STOP') {
        Write-Host ""
        Write-Host "[-] Something went wrong: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "    Send a screenshot of this window in your ticket." -ForegroundColor Yellow
    }
}
