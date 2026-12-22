# CleanGame.ps1
# Staff send this from a ticket with /cleangame. It takes every file that isn't
# part of the game out of the game folder (saves stay, and dinput8.dll on games
# that need it), clears Steam's download cache, then has Steam verify the game so
# changed or missing files are downloaded again. Removed files are kept in a
# backup folder, not deleted.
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

$acfText = Get-Content -LiteralPath $acf -Raw -Encoding UTF8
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

$script:depotKeys = @{}
function Get-DepotKey([string]$Depot) {
    if ($script:depotKeys.ContainsKey($Depot)) { return $script:depotKeys[$Depot] }
    $key = ""
    $pat = "addappid\(\s*$Depot\s*,\s*\d+\s*,\s*""([0-9a-fA-F]{64})"""
    foreach ($dir in @((Join-Path $steamPath 'config\stplug-in'), (Join-Path $steamPath 'config\lua'))) {
        if ($key -or -not (Test-Path -LiteralPath $dir)) { continue }
        $own = Join-Path $dir "$AppID.lua"
        $luas = @()
        if (Test-Path -LiteralPath $own) { $luas += $own }
        $luas += @(Get-ChildItem -LiteralPath $dir -Filter '*.lua' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName } | Where-Object { $_ -ne $own })
        foreach ($lua in $luas) {
            $m = [regex]::Match("$(Get-Content -LiteralPath $lua -Raw -ErrorAction SilentlyContinue)", $pat)
            if ($m.Success) { $key = $m.Groups[1].Value; break }
        }
    }
    if (-not $key) {
        $cfg = Join-Path $steamPath 'config\config.vdf'
        if (Test-Path -LiteralPath $cfg) {
            $m = [regex]::Match("$(Get-Content -LiteralPath $cfg -Raw -ErrorAction SilentlyContinue)", """$Depot""\s*\{\s*""DecryptionKey""\s*""([0-9a-fA-F]{64})""")
            if ($m.Success) { $key = $m.Groups[1].Value }
        }
    }
    $script:depotKeys[$Depot] = $key
    return $key
}

function Get-RemoteManifest([string]$Depot, [string]$Gid) {
    $dir = Join-Path $env:LOCALAPPDATA "LuaTools\manifest-vault\$AppID"
    $out = Join-Path $dir "$Depot`_$Gid.manifest"
    foreach ($url in @("https://manifest.luastools.xyz/m/$Depot/$Gid", "https://raw.githubusercontent.com/qwe213312/k25FCdfEOoEJ42S6/main/$Depot`_$Gid.manifest")) {
        try {
            $wc = New-Object System.Net.WebClient
            $wc.Headers.Add('User-Agent', 'OpenSteamTool')
            $b = $wc.DownloadData($url)
            $zip = $b.Length -gt 4 -and $b[0] -eq 0x50 -and $b[1] -eq 0x4B
            $raw = $b.Length -gt 8 -and [BitConverter]::ToUInt32($b, 0) -eq 0x71F617D0
            if (-not ($zip -or $raw)) { continue }
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            [System.IO.File]::WriteAllBytes($out, $b)
            return $out
        }
        catch {}
    }
    return $null
}

