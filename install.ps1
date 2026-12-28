<#
.SYNOPSIS
    Wyden Launcher Windows x64 Bootstrapper.
    Resolves the latest release from wydenmc.net with automatic fallback to GitHub Releases (DenWY1/wyden-launcher),
    checks required runtimes (VC++ Redistributable x64, and .NET 10 Desktop Runtime x64 when needed),
    downloads Wyden Launcher, verifies SHA-256, and creates Start Menu / Desktop shortcuts.

.NOTES
    Intended to be hosted at https://wydenmc.net/install.ps1 (with GitHub Pages redirect from wydenmc.github.io).
    Works via: irm https://wydenmc.net/install.ps1 | iex
#>
[CmdletBinding()]
param(
    [string]$ManifestUrl = 'https://wydenmc.net/releases/latest.json',
    [string]$GitHubRepo = 'DenWY1/wyden-launcher',
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'Programs\Wyden'),
    [switch]$NoDesktopShortcut,
    [switch]$LaunchAfterInstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
    # PowerShell 7+ negotiates TLS automatically
}

$script:UserAgent = 'WydenLauncher-Bootstrapper/0.2.0'

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-DotNet10DesktopInstalled {
    $candidates = @(
        (Join-Path $env:ProgramFiles 'dotnet\shared\Microsoft.WindowsDesktop.App'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet\shared\Microsoft.WindowsDesktop.App'),
        (Join-Path $env:USERPROFILE '.dotnet\shared\Microsoft.WindowsDesktop.App')
    )
    if (-not [string]::IsNullOrWhiteSpace($env:DOTNET_ROOT)) {
        $candidates += (Join-Path $env:DOTNET_ROOT 'shared\Microsoft.WindowsDesktop.App')
    }
    foreach ($dir in $candidates) {
        if (Test-Path $dir) {
            $match = Get-ChildItem -Path $dir -Directory -Filter '10.0.*' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $match) { return $true }
        }
    }
    return $false
}

function Test-VcRedistX64Installed {
    $keyPath = 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64'
    if (Test-Path $keyPath) {
        $val = (Get-ItemProperty -Path $keyPath -Name Installed -ErrorAction SilentlyContinue).Installed
        return ($val -eq 1)
    }
    return $false
}

function Install-DotNet10DesktopUserScope {
    Write-Host '[Wyden] Downloading .NET 10 Desktop Runtime (x64)...' -ForegroundColor Cyan
    $tempScript = Join-Path $env:TEMP 'wyden-dotnet-install.ps1'
    $dotnetDir = Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet'
    Invoke-WebRequest -Uri 'https://dot.net/v1/dotnet-install.ps1' -OutFile $tempScript -UseBasicParsing
    & $tempScript -Channel '10.0' -Runtime 'windowsdesktop' -Architecture 'x64' -InstallDir $dotnetDir -NoPath
    Remove-Item $tempScript -Force -ErrorAction SilentlyContinue

    $currentUserRoot = [Environment]::GetEnvironmentVariable('DOTNET_ROOT', 'User')
    if ([string]::IsNullOrWhiteSpace($currentUserRoot)) {
        [Environment]::SetEnvironmentVariable('DOTNET_ROOT', $dotnetDir, 'User')
    }
    Write-Host "[Wyden] .NET 10 Desktop Runtime installed to $dotnetDir" -ForegroundColor Green
}

function Install-VcRedistIfMissing {
    if (Test-VcRedistX64Installed) {
        Write-Host '[Wyden] Microsoft Visual C++ Redistributable (x64): OK' -ForegroundColor DarkGray
        return
    }

    Write-Host '[Wyden] Downloading Visual C++ Redistributable (x64)...' -ForegroundColor Cyan
    $vcExe = Join-Path $env:TEMP 'wyden-vc_redist.x64.exe'
    Invoke-WebRequest -Uri 'https://aka.ms/vs/17/release/vc_redist.x64.exe' -OutFile $vcExe -UseBasicParsing
    try {
        if (Test-IsAdministrator) {
            $proc = Start-Process -FilePath $vcExe -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
        } else {
            Write-Host '[Wyden] Requesting administrator permission (UAC) for Visual C++ Redistributable...' -ForegroundColor Yellow
            $proc = Start-Process -FilePath $vcExe -ArgumentList '/install', '/passive', '/norestart' -Verb RunAs -Wait -PassThru
        }
        if ($proc.ExitCode -notin @(0, 1638, 3010)) {
            throw "Visual C++ Redistributable installer failed with exit code $($proc.ExitCode)."
        }
    } finally {
        Remove-Item $vcExe -Force -ErrorAction SilentlyContinue
    }
    Write-Host '[Wyden] Visual C++ Redistributable (x64) installed.' -ForegroundColor Green
}

