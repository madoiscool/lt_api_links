# TKCHECK 1
# Runs the Devuvo check inside TokeerDRM's Validate tab. The app downloads this
# file on every run, so changes here reach everyone without an app update.
# The app sets TK_APPID, TK_TICKET, TK_LOG and TK_SCRIPT (path to Devuvo.ps1)
# and reads the transcript back. Markers the app understands:
#   ##LTERR## title | message     error shown in the app
#   ##LTSENT## code               report reached the ticket
#   ##LTPROGRESS## pct message    progress bar

$ErrorActionPreference = 'Continue'
try { Start-Transcript -LiteralPath $env:TK_LOG -Force | Out-Null } catch {}
$env:LUATOOLS_APP_MODE = '1'
$env:TOKEERDRM_APP = '1'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$AppID = "$env:TK_APPID"
$tkTicket = "$env:TK_TICKET".ToLower()

function Show-LuaError {
    param([string]$Title, [string]$Message)
    Write-Host ('##LTERR## ' + $Title + ' | ' + ($Message -replace '\r?\n', ' '))
    Write-Host ''
    Write-Host $Title -ForegroundColor Red
    foreach ($l in ($Message -split "`n")) { Write-Host "  $l" -ForegroundColor Yellow }
}

function Edit-First([string]$Text, [string]$Find, [string]$With) {
    $rx = New-Object System.Text.RegularExpressions.Regex([regex]::Escape($Find))
    return $rx.Replace($Text, $With, 1)
}

try { $src = [IO.File]::ReadAllText($env:TK_SCRIPT) }
catch {
    Show-LuaError 'Check failed' "Couldn't read the check script: $($_.Exception.Message)"
    return
}

# The app has no console, so nothing may wait for a key press.
$src = [regex]::Replace($src, '\$Host\.UI\.RawUI\.ReadKey\([^)]*\)', '$null')
# Devuvo's popup would block an invisible window; ours above prints a marker.
$src = Edit-First $src 'function Show-LuaError {' 'function Show-LuaErrorPopup {'

if ($tkTicket -match '^[a-z0-9]{20,40}$') {
    # Devuvo's own version waits up to 3 minutes for the bot before it goes on.
    # The app follows the ticket itself, so send the report and carry on.
    $src = Edit-First $src 'function Send-ReportToTicket {' 'function Send-ReportToTicketWait {'
    function Send-ReportToTicket {
        param([string]$Code)
        if (-not $Code) { return }
        Write-Host "`n[*] Sending your report to your ticket..." -ForegroundColor Cyan
        try {
            $b = [Text.Encoding]::UTF8.GetBytes((@{ ticket = $tkTicket; code = $Code } | ConvertTo-Json -Compress))
            $null = Invoke-RestMethod -Uri 'https://luastools.xyz/report/claim' -Method Post -Body $b -ContentType 'application/json' -TimeoutSec 20
            Write-Host ('##LTSENT## ' + $Code)
            Write-Host '    [+] Sent to your ticket.' -ForegroundColor Green
        }
        catch {
            Write-Host "    [-] Couldn't send it to your ticket automatically. Paste the code above in your ticket." -ForegroundColor Yellow
        }
    }
    try {
        $td = Join-Path $env:LOCALAPPDATA 'LuaToolsValidator'
        New-Item -ItemType Directory -Force -Path $td | Out-Null
        [ordered]@{ ticket = $tkTicket; appid = $AppID; created = [long]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $td 'ticket.json') -Encoding ASCII
    }
    catch { Write-Host "[!] Couldn't link this run to your ticket, paste the code yourself." }
}

Invoke-Expression $src