function Read-ManifestFiles([string]$Path, [string]$KeyHex, [string]$Depot) {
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
                if ($name) { $raw.Add([pscustomobject]@{ Name = $name; Dir = (($flags -band 64) -ne 0); Size = $size; Sha = $sha; Flags = $flags; Depot = $Depot; Buf = $b; Ms = $mStart; Me = $mEnd }) }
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
    if (-not $file) { $file = Get-RemoteManifest $depot $depots[$depot] }
    $list = if ($file) { Read-ManifestFiles $file (Get-DepotKey $depot) $depot } else { $null }
    if ($null -eq $list) {
        $why = if (-not $file) { "it isn't on this PC" } elseif (-not (Get-DepotKey $depot)) { "there's no key for it in the game's lua" } else { "it couldn't be read" }
        Write-Host "[!] Couldn't read Steam's file list for depot $depot ($why)." -ForegroundColor Yellow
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

# Fixes often leave their files read-only, and Steam then fails with "Disk write
# failure" when it tries to put the originals back.
$readOnly = 0
try {
    foreach ($full in [System.IO.Directory]::EnumerateFiles($installDir, '*', [System.IO.SearchOption]::AllDirectories)) {
        try {
            $a = [System.IO.File]::GetAttributes($full)
            if (($a -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                [System.IO.File]::SetAttributes($full, ($a -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
                $readOnly++
            }
        }
        catch {}
    }
}
catch {}
if ($readOnly -gt 0) { Write-Host "[+] Cleared the read-only flag on $readOnly file(s) so Steam can replace them." -ForegroundColor Green }

# Size for everything, SHA-1 only for exes, dlls and small files. Config files
# the game writes to itself (settings) are left alone.
function Test-FileChanged([string]$Full, [string]$Rel, $E) {
    $code = $Rel -match '(?i)\.(exe|dll|so|bin|asi)$'
    if ((($E.Flags -band 3) -ne 0) -and -not $code) { return $false }
    try {
        $len = (New-Object System.IO.FileInfo($Full)).Length
        if ([uint64]$len -ne $E.Size) { return $true }
        if ($E.Sha -and $len -gt 0 -and ($code -or $len -le 256KB)) {
            $sha1 = [System.Security.Cryptography.SHA1]::Create()
            $fs = [System.IO.File]::Open($Full, 'Open', 'Read', 'ReadWrite')
            try { $h = [BitConverter]::ToString($sha1.ComputeHash($fs)).Replace('-', '') } finally { $fs.Dispose(); $sha1.Dispose() }
            return $h -ne $E.Sha
        }
    }
    catch {}
    return $false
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
    $gameFiles = 0
    $seen = 0
    $total = $expected.Count
    $tick = [Diagnostics.Stopwatch]::StartNew()
    foreach ($full in [System.IO.Directory]::EnumerateFiles($installDir, '*', [System.IO.SearchOption]::AllDirectories)) {
        $seen++
        if ($tick.ElapsedMilliseconds -ge 1000) {
            $pct = if ($total -gt 0) { [Math]::Min(99, [int](100 * $seen / $total)) } else { 0 }
            Write-Host -NoNewline ("`r    $seen of about $total files checked ($pct%)   ")
            $tick.Restart()
        }
        $rel = $full.Substring($installDir.Length + 1)
        if ($rel -match $saveDir) { continue }
        if ($expected.ContainsKey($rel)) {
            $e = $expected[$rel]
            if ($e.Dir) { continue }
            $gameFiles++
            if (Test-FileChanged $full $rel $e) { $changed.Add($rel) }
            continue
        }
        if ($keepDinput -and ($rel -ieq 'dinput8.dll' -or $rel -match '(?i)^reframework(\\|$)' -or $rel -match '(?i)framework_log\.txt$')) { continue }
        $foreign.Add($rel)
    }
    Write-Host -NoNewline ("`r" + (' ' * 60) + "`r")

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
    $cleanMsg = "No extra or changed files in the game folder."
}
else {
    # No file list, so look for the files cracks and fixes leave behind: their
    # own dlls and configs by name, and any exe or dll that loads one of them.
    # Steam's check below puts back anything moved out that belongs to the game.
    Write-Host "[!] Without Steam's file list only crack and fix files can be found. Looking for them now..." -ForegroundColor Yellow
    $crackNames = @(
        'steam_api_o.dll', 'steam_api64_o.dll', 'cream_api.ini', 'steamclient_loader.exe', 'steamclient_loader_x64.exe',
        'codex.cfg', 'codex64.dll', '3dmgame.dll', 'ali213.ini', 'valve.ini', 'hlm.ini', 'denuvo.dll', 'unsteam.ini',
        'unsteam.dll', 'cirno.dll', 'cirno.ini', 'cracksteam_api64.dll', 'voices38.dll', 'SimpleSvm.sys', 'hyperkd.sys',
        'hyperhv.dll', 'hyperevade.dll', 'hyperlog.dll', 'hyperlog.inf', 'kdserial.dll', 'hypervisor-launcher.exe',
        'nojavelin.dll', 'VBS.cmd', 'ColdClientLoader.ini', 'OnlineFix.ini', 'OnlineFix64.dll', 'steam_emu.ini'
    )
    $crackImports = @('voices38.dll', 'steam_api_o.dll', 'steam_api64_o.dll', 'codex64.dll', '3dmgame.dll', 'unsteam.dll',
        'cirno.dll', 'cracksteam_api64.dll', 'hyperhv.dll', 'nojavelin.dll', 'OnlineFix64.dll')
    if (-not ('LtScan' -as [type])) {
        try {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.IO;
using System.Text;

public static class LtScan
{
    public static string Find(string path, string[] words)
    {
        byte[][] w = new byte[words.Length][];
        int longest = 1;
        for (int i = 0; i < words.Length; i++)
        {
            w[i] = Encoding.ASCII.GetBytes(words[i].ToLowerInvariant());
            longest = Math.Max(longest, w[i].Length);
        }
        byte[] buf = new byte[(1 << 20) + longest];
        int keep = 0, read;
        using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16))
        {
            while ((read = fs.Read(buf, keep, buf.Length - keep)) > 0)
            {
                int len = keep + read;
                for (int i = 0; i < len; i++)
                {
                    int c = buf[i] | 0x20;
                    for (int k = 0; k < w.Length; k++)
                    {
                        byte[] x = w[k];
                        if (c != x[0] || i + x.Length > len) continue;
                        int j = 1;
                        while (j < x.Length && (buf[i + j] == x[j] || (buf[i + j] | 0x20) == x[j])) j++;
                        if (j == x.Length) return words[k];
                    }
                }
                keep = Math.Min(longest - 1, len);
                Array.Copy(buf, len - keep, buf, 0, keep);
            }
        }
        return null;
    }
}
'@
        }
        catch {}
    }
    $foreign = New-Object System.Collections.Generic.List[string]
    foreach ($full in [System.IO.Directory]::EnumerateFiles($installDir, '*', [System.IO.SearchOption]::AllDirectories)) {
        $rel = $full.Substring($installDir.Length + 1)
        $leaf = [System.IO.Path]::GetFileName($full)
        if ($crackNames -contains $leaf) { $foreign.Add($rel); continue }
        if ($leaf -notmatch '(?i)\.(exe|dll)$' -or -not ('LtScan' -as [type])) { continue }
        try {
            if ((New-Object System.IO.FileInfo($full)).Length -gt 2GB) { continue }
            $hit = [LtScan]::Find($full, $crackImports)
            if ($hit -and $hit -ine $leaf) {
                Write-Host "    $rel loads $hit, so it was changed by a fix" -ForegroundColor DarkGray
                $foreign.Add($rel)
            }
        }
        catch {}
    }
    $cleanMsg = "No crack or fix files found in the game folder."
}

if ($null -ne $foreign) {
    if ($foreign.Count -eq 0) {
        Write-Host "[+] $cleanMsg" -ForegroundColor Green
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

        $dirs = if (-not $listOk) { @() } else { @([System.IO.Directory]::EnumerateDirectories($installDir, '*', [System.IO.SearchOption]::AllDirectories)) | Sort-Object { $_.Length } -Descending }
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

# --- Clear Steam's download cache --------------------------------------------
# Same as the Clear Cache button in Settings, Downloads: it sets FlushConfig and
# restarts Steam, and Steam clears the cache while it starts.
Write-Host ""
Write-Host "[*] Clearing Steam's download cache. Steam restarts by itself..." -ForegroundColor Cyan
$steamExe = Join-Path $steamPath 'steam.exe'
if (Get-Process -Name 'steam' -ErrorAction SilentlyContinue) {
    try { Start-Process -FilePath $steamExe -ArgumentList '-shutdown' } catch {}
    for ($i = 0; $i -lt 30 -and (Get-Process -Name 'steam' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
    if (Get-Process -Name 'steam' -ErrorAction SilentlyContinue) { Stop-Process -Name 'steam' -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 }
}
$restartAt = [DateTime]::UtcNow
try { New-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -Name 'FlushConfig' -Value 1 -PropertyType DWord -Force -ErrorAction Stop | Out-Null } catch {}
# Through explorer, so Steam doesn't end up running as administrator.
try { Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$steamExe`"" } catch {}
for ($i = 0; $i -lt 15 -and -not (Get-Process -Name 'steam' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Seconds 1 }
if (-not (Get-Process -Name 'steam' -ErrorAction SilentlyContinue)) { try { Start-Process -FilePath $steamExe } catch {} }

Write-Host "    If Steam asks you to sign in, do that now. This carries on by itself after." -ForegroundColor Yellow
# Once it's signed in Steam downloads the game info again and saves it, in
# appinfo.vdf or in an appinfo folder on newer versions. A check started before
# that fails, but don't wait on it for longer than a minute after sign in.
$until = (Get-Date).AddMinutes(10)
$signedInAt = $null
$ready = $false
while (-not $ready -and (Get-Date) -lt $until) {
    Start-Sleep -Seconds 2
    $info = @(Get-ChildItem -Path (Join-Path $steamPath 'appcache\appinfo*') -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.PSIsContainer) { Get-ChildItem -LiteralPath $_.FullName -File -Recurse -ErrorAction SilentlyContinue } else { $_ }
    } | Where-Object { $_.LastWriteTimeUtc -gt $restartAt })
    if ($info.Count -gt 0) { $ready = $true; break }
    if (-not $signedInAt) {
        $ap = Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam\ActiveProcess' -ErrorAction SilentlyContinue
        if ($ap -and $ap.ActiveUser -ne 0 -and (Get-Process -Id $ap.pid -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'steam' })) { $signedInAt = Get-Date }
    }
    elseif ((Get-Date) -gt $signedInAt.AddSeconds(60)) { $ready = $true }
}
if ($ready) { Start-Sleep -Seconds 10; Write-Host "[+] Cache cleared, Steam is back." -ForegroundColor Green }
else { Write-Host "[!] Steam is taking long to start. Make sure you're signed in to it." -ForegroundColor Yellow }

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
$retries = 0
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
    if ($done -and $result -match '(?i)invalid content config|no connection' -and $retries -lt 2) {
        # Steam is still loading the game's info after the restart.
        $retries++
        $started = $false; $done = $false; $result = $null; $sawBusy = $false
        Start-Sleep -Seconds 15
        $acfBefore = (Get-Item -LiteralPath $acf).LastWriteTimeUtc
        $startBy = (Get-Date).AddSeconds(120)
        try { Start-Process "steam://validate/$AppID" } catch {}
        continue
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

if (-not $started -and $listOk) {
    Write-Host "[!] Steam didn't start its own check, so the files get checked here instead." -ForegroundColor Yellow
}
elseif (-not $started) {
    Write-Host "[!] Steam didn't start the check by itself. Do it in Steam:" -ForegroundColor Yellow
    Write-Host "    right-click the game, Properties, Installed Files, Verify integrity of game files." -ForegroundColor Yellow
}
elseif (-not $done) {
    Write-Host "[!] Steam is still busy. Let it finish before starting the game." -ForegroundColor Yellow
}
elseif ($result -and $result -ne 'No Error') {
    Write-Host "[!] Steam finished the check with an error: $result" -ForegroundColor Yellow
    if ($result -match '(?i)disk write') {
        $cfa = $null
        try { $cfa = (Get-MpPreference -ErrorAction Stop).EnableControlledFolderAccess } catch {}
        if ($cfa -eq 1) {
            Write-Host "    Windows Security's Controlled folder access is on and is stopping Steam from writing the game files." -ForegroundColor Yellow
            Write-Host "    Open Windows Security, Virus & threat protection, Ransomware protection, and allow steam.exe (or turn it off), then verify the game in Steam." -ForegroundColor Yellow
        }
        else {
            $drive = [System.IO.Path]::GetPathRoot($installDir).TrimEnd('\')
            Write-Host "    Close anything that could have the game's files open, then verify the game in Steam again." -ForegroundColor Yellow
            Write-Host "    If it fails the same way, check the drive for errors: chkdsk $drive /scan" -ForegroundColor Yellow
        }
    }
    else {
        Write-Host "    Look at the game's page in Steam. If it shows an error, send a screenshot of it in your ticket." -ForegroundColor Yellow
    }
}
else {
    Write-Host "[+] Steam finished. The game files are back to the originals." -ForegroundColor Green
}

# --- Second check: fetch anything Steam didn't put back ----------------------
# Steam sometimes finishes its check with a file still missing. Those files are
# rebuilt here from Steam's own servers: the depot manifest lists each file's
# chunks, every chunk is decrypted with the depot key from the game's lua,
# unpacked and checked against its SHA-1 before it is written.
function Format-Size([double]$n) {
    if ($n -ge 1GB) { return '{0:N1} GB' -f ($n / 1GB) }
    if ($n -ge 1MB) { return '{0:N1} MB' -f ($n / 1MB) }
    return '{0:N0} KB' -f [Math]::Max(1, $n / 1KB)
}

function Read-VarInt([byte[]]$B, [ref]$I) {
    $v = [uint64]0; $sh = 0
    do { $c = $B[$I.Value]; $I.Value++; $v = $v -bor ([uint64]($c -band 0x7F) -shl $sh); $sh += 7 } while ($c -ge 0x80)
    return $v
}

function Get-FileChunks($E) {
    $b = $E.Buf
    $list = New-Object System.Collections.Generic.List[object]
    $j = [int]$E.Ms
    while ($j -lt $E.Me) {
        $k = Read-VarInt $b ([ref]$j)
        $f = [int]($k -shr 3); $w = [int]($k -band 7)
        if ($w -eq 0) { $null = Read-VarInt $b ([ref]$j); continue }
        if ($w -eq 1) { $j += 8; continue }
        if ($w -eq 5) { $j += 4; continue }
        $n = [int](Read-VarInt $b ([ref]$j))
        if ($f -eq 6) {
            $id = $null; $off = [uint64]0; $size = 0
            $q = $j
            while ($q -lt $j + $n) {
                $k3 = Read-VarInt $b ([ref]$q)
                $f3 = [int]($k3 -shr 3); $w3 = [int]($k3 -band 7)
                if ($w3 -eq 2) {
                    $l3 = [int](Read-VarInt $b ([ref]$q))
                    if ($f3 -eq 1) { $id = [BitConverter]::ToString($b, $q, $l3).Replace('-', '').ToLower() }
                    $q += $l3
                }
                elseif ($w3 -eq 0) {
                    $v = Read-VarInt $b ([ref]$q)
                    if ($f3 -eq 3) { $off = $v } elseif ($f3 -eq 4) { $size = [int]$v }
                }
                elseif ($w3 -eq 5) { $q += 4 }
                elseif ($w3 -eq 1) { $q += 8 }
                else { break }
            }
            if ($id) { $list.Add([pscustomobject]@{ Id = $id; Offset = $off; Size = $size }) }
        }
        $j += $n
    }
    return ,$list
}

function Initialize-ChunkTools {
    if ('LtChunk' -as [type]) { return $true }
    $code = @'
using System;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;

public static class LtChunk
{
    public static byte[] Process(byte[] data, byte[] key, int size)
    {
        byte[] plain;
        using (Aes aes = Aes.Create())
        {
            aes.Key = key;
            aes.Mode = CipherMode.ECB;
            aes.Padding = PaddingMode.None;
            byte[] iv;
            using (ICryptoTransform d = aes.CreateDecryptor()) { iv = d.TransformFinalBlock(data, 0, 16); }
            aes.Mode = CipherMode.CBC;
            aes.Padding = PaddingMode.PKCS7;
            aes.IV = iv;
            using (ICryptoTransform d = aes.CreateDecryptor()) { plain = d.TransformFinalBlock(data, 16, data.Length - 16); }
        }
        return Unpack(plain, size);
    }

    public static byte[] Unpack(byte[] p, int size)
    {
        if (p.Length >= 4 && p[0] == 'V' && p[1] == 'S' && p[2] == 'Z' && p[3] == 'a')
            return Zstd.Decode(p, 8, p.Length - 15, size);
        if (p.Length >= 3 && p[0] == 'V' && p[1] == 'Z' && p[2] == 'a')
        {
            byte[] props = new byte[5];
            Array.Copy(p, 7, props, 0, 5);
            int outSize = BitConverter.ToInt32(p, p.Length - 6);
            return Lzma.Decode(p, 12, props, outSize);
        }
        if (p.Length >= 2 && p[0] == 'P' && p[1] == 'K')
        {
            using (ZipArchive z = new ZipArchive(new MemoryStream(p)))
            using (Stream s = z.Entries[0].Open())
            using (MemoryStream o = new MemoryStream())
            {
                s.CopyTo(o);
                return o.ToArray();
            }
        }
        throw new InvalidDataException("unknown chunk format");
    }

    public static string Sha1Hex(byte[] b)
    {
        using (SHA1 s = SHA1.Create()) { return BitConverter.ToString(s.ComputeHash(b)).Replace("-", "").ToLowerInvariant(); }
    }
}

public static class Lzma
{
    sealed class Rc
    {
        byte[] b; int p; uint range = 0xFFFFFFFF; uint code;
        public Rc(byte[] buf, int pos) { b = buf; p = pos; for (int i = 0; i < 5; i++) code = (code << 8) | Next(); }
        uint Next() { return p < b.Length ? b[p++] : 0u; }
        void Norm() { if (range < (1u << 24)) { range <<= 8; code = (code << 8) | Next(); } }
        public int Bit(ushort[] pr, int i)
        {
            uint bound = (range >> 11) * pr[i];
            int r;
            if (code < bound) { range = bound; pr[i] += (ushort)((2048 - pr[i]) >> 5); r = 0; }
            else { range -= bound; code -= bound; pr[i] -= (ushort)(pr[i] >> 5); r = 1; }
            Norm();
            return r;
        }
        public uint Direct(int n)
        {
            uint res = 0;
            for (; n > 0; n--)
            {
                range >>= 1;
                code -= range;
                uint t = 0 - (code >> 31);
                code += range & t;
                res = (res << 1) + (t + 1);
                Norm();
            }
            return res;
        }
        public int Tree(ushort[] pr, int off, int bits)
        {
            int m = 1;
            for (int i = 0; i < bits; i++) m = (m << 1) + Bit(pr, off + m);
            return m - (1 << bits);
        }
        public int TreeRev(ushort[] pr, int off, int bits)
        {
            int m = 1, sym = 0;
            for (int i = 0; i < bits; i++) { int bit = Bit(pr, off + m); m = (m << 1) + bit; sym |= bit << i; }
            return sym;
        }
    }

    sealed class Len
    {
        ushort[] pr = New(2 + 16 * 8 + 16 * 8 + 256);
        public int Decode(Rc rc, int posState)
        {
            if (rc.Bit(pr, 0) == 0) return rc.Tree(pr, 2 + posState * 8, 3);
            if (rc.Bit(pr, 1) == 0) return 8 + rc.Tree(pr, 2 + 128 + posState * 8, 3);
            return 16 + rc.Tree(pr, 2 + 256, 8);
        }
    }

    static ushort[] New(int n) { ushort[] a = new ushort[n]; for (int i = 0; i < n; i++) a[i] = 1024; return a; }

    public static byte[] Decode(byte[] src, int pos, byte[] props, int outSize)
    {
        int d = props[0];
        int lc = d % 9; d /= 9;
        int lp = d % 5; int pb = d / 5;
        byte[] o = new byte[outSize];
        int op = 0;
        ushort[] lit = New(0x300 << (lc + lp));
        ushort[] isMatch = New(192), isRep = New(12), isG0 = New(12), isG1 = New(12), isG2 = New(12), isRep0Long = New(192);
        ushort[] posSlot = New(4 * 64), posDec = New(115), align = New(16);
        Len lenDec = new Len(), repDec = new Len();
        Rc rc = new Rc(src, pos);
        uint rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0;
        int state = 0;
        int pbMask = (1 << pb) - 1, lpMask = (1 << lp) - 1;
        while (op < outSize)
        {
            int ps = op & pbMask;
            if (rc.Bit(isMatch, (state << 4) + ps) == 0)
            {
                int prev = op > 0 ? o[op - 1] : 0;
                int baseIdx = 0x300 * (((op & lpMask) << lc) + (prev >> (8 - lc)));
                int sym = 1;
                if (state >= 7)
                {
                    int mb = o[op - (int)rep0 - 1];
                    do
                    {
                        int mbit = (mb >> 7) & 1; mb <<= 1;
                        int bit = rc.Bit(lit, baseIdx + ((1 + mbit) << 8) + sym);
                        sym = (sym << 1) | bit;
                        if (mbit != bit) break;
                    } while (sym < 0x100);
                }
                while (sym < 0x100) sym = (sym << 1) | rc.Bit(lit, baseIdx + sym);
                o[op++] = (byte)sym;
                state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6);
                continue;
            }
            int len;
            if (rc.Bit(isRep, state) != 0)
            {
                if (op == 0) throw new InvalidDataException("lzma: bad rep");
                if (rc.Bit(isG0, state) == 0)
                {
                    if (rc.Bit(isRep0Long, (state << 4) + ps) == 0)
                    {
                        state = state < 7 ? 9 : 11;
                        o[op] = o[op - (int)rep0 - 1]; op++;
                        continue;
                    }
                }
                else
                {
                    uint dist;
                    if (rc.Bit(isG1, state) == 0) dist = rep1;
                    else
                    {
                        if (rc.Bit(isG2, state) == 0) dist = rep2;
                        else { dist = rep3; rep3 = rep2; }
                        rep2 = rep1;
                    }
                    rep1 = rep0; rep0 = dist;
                }
                len = repDec.Decode(rc, ps);
                state = state < 7 ? 8 : 11;
            }
            else
            {
                rep3 = rep2; rep2 = rep1; rep1 = rep0;
                len = lenDec.Decode(rc, ps);
                state = state < 7 ? 7 : 10;
                int lenState = len < 3 ? len : 3;
                int slot = rc.Tree(posSlot, lenState * 64, 6);
                uint dist;
                if (slot < 4) dist = (uint)slot;
                else
                {
                    int nd = (slot >> 1) - 1;
                    dist = (uint)((2 | (slot & 1)) << nd);
                    if (slot < 14) dist += (uint)rc.TreeRev(posDec, (int)dist - slot, nd);
                    else { dist += rc.Direct(nd - 4) << 4; dist += (uint)rc.TreeRev(align, 0, 4); }
                }
                if (dist == 0xFFFFFFFF) break;
                rep0 = dist;
                if (rep0 >= (uint)op) throw new InvalidDataException("lzma: bad distance");
            }
            len += 2;
            int from = op - (int)rep0 - 1;
            for (int i = 0; i < len && op < outSize; i++) o[op++] = o[from + i];
        }
        if (op != outSize) throw new InvalidDataException("lzma: short output");
        return o;
    }
}

public static class Zstd
{
    sealed class Fse
    {
        public int Log;
        public byte[] Sym;
        public byte[] Bits;
        public int[] Base;
    }

    sealed class Huf
    {
        public int MaxBits;
        public byte[] Sym;
        public byte[] Bits;
    }

    sealed class Back
    {
        byte[] b; int start; public long Pos;
        public Back(byte[] buf, int s, int e)
        {
            if (e <= s) throw new InvalidDataException("zstd: empty stream");
            b = buf; start = s;
            int last = buf[e - 1];
            if (last == 0) throw new InvalidDataException("zstd: bad stream end");
            int hb = 7; while ((last & (1 << hb)) == 0) hb--;
            Pos = (long)(e - s - 1) * 8 + hb;
        }
        ulong Get(long off, int n)
        {
            if (n == 0) return 0;
            int bi = (int)(off >> 3);
            ulong v = 0;
            for (int k = 0; k < 8; k++) { int idx = start + bi + k; if (bi + k >= 0 && idx < b.Length) v |= (ulong)b[idx] << (8 * k); }
            v >>= (int)(off & 7);
            return n >= 64 ? v : v & ((1UL << n) - 1);
        }
        public int Peek(int n)
        {
            long p = Pos - n;
            if (p >= 0) return (int)Get(p, n);
            int have = (int)(n + p);
            return have <= 0 ? 0 : (int)(Get(0, have) << (int)(-p));
        }
        public int Read(int n) { int v = Peek(n); Pos -= n; return v; }
        public bool Over { get { return Pos < 0; } }
    }

    static readonly int[] LlBase = { 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,18,20,22,24,28,32,40,48,64,128,256,512,1024,2048,4096,8192,16384,32768,65536 };
    static readonly int[] LlBits = { 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,2,2,3,3,4,6,7,8,9,10,11,12,13,14,15,16 };
    static readonly int[] MlBase = { 3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,37,39,41,43,47,51,59,67,83,99,131,259,515,1027,2051,4099,8195,16387,32771,65539 };
    static readonly int[] MlBits = { 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,2,2,3,3,4,4,5,7,8,9,10,11,12,13,14,15,16 };
    static readonly short[] LlDef = { 4,3,2,2,2,2,2,2,2,2,2,2,2,1,1,1,2,2,2,2,2,2,2,2,2,3,2,1,1,1,1,1,-1,-1,-1,-1 };
    static readonly short[] MlDef = { 1,4,3,2,2,2,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1,-1,-1 };
    static readonly short[] OfDef = { 1,1,1,1,1,1,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1 };

    static int HighBit(int v) { int r = -1; while (v != 0) { v >>= 1; r++; } return r; }

    static Fse Build(short[] norm, int n, int log)
    {
        int size = 1 << log;
        Fse t = new Fse { Log = log, Sym = new byte[size], Bits = new byte[size], Base = new int[size] };
        int[] next = new int[n];
        int high = size - 1;
        for (int s = 0; s < n; s++)
        {
            if (norm[s] == -1) { t.Sym[high--] = (byte)s; next[s] = 1; }
            else next[s] = norm[s];
        }
        int step = (size >> 1) + (size >> 3) + 3, mask = size - 1, pos = 0;
        for (int s = 0; s < n; s++)
        {
            for (int i = 0; i < norm[s]; i++)
            {
                t.Sym[pos] = (byte)s;
                do { pos = (pos + step) & mask; } while (pos > high);
            }
        }
        if (pos != 0) throw new InvalidDataException("zstd: bad fse table");
        for (int u = 0; u < size; u++)
        {
            int s = t.Sym[u];
            int ns = next[s]++;
            int nb = log - HighBit(ns);
            t.Bits[u] = (byte)nb;
            t.Base[u] = (ns << nb) - size;
        }
        return t;
    }

    static Fse Rle(int sym)
    {
        return new Fse { Log = 0, Sym = new byte[] { (byte)sym }, Bits = new byte[] { 0 }, Base = new int[] { 0 } };
    }

    static Fse ReadTable(byte[] b, ref int p, int end, int maxLog, int maxSym)
    {
        long bit = 0;
        int p0 = p;
        Func<int, int> peek = delegate (int n)
        {
            long q = (long)p0 * 8 + bit;
            int v = 0;
            for (int k = 0; k < n; k++)
            {
                long a = q + k;
                int bi = (int)(a >> 3);
                if (bi < end && ((b[bi] >> (int)(a & 7)) & 1) != 0) v |= 1 << k;
            }
            return v;
        };
        int log = peek(4) + 5; bit += 4;
        if (log > maxLog) throw new InvalidDataException("zstd: table log too big");
        int remaining = (1 << log) + 1, threshold = 1 << log, nbBits = log + 1;
        short[] norm = new short[maxSym + 1];
        int sym = 0;
        bool prev0 = false;
        while (remaining > 1 && sym <= maxSym)
        {
            if (prev0)
            {
                int n0 = sym;
                while (true)
                {
                    int r = peek(2); bit += 2;
                    n0 += r;
                    if (r != 3) break;
                }
                if (n0 > maxSym + 1) throw new InvalidDataException("zstd: bad zero run");
                while (sym < n0) norm[sym++] = 0;
                prev0 = false;
                if (sym > maxSym) break;
            }
            int max = (2 * threshold - 1) - remaining;
            int count;
            int v = peek(nbBits);
            if ((v & (threshold - 1)) < max) { count = v & (threshold - 1); bit += nbBits - 1; }
            else { count = v & (2 * threshold - 1); if (count >= threshold) count -= max; bit += nbBits; }
            count--;
            remaining -= count < 0 ? -count : count;
            norm[sym++] = (short)count;
            prev0 = count == 0;
            while (remaining < threshold) { nbBits--; threshold >>= 1; }
        }
        if (remaining != 1) throw new InvalidDataException("zstd: bad table counts");
        p += (int)((bit + 7) >> 3);
        return Build(norm, sym, log);
    }

    static Huf ReadHuf(byte[] b, ref int p)
    {
        int hdr = b[p++];
        byte[] w = new byte[256];
        int n;
        if (hdr < 128)
        {
            int s = p, e = p + hdr;
            int q = s;
            Fse t = ReadTable(b, ref q, e, 6, 255);
            Back br = new Back(b, q, e);
            int s1 = br.Read(t.Log), s2 = br.Read(t.Log);
            n = 0;
            while (true)
            {
                w[n++] = t.Sym[s1]; s1 = t.Base[s1] + br.Read(t.Bits[s1]);
                if (br.Over) { w[n++] = t.Sym[s2]; break; }
                w[n++] = t.Sym[s2]; s2 = t.Base[s2] + br.Read(t.Bits[s2]);
                if (br.Over) { w[n++] = t.Sym[s1]; break; }
                if (n > 253) throw new InvalidDataException("zstd: too many weights");
            }
            p = e;
        }
        else
        {
            n = hdr - 127;
            for (int i = 0; i < n; i += 2)
            {
                int v = b[p + i / 2];
                w[i] = (byte)(v >> 4);
                if (i + 1 < n) w[i + 1] = (byte)(v & 15);
            }
            p += (n + 1) / 2;
        }
        int sum = 0;
        for (int i = 0; i < n; i++) if (w[i] > 0) sum += 1 << (w[i] - 1);
        int maxBits = HighBit(sum) + 1;
        int left = (1 << maxBits) - sum;
        if (left <= 0 || (left & (left - 1)) != 0) throw new InvalidDataException("zstd: bad huffman weights");
        w[n] = (byte)(HighBit(left) + 1);
        n++;
        Huf h = new Huf { MaxBits = maxBits, Sym = new byte[1 << maxBits], Bits = new byte[1 << maxBits] };
        int pos = 0;
        for (int wt = 1; wt <= maxBits; wt++)
        {
            for (int s = 0; s < n; s++)
            {
                if (w[s] != wt) continue;
                int cnt = 1 << (wt - 1);
                for (int k = 0; k < cnt; k++) { h.Sym[pos] = (byte)s; h.Bits[pos] = (byte)(maxBits + 1 - wt); pos++; }
            }
        }
        if (pos != 1 << maxBits) throw new InvalidDataException("zstd: bad huffman table");
        return h;
    }

    static void HufStream(byte[] b, int s, int e, Huf h, byte[] o, int op, int count)
    {
        Back br = new Back(b, s, e);
        for (int i = 0; i < count; i++)
        {
            int idx = br.Peek(h.MaxBits);
            o[op + i] = h.Sym[idx];
            br.Pos -= h.Bits[idx];
        }
        if (br.Pos != 0) throw new InvalidDataException("zstd: huffman stream size");
    }

    sealed class Out
    {
        public byte[] B; public int N;
        public Out(int cap) { B = new byte[Math.Max(cap, 64)]; }
        public void Need(int extra)
        {
            if (N + extra <= B.Length) return;
            int c = B.Length * 2; while (c < N + extra) c *= 2;
            Array.Resize(ref B, c);
        }
    }

    public static byte[] Decode(byte[] b, int p, int end, int expected)
    {
        Out o = new Out(expected);
        while (p + 4 <= end)
        {
            uint magic = BitConverter.ToUInt32(b, p);
            if ((magic & 0xFFFFFFF0) == 0x184D2A50) { p += 8 + (int)BitConverter.ToUInt32(b, p + 4); continue; }
            if (magic != 0xFD2FB528) break;
            p += 4;
            p = Frame(b, p, end, o);
        }
        byte[] r = new byte[o.N];
        Array.Copy(o.B, r, o.N);
        return r;
    }

    static int Frame(byte[] b, int p, int end, Out o)
    {
        int fhd = b[p++];
        int fcsFlag = fhd >> 6, single = (fhd >> 5) & 1, checksum = (fhd >> 2) & 1, did = fhd & 3;
        if (single == 0) p++;
        p += did == 0 ? 0 : (did == 1 ? 1 : (did == 2 ? 2 : 4));
        p += fcsFlag == 0 ? single : (fcsFlag == 1 ? 2 : (fcsFlag == 2 ? 4 : 8));
        int frameStart = o.N;
        int[] rep = { 1, 4, 8 };
        Huf huf = null;
        Fse ll = null, of = null, ml = null;
        while (true)
        {
            int h = b[p] | (b[p + 1] << 8) | (b[p + 2] << 16);
            p += 3;
            bool last = (h & 1) != 0;
            int type = (h >> 1) & 3, size = h >> 3;
            if (type == 0) { o.Need(size); Array.Copy(b, p, o.B, o.N, size); o.N += size; p += size; }
            else if (type == 1) { o.Need(size); for (int i = 0; i < size; i++) o.B[o.N++] = b[p]; p += 1; }
            else if (type == 2) { Block(b, p, p + size, o, rep, ref huf, ref ll, ref of, ref ml, frameStart); p += size; }
            else throw new InvalidDataException("zstd: reserved block");
            if (last) break;
        }
        if (checksum != 0) p += 4;
        return p;
    }

    static void Block(byte[] b, int p, int end, Out o, int[] rep, ref Huf huf, ref Fse ll, ref Fse of, ref Fse ml, int frameStart)
    {
        int b0 = b[p];
        int ltype = b0 & 3, sf = (b0 >> 2) & 3;
        int regen, comp = 0, streams = 1;
        if (ltype < 2)
        {
            if (sf == 0 || sf == 2) { regen = b0 >> 3; p += 1; }
            else if (sf == 1) { regen = (b0 >> 4) + (b[p + 1] << 4); p += 2; }
            else { regen = (b0 >> 4) + (b[p + 1] << 4) + (b[p + 2] << 12); p += 3; }
        }
        else
        {
            if (sf < 2)
            {
                int h = b[p] | (b[p + 1] << 8) | (b[p + 2] << 16);
                regen = (h >> 4) & 0x3FF; comp = (h >> 14) & 0x3FF; p += 3; streams = sf == 0 ? 1 : 4;
            }
            else if (sf == 2)
            {
                long h = b[p] | ((long)b[p + 1] << 8) | ((long)b[p + 2] << 16) | ((long)b[p + 3] << 24);
                regen = (int)((h >> 4) & 0x3FFF); comp = (int)((h >> 18) & 0x3FFF); p += 4; streams = 4;
            }
            else
            {
                long h = b[p] | ((long)b[p + 1] << 8) | ((long)b[p + 2] << 16) | ((long)b[p + 3] << 24) | ((long)b[p + 4] << 32);
                regen = (int)((h >> 4) & 0x3FFFF); comp = (int)((h >> 22) & 0x3FFFF); p += 5; streams = 4;
            }
        }
        byte[] lit = new byte[regen];
        if (ltype == 0) { Array.Copy(b, p, lit, 0, regen); p += regen; }
        else if (ltype == 1) { for (int i = 0; i < regen; i++) lit[i] = b[p]; p += 1; }
        else
        {
            int ce = p + comp;
            if (ltype == 2) huf = ReadHuf(b, ref p);
            if (huf == null) throw new InvalidDataException("zstd: no huffman table");
            if (streams == 1) HufStream(b, p, ce, huf, lit, 0, regen);
            else
            {
                int s1 = b[p] | (b[p + 1] << 8), s2 = b[p + 2] | (b[p + 3] << 8), s3 = b[p + 4] | (b[p + 5] << 8);
                int q = p + 6;
                int seg = (regen + 3) / 4;
                HufStream(b, q, q + s1, huf, lit, 0, seg); q += s1;
                HufStream(b, q, q + s2, huf, lit, seg, seg); q += s2;
                HufStream(b, q, q + s3, huf, lit, 2 * seg, seg); q += s3;
                HufStream(b, q, ce, huf, lit, 3 * seg, regen - 3 * seg);
            }
            p = ce;
        }

        int nseq = b[p++];
        if (nseq >= 128)
        {
            if (nseq < 255) { nseq = ((nseq - 128) << 8) + b[p++]; }
            else { nseq = b[p] + (b[p + 1] << 8) + 0x7F00; p += 2; }
        }
        int lp = 0;
        if (nseq > 0)
        {
            int modes = b[p++];
            ll = Pick(b, ref p, end, (modes >> 6) & 3, ll, LlDef, 6, 9, 35);
            of = Pick(b, ref p, end, (modes >> 4) & 3, of, OfDef, 5, 8, 31);
            ml = Pick(b, ref p, end, (modes >> 2) & 3, ml, MlDef, 6, 9, 52);
            Back br = new Back(b, p, end);
            int sl = br.Read(ll.Log), so = br.Read(of.Log), sm = br.Read(ml.Log);
            for (int i = 0; i < nseq; i++)
            {
                int ofc = of.Sym[so], llc = ll.Sym[sl], mlc = ml.Sym[sm];
                if (ofc > 31) throw new InvalidDataException("zstd: bad offset code");
                int ofv = (int)((1u << ofc) + (uint)br.Read(ofc));
                int mlen = MlBase[mlc] + br.Read(MlBits[mlc]);
                int llen = LlBase[llc] + br.Read(LlBits[llc]);
                int off;
                if (ofv > 3) { off = ofv - 3; rep[2] = rep[1]; rep[1] = rep[0]; rep[0] = off; }
                else
                {
                    int idx = ofv - 1 + (llen == 0 ? 1 : 0);
                    if (idx == 0) off = rep[0];
                    else
                    {
                        off = idx == 3 ? rep[0] - 1 : rep[idx];
                        if (idx > 1) rep[2] = rep[1];
                        rep[1] = rep[0]; rep[0] = off;
                    }
                }
                if (i < nseq - 1)
                {
                    sl = ll.Base[sl] + br.Read(ll.Bits[sl]);
                    sm = ml.Base[sm] + br.Read(ml.Bits[sm]);
                    so = of.Base[so] + br.Read(of.Bits[so]);
                }
                if (lp + llen > regen) throw new InvalidDataException("zstd: literals overrun");
                o.Need(llen + mlen);
                Array.Copy(lit, lp, o.B, o.N, llen); o.N += llen; lp += llen;
                if (off <= 0 || off > o.N) throw new InvalidDataException("zstd: bad offset");
                int from = o.N - off;
                for (int k = 0; k < mlen; k++) o.B[o.N++] = o.B[from + k];
            }
            if (br.Pos != 0) throw new InvalidDataException("zstd: sequence stream size");
        }
        int rest = regen - lp;
        o.Need(rest);
        Array.Copy(lit, lp, o.B, o.N, rest); o.N += rest;
    }

    static Fse Pick(byte[] b, ref int p, int end, int mode, Fse prev, short[] def, int defLog, int maxLog, int maxSym)
    {
        if (mode == 0) return Build(def, def.Length, defLog);
        if (mode == 1) return Rle(b[p++]);
        if (mode == 2) return ReadTable(b, ref p, end, maxLog, maxSym);
        if (prev == null) throw new InvalidDataException("zstd: repeat without table");
        return prev;
    }
}
'@
    try { Add-Type -TypeDefinition $code -ReferencedAssemblies System.IO.Compression -ErrorAction Stop; return $true }
    catch { return $false }
}

function Get-CdnHosts {
    $hosts = New-Object System.Collections.Generic.List[string]
    try {
        $r = Invoke-RestMethod 'https://api.steampowered.com/IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id=0' -TimeoutSec 15
        foreach ($s in $r.response.servers) {
            if ($s.host -and ($s.type -eq 'SteamCache' -or $s.type -eq 'CDN') -and $s.https_support -ne 'unavailable' -and -not $hosts.Contains($s.host)) { $hosts.Add($s.host) }
        }
    }
    catch {}
    $hosts.Add('steampipe.akamaized.net')
    return ,$hosts
}

function Get-Chunk([string]$Depot, $Chunk, [byte[]]$Key) {
    for ($try = 0; $try -lt 6; $try++) {
        $h = $script:cdnHosts[$script:cdnIdx % $script:cdnHosts.Count]
        try {
            $data = (New-Object System.Net.WebClient).DownloadData("https://$h/depot/$Depot/chunk/$($Chunk.Id)")
            $plain = [LtChunk]::Process($data, $Key, $Chunk.Size)
            if ([LtChunk]::Sha1Hex($plain) -eq $Chunk.Id) { return ,$plain }
        }
        catch {}
        $script:cdnIdx++
    }
    return $null
}

function Remove-Part([string]$Path) {
    try { [System.IO.File]::Delete($Path) } catch {}
}

function Repair-GameFile([string]$Rel) {
    $e = $expected[$Rel]
    $keyHex = Get-DepotKey $e.Depot
    if ($keyHex -notmatch '^[0-9a-fA-F]{64}$') { return "no depot key in the game's lua" }
    $kb = New-Object byte[] 32
    for ($x = 0; $x -lt 32; $x++) { $kb[$x] = [Convert]::ToByte($keyHex.Substring($x * 2, 2), 16) }
    $dest = Join-Path $installDir $Rel
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $tmp = "$dest.ltpart"
    $err = $null
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($tmp, 'Create', 'ReadWrite', 'None')
        $fs.SetLength([int64]$e.Size)
        foreach ($c in (Get-FileChunks $e)) {
            $plain = Get-Chunk $e.Depot $c $kb
            if ($null -eq $plain) { $err = "couldn't download part of it"; break }
            $fs.Position = [int64]$c.Offset
            $fs.Write($plain, 0, $plain.Length)
        }
        if (-not $err -and $e.Sha -and $e.Size -gt 0) {
            $fs.Position = 0
            $sha1 = [System.Security.Cryptography.SHA1]::Create()
            $h = [BitConverter]::ToString($sha1.ComputeHash($fs)).Replace('-', '')
            $sha1.Dispose()
            if ($h -ne $e.Sha) { $err = "the download didn't match Steam's copy" }
        }
    }
    catch { $err = $_.Exception.Message }
    finally { if ($fs) { $fs.Dispose() } }
    if ($err) { Remove-Part $tmp; return $err }
    try {
        if (Test-Path -LiteralPath $dest) {
            $old = Join-Path $script:repairBackup $Rel
            $op = Split-Path -Parent $old
            if (-not (Test-Path -LiteralPath $op)) { New-Item -ItemType Directory -Path $op -Force | Out-Null }
            Move-Item -LiteralPath $dest -Destination $old -Force -ErrorAction Stop
        }
        Move-Item -LiteralPath $tmp -Destination $dest -Force -ErrorAction Stop
    }
    catch { Remove-Part $tmp; return $_.Exception.Message }
    return $null
}

if ($listOk -and -not ($started -and -not $done)) {
    Write-Host ""
    Write-Host "[*] Checking that every game file is back..." -ForegroundColor Cyan
    $broken = New-Object System.Collections.Generic.List[string]
    $brokenBytes = [uint64]0
    $total = 0
    foreach ($rel in @($expected.Keys)) {
        $e = $expected[$rel]
        if ($e.Dir -or (($e.Flags -band 512) -ne 0) -or $rel -match $saveDir) { continue }
        $total++
        $full = Join-Path $installDir $rel
        $bad = -not [System.IO.File]::Exists($full)
        if (-not $bad) {
            $len = (New-Object System.IO.FileInfo($full)).Length
            $code = $rel -match '(?i)\.(exe|dll|so|bin|asi)$'
            if ((($e.Flags -band 3) -eq 0 -or $code) -and [uint64]$len -ne $e.Size) { $bad = $true }
            elseif ($code -or $changed.Contains($rel)) { $bad = Test-FileChanged $full $rel $e }
        }
        if ($bad) { $broken.Add($rel); $brokenBytes += $e.Size }
    }

    if ($broken.Count -eq 0) {
        Write-Host "[+] Every game file matches Steam's list." -ForegroundColor Green
    }
    elseif ($broken.Count -gt [Math]::Max(50, [int]($total / 4)) -or $brokenBytes -gt 8GB) {
        Write-Host "[!] $($broken.Count) game files ($(Format-Size $brokenBytes)) are still missing or different. That's too much to fetch here." -ForegroundColor Yellow
        Write-Host "    In Steam: right-click the game, Properties, Installed Files, Verify integrity of game files." -ForegroundColor Yellow
    }
    elseif (-not (Initialize-ChunkTools)) {
        Write-Host "[!] $($broken.Count) file(s) are still missing or different, and this PC couldn't load the downloader." -ForegroundColor Yellow
        foreach ($rel in ($broken | Select-Object -First 15)) { Write-Host "    - $rel" -ForegroundColor Yellow }
    }
    else {
        Write-Host "[*] Steam didn't put back $($broken.Count) file(s) ($(Format-Size $brokenBytes)). Downloading them from Steam's servers..." -ForegroundColor Yellow
        $script:cdnHosts = Get-CdnHosts
        $script:cdnIdx = 0
        $script:repairBackup = if ($backup) { $backup } else { Join-Path $env:LOCALAPPDATA ("LuaTools\removed\$AppID\" + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
        $fixed = 0
        $left = New-Object System.Collections.Generic.List[string]
        foreach ($rel in $broken) {
            Write-Host "    - $rel ($(Format-Size $expected[$rel].Size))" -ForegroundColor DarkGray
            $why = Repair-GameFile $rel
            if ($why) { $left.Add("$rel ($why)") } else { $fixed++ }
        }
        if ($fixed -gt 0) { Write-Host "[+] Downloaded $fixed file(s), they now match Steam's copy." -ForegroundColor Green }
        if ($left.Count -gt 0) {
            Write-Host "[!] Couldn't fix $($left.Count) file(s):" -ForegroundColor Yellow
            foreach ($l in ($left | Select-Object -First 15)) { Write-Host "    - $l" -ForegroundColor Yellow }
            Write-Host "    In Steam: right-click the game, Properties, Installed Files, Verify integrity of game files." -ForegroundColor Yellow
        }
    }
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