function Resolve-WydenRelease {
    param(
        [string]$PrimaryManifestUrl,
        [string]$Repo
    )

    $headers = @{ 'User-Agent' = $script:UserAgent; 'Accept' = 'application/vnd.github+json' }

    # 1. Try primary manifest (wydenmc.net) first when live
    if (-not [string]::IsNullOrWhiteSpace($PrimaryManifestUrl)) {
        try {
            Write-Host "[Wyden] Checking release manifest at $PrimaryManifestUrl ..." -ForegroundColor Cyan
            $manifest = Invoke-RestMethod -Uri $PrimaryManifestUrl -Headers $headers -TimeoutSec 5 -UseBasicParsing
            if ($null -ne $manifest -and -not [string]::IsNullOrWhiteSpace($manifest.downloadUrl)) {
                $head = Invoke-WebRequest -Uri $manifest.downloadUrl -Method Head -Headers $headers -TimeoutSec 5 -UseBasicParsing
                if ($head.StatusCode -ge 200 -and $head.StatusCode -lt 400) {
                    $runtimeVal = if ($manifest.PSObject.Properties.Name -contains 'runtime') { [string]$manifest.runtime } else { 'self-contained' }
                    $shaVal = if ($manifest.PSObject.Properties.Name -contains 'sha256') { [string]$manifest.sha256 } else { '' }
                    return [pscustomobject]@{
                        Version     = if ($manifest.version) { [string]$manifest.version } else { 'latest' }
                        DownloadUrl = [string]$manifest.downloadUrl
                        Sha256      = $shaVal
                        Runtime     = $runtimeVal
                        Source      = $PrimaryManifestUrl
                    }
                }
            }
        } catch {
            Write-Host '[Wyden] Primary release host unavailable, switching to GitHub Releases...' -ForegroundColor DarkGray
        }
    }

    # 2. Automatic fallback to GitHub Releases API (supports both stable and beta pre-releases)
    $apiUrl = "https://api.github.com/repos/$Repo/releases?per_page=10"
    Write-Host "[Wyden] Checking GitHub Releases ($Repo)..." -ForegroundColor Cyan
    $releases = @(Invoke-RestMethod -Uri $apiUrl -Headers $headers -TimeoutSec 15 -UseBasicParsing)

    foreach ($rel in $releases) {
        if ($rel.draft) { continue }
        $assets = @($rel.assets)
        $zipAsset = $assets | Where-Object { $_.name -like 'Wyden-*-win-x64.zip' } | Select-Object -First 1
        if ($null -eq $zipAsset) { continue }

        $ver = ([string]$rel.tag_name).TrimStart('v')
        $sha = ''
        $runtimeVal = 'self-contained'

        $sumsAsset = $assets | Where-Object { $_.name -eq 'SHA256SUMS.txt' } | Select-Object -First 1
        if ($null -ne $sumsAsset) {
            try {
                $sumsText = (Invoke-WebRequest -Uri $sumsAsset.browser_download_url -Headers $headers -TimeoutSec 10 -UseBasicParsing).Content
                foreach ($line in ($sumsText -split "`r?`n")) {
                    if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') {
                        if ($Matches[2].Trim() -ieq $zipAsset.name) {
                            $sha = $Matches[1].ToLowerInvariant()
                            break
                        }
                    }
                }
            } catch {
                # Fall back to latest.json asset below
            }
        }

        $jsonAsset = $assets | Where-Object { $_.name -eq 'latest.json' } | Select-Object -First 1
        if ($null -ne $jsonAsset) {
            try {
                $meta = Invoke-RestMethod -Uri $jsonAsset.browser_download_url -Headers $headers -TimeoutSec 10 -UseBasicParsing
                if ($meta.PSObject.Properties.Name -contains 'runtime' -and -not [string]::IsNullOrWhiteSpace($meta.runtime)) {
                    $runtimeVal = [string]$meta.runtime
                }
                if ([string]::IsNullOrWhiteSpace($sha) -and ($meta.PSObject.Properties.Name -contains 'sha256')) {
                    $sha = [string]$meta.sha256
                }
            } catch {
                # Optional metadata asset
            }
        }

        return [pscustomobject]@{
            Version     = $ver
            DownloadUrl = [string]$zipAsset.browser_download_url
            Sha256      = $sha
            Runtime     = $runtimeVal
            Source      = "GitHub Releases ($Repo)"
        }
    }

    throw "Could not find a downloadable Windows x64 release in $Repo."
}

