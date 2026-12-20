<#
.SYNOPSIS
  Build Repultion-windows-x64-setup.exe from a Windows Flutter release bundle.

.DESCRIPTION
  Locates ISCC.exe, verifies the required Windows release binaries exist in
  -BuildDir, compiles windows/installer/repultion.iss, and verifies that the
  resulting setup executable is created and non-empty.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidateNotNullOrEmpty()]
  [string]$AppVersion,

  [string]$BuildDir = 'build/windows/x64/runner/Release',

  [string]$OutputDir = 'dist',

  [string]$IsccPath
)

$ErrorActionPreference = 'Stop'

$normalizedVersion = $AppVersion.Trim().TrimStart('v', 'V')
if ([string]::IsNullOrWhiteSpace($normalizedVersion)) {
  throw 'AppVersion must not be empty.'
}

$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$issScript = Join-Path $repoRoot 'windows\installer\repultion.iss'
if (-not (Test-Path -LiteralPath $issScript -PathType Leaf)) {
  throw "Inno Setup script not found: $issScript"
}

if (-not (Test-Path -LiteralPath $BuildDir -PathType Container)) {
  throw "Build directory not found: $BuildDir"
}

# ISCC resolves relative paths against the .iss folder rather than CWD.
$resolvedBuildDir = (Resolve-Path -LiteralPath $BuildDir).Path
if ($resolvedBuildDir.Length -gt 3) {
  $resolvedBuildDir = $resolvedBuildDir.TrimEnd('\', '/')
}

$requiredFiles = @('repultion.exe', 'agy_core.dll', 'flutter_windows.dll')
foreach ($file in $requiredFiles) {
  $filePath = Join-Path $resolvedBuildDir $file
  if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
    throw "Required file '$file' not found in build directory: $resolvedBuildDir"
  }
}

$resolvedOutputDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDir)
if ($resolvedOutputDir.Length -gt 3) {
  $resolvedOutputDir = $resolvedOutputDir.TrimEnd('\', '/')
}
New-Item -ItemType Directory -Force -Path $resolvedOutputDir | Out-Null

function Resolve-IsccPath([string]$ExplicitPath) {
  if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
    if (-not (Test-Path -LiteralPath $ExplicitPath -PathType Leaf)) {
      throw "Specified ISCC.exe not found: $ExplicitPath"
    }
    return (Resolve-Path -LiteralPath $ExplicitPath).Path
  }

  $cmd = Get-Command -Name 'ISCC.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) {
    return $cmd.Source
  }

  $candidates = New-Object System.Collections.Generic.List[string]
  foreach ($major in @('7', '6')) {
    if ($env:ProgramFiles) {
      $candidates.Add((Join-Path $env:ProgramFiles "Inno Setup $major\ISCC.exe"))
    }
    if (${env:ProgramFiles(x86)}) {
      $candidates.Add((Join-Path ${env:ProgramFiles(x86)} "Inno Setup $major\ISCC.exe"))
    }
    if ($env:LOCALAPPDATA) {
      $candidates.Add((Join-Path $env:LOCALAPPDATA "Programs\Inno Setup $major\ISCC.exe"))
    }
  }

  foreach ($candidate in $candidates) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
      return $candidate
    }
  }

  throw 'ISCC.exe not found. Install Inno Setup 7.1.1, add ISCC.exe to PATH, or pass -IsccPath.'
}

$iscc = Resolve-IsccPath -ExplicitPath $IsccPath
$setupPath = Join-Path $resolvedOutputDir 'Repultion-windows-x64-setup.exe'
if (Test-Path -LiteralPath $setupPath -PathType Leaf) {
  Remove-Item -LiteralPath $setupPath -Force
}

$isccArgs = @(
  '/Q',
  "/DAppVersion=$normalizedVersion",
  "/DBuildDir=$resolvedBuildDir",
  "/DOutputDir=$resolvedOutputDir",
  $issScript
)

# Capture output without Windows PowerShell 5.1 turning stderr into a terminating error.
$previousErrorAction = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
  $output = & $iscc @isccArgs 2>&1
  $exitCode = $LASTEXITCODE
} finally {
  $ErrorActionPreference = $previousErrorAction
}

if ($exitCode -ne 0) {
  foreach ($line in $output) {
    if ($line -is [System.Management.Automation.ErrorRecord]) {
      Write-Host $line.Exception.Message
    } else {
      Write-Host "$line"
    }
  }
  throw "ISCC.exe failed with exit code $exitCode"
}

if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
  throw "Expected installer was not created: $setupPath"
}

$setupItem = Get-Item -LiteralPath $setupPath
if ($setupItem.Length -le 0) {
  throw "Created installer is empty: $setupPath"
}

$sizeMb = [math]::Round($setupItem.Length / 1MB, 2)
Write-Host "Built $($setupItem.Name) ($sizeMb MB) at $setupPath"
