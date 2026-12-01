# Launcher for an installed ZWA bundle. Reuses a healthy detached server or
# starts one, then opens the app page on a click. No port argument is accepted:
# the live port always comes from .env at run time. Never prints .env or secrets.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$installDir = Split-Path -Parent $PSScriptRoot
$pidFile = Join-Path $installDir 'zwa-server.pid'
$logFile = Join-Path $installDir 'zwa-server.log'

$ensureOnly = $false
if ($args.Count -gt 0) {
    if ($args.Count -eq 1 -and [string]$args[0] -eq '--ensure-running') {
        $ensureOnly = $true
    } else {
        [Console]::Error.WriteLine('ERROR: unsupported argument; this launcher takes no port.')
        exit 2
    }
}

# Read the persisted PORT line only; no other .env value is emitted.
function Get-PersistedPort {
    $envPath = Join-Path $installDir '.env'
    if (-not (Test-Path -LiteralPath $envPath)) { return $null }
    foreach ($line in [IO.File]::ReadAllLines($envPath)) {
        if ($line -match '^PORT=([^\r\n]*)$') {
            $value = 0
            if ([int]::TryParse($Matches[1], [ref]$value) -and $value -ge 1 -and $value -le 65535) { return $value }
            return $null
        }
    }
    return $null
}

function Test-PidAlive([int]$processId) {
    try {
        [void](Get-Process -Id $processId -ErrorAction Stop)
        return $true
    } catch {
        return $false
    }
}

function Test-Health([string]$healthUrl) {
    try {
        $response = Invoke-WebRequest -Uri $healthUrl -UseBasicParsing -TimeoutSec 2
        return ([int]$response.StatusCode -eq 200)
    } catch {
        return $false
    }
}

function Get-ResolvedPort([string]$json) {
    $parsed = $json | ConvertFrom-Json
    $value = [int]$parsed.port
    if ($value -lt 1 -or $value -gt 65535) { throw 'Invalid port returned by installer-port.mjs' }
    return $value
}

$appUrl = $null
$port = Get-PersistedPort
if ($null -ne $port -and (Test-Path -LiteralPath $pidFile)) {
    $pidText = (Get-Content -LiteralPath $pidFile -Raw).Trim()
    $pidValue = 0
    if ([int]::TryParse($pidText, [ref]$pidValue) -and (Test-PidAlive $pidValue)) {
        $healthUrl = "http://127.0.0.1:$port/health/live"
        if (Test-Health $healthUrl) {
            $appUrl = "http://localhost:$port/"
        }
    }
}

if ($null -eq $appUrl) {
    # Not healthy: resolve the live port from .env with the existing numeric
    # parser, then start exactly one detached hidden server.
    Push-Location -LiteralPath $installDir
    try {
        $portJson = (& node scripts/installer-port.mjs --env .env --json) -join "`n"
    } finally {
        Pop-Location
    }
    if ($LASTEXITCODE -ne 0) { throw 'Port resolution failed; check .env PORT.' }
    $port = Get-ResolvedPort $portJson
    $healthUrl = "http://127.0.0.1:$port/health/live"
    $appUrl = "http://localhost:$port/"

    if (-not (Test-Path -LiteralPath $logFile)) { New-Item -ItemType File -Path $logFile -Force | Out-Null }
    $nodePath = (Get-Command node -ErrorAction Stop).Source
    $process = Start-Process -FilePath $nodePath -ArgumentList 'dist/server/index.js' -WorkingDirectory $installDir -PassThru -WindowStyle Hidden
    $spawnedPid = $process.Id
    [IO.File]::WriteAllText($pidFile, "$spawnedPid`n")

    $deadline = (Get-Date).AddSeconds(15)
    $healthy = $false
    while ((Get-Date) -lt $deadline) {
        if ($process.HasExited) { break }
        if (Test-Health $healthUrl) { $healthy = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $healthy) { $healthy = Test-Health $healthUrl }

    if (-not $healthy) {
        # Clear only the PID we just wrote, and only if it still belongs to us.
        if (Test-Path -LiteralPath $pidFile) {
            $currentText = (Get-Content -LiteralPath $pidFile -Raw).Trim()
            $currentValue = 0
            if ([int]::TryParse($currentText, [ref]$currentValue) -and $currentValue -eq $spawnedPid) {
                Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
            }
        }
        [Console]::Error.WriteLine("ERROR: ZWA server did not become healthy; see $logFile")
        exit 1
    }
}

Write-Output "URL=$appUrl"
if ($ensureOnly) { exit 0 }

# Click path: open only after health succeeded.
try {
    Start-Process $appUrl
    exit 0
} catch {
    # Fall through to Invoke-Item.
}
Invoke-Item $appUrl
