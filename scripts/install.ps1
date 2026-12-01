# One-command ZWA install/update for Windows: fetches the prebuilt zwa-deploy.zip
# GitHub Release asset, installs runtime deps, configures .env, starts one detached
# server after a bounded health check and writes a launcher shortcut — no build,
# no remote copy and no autostart service.
# Optional parse check where PowerShell exists:
#   pwsh -NoProfile -Command "[void][scriptblock]::Create((Get-Content -Raw scripts/install.ps1))"
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$githubRepoUrl = if ($env:GITHUB_REPO_URL) { $env:GITHUB_REPO_URL } else { 'https://github.com/aka-vn/pub-tools' }
$repo = if ($env:GITHUB_REPO) { $env:GITHUB_REPO } else { $githubRepoUrl -replace '^https://github\.com/', '' }
$assetName = if ($env:ASSET_NAME) { $env:ASSET_NAME } else { 'zwa-deploy.zip' }
$version = if ($args.Count -gt 0) { [string]$args[0] } else { 'latest' }
$installDir = Join-Path $env:USERPROFILE 'zwa'
$stageRoot = $null

function Test-AllowedEntry([string]$name) {
    return ($name -ceq 'package.json' -or $name -ceq 'package-lock.json' -or
        $name.StartsWith('vendor/node-sqlite-shim/', [StringComparison]::Ordinal) -or
        $name.StartsWith('scripts/', [StringComparison]::Ordinal) -or
        $name.StartsWith('dist/', [StringComparison]::Ordinal))
}

function Ensure-Node {
    if (Get-Command node -ErrorAction SilentlyContinue) { return }
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        & winget install --id OpenJS.NodeJS.LTS -e --accept-source-agreements --accept-package-agreements
        if ($LASTEXITCODE -ne 0) { throw 'winget Node.js install failed. Install Node 22 LTS from https://nodejs.org/.' }
        $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if ($machinePath) { $env:Path = $machinePath + ';' + $env:Path }
        if ($userPath) { $env:Path = $userPath + ';' + $env:Path }
    } else {
        throw 'Node.js is missing and winget is unavailable. Install Node 22 LTS from https://nodejs.org/ then rerun this installer.'
    }
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
        throw 'Node.js still not found on PATH. Open a fresh terminal or install Node 22 LTS from https://nodejs.org/.'
    }
}

function Get-ReleaseMetadata {
    param([string]$ApiUrl, [hashtable]$Headers)
    try {
        $response = Invoke-WebRequest -Uri $ApiUrl -Headers $Headers -UseBasicParsing -TimeoutSec 30
        return ($response.Content | ConvertFrom-Json)
    } catch {
        $code = 0
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        $rateLimited = $false
        if ($_.Exception.Response -and $_.Exception.Response.Headers) {
            $remaining = $_.Exception.Response.Headers['X-RateLimit-Remaining']
            if ($remaining -and [string]$remaining -eq '0') { $rateLimited = $true }
        }
        switch ($code) {
            404 { throw "Release not found (404) for $repo version $version. Check the version argument and GITHUB_REPO." }
            403 {
                if ($rateLimited) { throw 'GitHub API rate limit reached (403). Provide GITHUB_TOKEN or retry later.' }
                throw "GitHub denied access (403) to $repo. For a private repo set GITHUB_TOKEN to a token with release read access."
            }
            429 { throw 'GitHub API rate limit reached (429). Provide GITHUB_TOKEN or retry later.' }
            default { throw 'Could not read GitHub Releases metadata over HTTPS/TLS 1.2. Check network and proxy settings.' }
        }
    }
}