function New-WydenShortcut {
    param(
        [string]$ShortcutPath,
        [string]$TargetExe,
        [string]$WorkingDir
    )
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($ShortcutPath)
    $sc.TargetPath = $TargetExe
    $sc.WorkingDirectory = $WorkingDir
    $sc.IconLocation = "$TargetExe,0"
    $sc.Description = 'Wyden Launcher for Minecraft'
    $sc.Save()
}

Write-Host '=== Wyden Launcher Bootstrapper ===' -ForegroundColor White

# 1. Resolve release metadata (wydenmc.net -> GitHub Releases fallback)
$release = Resolve-WydenRelease -PrimaryManifestUrl $ManifestUrl -Repo $GitHubRepo
$isSelfContained = ($release.Runtime -eq 'self-contained')
Write-Host "[Wyden] Found Wyden Launcher $($release.Version) via $($release.Source)" -ForegroundColor Green

# 2. Verify / install system dependencies
Install-VcRedistIfMissing
if (-not $isSelfContained) {
    if (-not (Test-DotNet10DesktopInstalled)) {
        Install-DotNet10DesktopUserScope
    } else {
        Write-Host '[Wyden] .NET 10 Desktop Runtime (x64): OK' -ForegroundColor DarkGray
    }
} else {
    Write-Host '[Wyden] Self-contained release: external .NET 10 runtime not required.' -ForegroundColor DarkGray
}

# 3. Download portable ZIP archive
$version = $release.Version
$zipPath = Join-Path $env:TEMP "Wyden-$version-win-x64.zip"

Write-Host "[Wyden] Downloading Wyden Launcher $version ..." -ForegroundColor Cyan
Invoke-WebRequest -Uri $release.DownloadUrl -OutFile $zipPath -Headers @{ 'User-Agent' = $script:UserAgent } -UseBasicParsing

# 4. Verify SHA-256 checksum
if (-not [string]::IsNullOrWhiteSpace($release.Sha256)) {
    $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $expectedHash = $release.Sha256.Trim().ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
        throw "SHA-256 verification failed! Expected $expectedHash, got $actualHash."
    }
    Write-Host '[Wyden] SHA-256 integrity check passed.' -ForegroundColor Green
}

# 5. Stop running instance & extract safely
Get-Process -Name 'WyDen' -ErrorAction SilentlyContinue | Stop-Process -Force
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Expand-Archive -LiteralPath $zipPath -DestinationPath $InstallDir -Force
Remove-Item $zipPath -Force -ErrorAction SilentlyContinue

$exePath = Join-Path $InstallDir 'WyDen.exe'
if (-not (Test-Path $exePath)) {
    throw "Installation completed, but $exePath was not found."
}

# 6. Create Start Menu and optional Desktop shortcuts
$startMenuDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Wyden'
New-Item -ItemType Directory -Force -Path $startMenuDir | Out-Null
New-WydenShortcut -ShortcutPath (Join-Path $startMenuDir 'Wyden Launcher.lnk') -TargetExe $exePath -WorkingDir $InstallDir

if (-not $NoDesktopShortcut) {
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    $desktopShortcutPath = Join-Path $desktopDir 'Wyden Launcher.lnk'
    if (-not (Test-Path $desktopShortcutPath)) {
        New-WydenShortcut -ShortcutPath $desktopShortcutPath -TargetExe $exePath -WorkingDir $InstallDir
    }
}

Write-Host "[Wyden] Wyden Launcher $version installed to $InstallDir" -ForegroundColor Green

if ($LaunchAfterInstall) {
    Start-Process -FilePath $exePath -WorkingDirectory $InstallDir
}
