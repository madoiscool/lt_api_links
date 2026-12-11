# LuaTools Validator is part of TokeerDRM now. Old commands still land here and get
# passed on with the same variables ($AppID, $LuaToolsTicket, $LuaToolsInstallOnly,
# $LuaToolsLockOnly, $LuaToolsAllowUpdates, $LuaToolsNoLock).

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Write-Host "[*] LuaTools Validator is now part of TokeerDRM. Getting TokeerDRM..." -ForegroundColor Cyan
try {
    $ltSetup = Invoke-RestMethod -Uri 'https://luatools.vercel.app/TokeerDRM.ps1' -TimeoutSec 15
}
catch {
    Write-Host "Main server unreachable, trying the backup server..." -ForegroundColor Yellow
    $ltSetup = Invoke-RestMethod -Uri 'https://raw.githubusercontent.com/madoiscool/lt_api_links/main/TokeerDRM.ps1'
}
Invoke-Expression $ltSetup