function Test-ZipArchive {
    param([string]$ZipPath, [string]$Stage)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stream = [IO.File]::OpenRead($ZipPath)
    try {
        if ($stream.Length -le 0) { throw 'Downloaded archive is empty.' }
        $magic = New-Object byte[] 2
        [void]$stream.Read($magic, 0, 2)
        if ($magic[0] -ne 0x50 -or $magic[1] -ne 0x4b) { throw 'Downloaded file has no ZIP magic bytes.' }
    } finally {
        $stream.Dispose()
    }
    if ($env:ZWA_DEPLOY_SHA256) {
        if ($env:ZWA_DEPLOY_SHA256 -notmatch '^[A-Fa-f0-9]{64}$') { throw 'ZWA_DEPLOY_SHA256 must be exactly 64 hex characters.' }
        $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $ZipPath).Hash.ToLowerInvariant()
        if ($actual -ne $env:ZWA_DEPLOY_SHA256.ToLowerInvariant()) { throw 'Checksum mismatch: the downloaded archive does not match ZWA_DEPLOY_SHA256.' }
    }

    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        if ($archive.Entries.Count -gt 1000) { throw 'Archive entry count exceeds 1000.' }
        $total = 0
        $names = @{}
        foreach ($entry in $archive.Entries) {
            $full = $entry.FullName
            $segments = $full -split '/'
            if (-not $full -or $full.Contains('\') -or $full.StartsWith('/') -or $full -match '^[A-Za-z]:' -or
                ($segments -contains '..') -or ($segments -contains '.') -or $names.ContainsKey($full)) {
                throw 'Archive contains a traversal, duplicate or out-of-allowlist entry.'
            }
            $attributes = 0
            if ($entry.PSObject.Properties.Name -contains 'ExternalAttributes') {
                $attributes = [int]$entry.ExternalAttributes
            } elseif ($entry.PSObject.Properties.Name -contains 'Attributes') {
                $attributes = [int]$entry.Attributes
            }
            # .NET Framework exposes DOS ReparsePoint; .NET Core exposes Unix mode bits.
            $unixType = ($attributes -shr 16) -band 0xF000
            if (($attributes -band [int][IO.FileAttributes]::ReparsePoint) -ne 0 -or
                $unixType -eq 0xA000 -or $unixType -eq 0xC000 -or $unixType -eq 0xE000) {
                throw 'Archive contains a link entry, which is not allowed.'
            }
            if (-not (Test-AllowedEntry $full)) { throw 'Archive contains an out-of-allowlist entry.' }
            $names[$full] = $true
            $total += $entry.Length
            if ($total -gt 209715200) { throw 'Archive uncompressed size exceeds 200 MiB.' }
        }
        foreach ($required in @('package.json', 'package-lock.json', 'vendor/node-sqlite-shim/package.json',
                'scripts/env-init.mjs', 'scripts/installer-port.mjs', 'dist/ui/index.html', 'dist/server/index.js')) {
            if (-not $names.ContainsKey($required)) { throw "Archive is missing required file: $required" }
        }

        $root = [IO.Path]::GetFullPath($Stage)
        foreach ($entry in $archive.Entries) {
            $relative = $entry.FullName.Replace('/', [IO.Path]::DirectorySeparatorChar)
            $target = [IO.Path]::GetFullPath((Join-Path $root $relative))
            if (-not $target.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Archive entry escapes the staging directory.'
            }
            if ($entry.FullName.EndsWith('/')) {
                [IO.Directory]::CreateDirectory($target) | Out-Null
            } else {
                $parent = [IO.Path]::GetDirectoryName($target)
                [IO.Directory]::CreateDirectory($parent) | Out-Null
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
            }
        }
    } finally {
        $archive.Dispose()
    }
}

function Promote-Bundle {
    param([string]$Stage)
    New-Item -ItemType Directory -Force -Path $installDir | Out-Null
    # dist/ and vendor/node-sqlite-shim are authoritative; all other top-level
    # entries (.env, data/, node_modules/, logs, unknown top-level paths) are preserved.
    foreach ($relative in @('dist', 'vendor/node-sqlite-shim')) {
        $targetPath = Join-Path $installDir $relative
        $existing = Get-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue
        if ($existing -and ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing to replace linked $relative in $installDir; fix it manually."
        }
        if (Test-Path -LiteralPath $targetPath) { Remove-Item -LiteralPath $targetPath -Recurse -Force }
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $installDir 'vendor') | Out-Null
    Copy-Item -LiteralPath (Join-Path $Stage 'dist') -Destination $installDir -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $Stage 'vendor/node-sqlite-shim') -Destination (Join-Path $installDir 'vendor') -Recurse -Force
    foreach ($manifest in @('package.json', 'package-lock.json')) {
        Copy-Item -LiteralPath (Join-Path $Stage $manifest) -Destination (Join-Path $installDir $manifest) -Force
    }
    # Overwrite only scripts provided by the archive; unknown scripts stay.
    Get-ChildItem -LiteralPath (Join-Path $Stage 'scripts') -Recurse -File | ForEach-Object {
        $relative = $_.FullName.Substring($Stage.Length + 1)
        $destination = Join-Path $installDir $relative
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination)) | Out-Null
        Copy-Item -LiteralPath $_.FullName -Destination $destination -Force
    }
}

try {
    if ($repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') { throw 'GITHUB_REPO must be owner/name (letters, digits, dot, dash, underscore).' }
    if ($assetName -notmatch '^[A-Za-z0-9._-]+\.zip$' -or $assetName.Contains('/') -or $assetName.Contains('\') -or $assetName.Contains('..')) {
        throw 'ASSET_NAME must be a plain *.zip filename with no slashes or dot-dot segments.'
    }
    if ($version -notmatch '^[A-Za-z0-9._-]+$') { throw 'Version must be "latest" or a plain release tag.' }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Ensure-Node

    $stageRoot = Join-Path ([IO.Path]::GetTempPath()) ('zwa-stage-' + [guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($stageRoot) | Out-Null
    $zipPath = Join-Path $stageRoot 'release.zip'

    $headers = @{ 'Accept' = 'application/vnd.github+json'; 'User-Agent' = 'zwa-installer' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $($env:GITHUB_TOKEN)" }
    $apiPath = if ($version -eq 'latest') { 'latest' } else { "tags/$version" }
    $apiUrl = "https://api.github.com/repos/$repo/releases/$apiPath"
    $metadata = Get-ReleaseMetadata -ApiUrl $apiUrl -Headers $headers
    $asset = @($metadata.assets | Where-Object { $_.name -ceq $assetName }) | Select-Object -First 1
    if (-not $asset -or -not $asset.browser_download_url) {
        throw "Release has no asset named $assetName; publish it with node scripts/package-deploy.mjs."
    }
    $assetUri = [Uri]$asset.browser_download_url
    if ($assetUri.Scheme -ne 'https' -or $assetUri.Query -or $assetUri.UserInfo -or
        -not ($assetUri.Host -eq 'github.com' -or $assetUri.Host.EndsWith('.githubusercontent.com'))) {
        throw 'Release asset URL failed the HTTPS/host/token-free check.'
    }
    Invoke-WebRequest -Uri $assetUri.AbsoluteUri -Headers $headers -OutFile $zipPath -UseBasicParsing -TimeoutSec 60

    Test-ZipArchive -ZipPath $zipPath -Stage $stageRoot
    Promote-Bundle -Stage $stageRoot

    Push-Location -LiteralPath $installDir
    try {
        & npm ci --omit=dev --engine-strict=false
        if ($LASTEXITCODE -ne 0) { throw 'npm ci failed; see the npm output above (no secrets are printed by this installer).' }
        $envPath = Join-Path $installDir '.env'
        if (-not (Test-Path -LiteralPath $envPath)) {
            & npm run env:init
            if ($LASTEXITCODE -ne 0) { throw 'npm run env:init failed; .env was not created.' }
        }
        try {
            & icacls $envPath /inheritance:r /grant:r "$($env:USERNAME):(F)" | Out-Null
            if ($LASTEXITCODE -ne 0) { Write-Output 'Could not restrict .env automatically; restrict it manually.' }
        } catch {
            Write-Output 'Could not restrict .env automatically; restrict it manually.'
        }
        $portJson = (& node scripts/installer-port.mjs --env .env --json) -join "`n"
    } finally {
        Pop-Location
    }
    $port = [int](($portJson | ConvertFrom-Json).port)
    if ($port -lt 1 -or $port -gt 65535) { throw 'Port resolution failed; check .env PORT.' }

    $launcher = Join-Path $installDir 'scripts\launcher.ps1'
    $logFile = Join-Path $installDir 'zwa-server.log'
    $pidFile = Join-Path $installDir 'zwa-server.pid'
    $desktop = [Environment]::GetFolderPath([Environment+SpecialFolder]::Desktop)
    if ([string]::IsNullOrWhiteSpace($desktop)) { throw 'Could not resolve the Desktop folder; create the Zalo Web Access launcher manually.' }
    $shortcutPath = Join-Path $desktop 'Zalo Web Access.cmd'
    $shortcutContent = '@echo off' + "`r`n" + 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\zwa\scripts\launcher.ps1"' + "`r`n"
    [IO.File]::WriteAllText($shortcutPath, $shortcutContent, [Text.Encoding]::ASCII)
    $oldShortcut = Join-Path $desktop 'ZWA.cmd'
    if (Test-Path -LiteralPath $oldShortcut) { Remove-Item -LiteralPath $oldShortcut -Force -ErrorAction SilentlyContinue }

    $serverState = 'started'
    if (Test-Path -LiteralPath $pidFile) {
        $pidText = (Get-Content -LiteralPath $pidFile -Raw).Trim()
        $pidValue = 0
        if ([int]::TryParse($pidText, [ref]$pidValue)) {
            try {
                [void](Get-Process -Id $pidValue -ErrorAction Stop)
                $serverState = 'restarted'
                Stop-Process -Id $pidValue -ErrorAction SilentlyContinue
                $deadline = (Get-Date).AddSeconds(10)
                while ((Get-Date) -lt $deadline) {
                    try { [void](Get-Process -Id $pidValue -ErrorAction Stop); Start-Sleep -Milliseconds 500 } catch { break }
                }
                try { Stop-Process -Id $pidValue -Force -ErrorAction SilentlyContinue } catch {}
                Start-Sleep -Milliseconds 500
            } catch {
                # Stale PID; launcher will start a fresh server.
            }
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    }

    Push-Location -LiteralPath $installDir
    try {
        $launcherOutput = (& "$launcher" --ensure-running 2>$null) -join "`n"
    } finally {
        Pop-Location
    }
    $appUrl = $null
    foreach ($line in ($launcherOutput -split "`r?`n")) {
        if ($line -match '^URL=(.+)$') { $appUrl = $Matches[1]; break }
    }
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($appUrl)) {
        throw "ZWA server did not start or become healthy; see $logFile"
    }

    Write-Output "ZWA installed/updated in: $installDir"
    Write-Output "Version: $version"
    Write-Output "Port: $port"
    Write-Output "Server: $serverState and healthy at $appUrl"
    Write-Output "URL: $appUrl"
    Write-Output "Desktop launcher: $shortcutPath"
} finally {
    if ($stageRoot -and (Test-Path -LiteralPath $stageRoot)) { Remove-Item -LiteralPath $stageRoot -Recurse -Force }
}
