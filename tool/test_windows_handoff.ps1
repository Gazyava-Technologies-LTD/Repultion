Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$installDart = Join-Path $repoRoot 'lib/core/updates/installation.dart'
$source = [System.IO.File]::ReadAllText($installDart, [System.Text.Encoding]::UTF8)

function Extract-RawBlock([string]$text, [string]$pattern, [string]$label) {
  $m = [regex]::Match($text, $pattern, [System.Text.RegularExpressions.RegexOptions]::Singleline)
  if (-not $m.Success) {
    throw "Failed to extract $label from $installDart"
  }
  return $m.Groups[1].Value
}

$helperPattern = @'
const String _kWindowsWriteResultHelper = r'''\r?\n(.*?)\r?\n''';
'@
$helper = Extract-RawBlock $source $helperPattern '_kWindowsWriteResultHelper'

$portablePattern = @'
String buildWindowsPortableUpdaterScript\(\) =>\s*r'''\r?\n(.*?)\r?\n'''\s*'\$_kWindowsWriteResultHelper'\s*r'''\r?\n(.*?)\r?\n''';
'@
$portableBody = [regex]::Match(
  $source,
  $portablePattern,
  [System.Text.RegularExpressions.RegexOptions]::Singleline
)
if (-not $portableBody.Success) {
  throw "Failed to extract buildWindowsPortableUpdaterScript from $installDart"
}
$portableScript = $portableBody.Groups[1].Value + "`r`n" + $helper + "`r`n" + $portableBody.Groups[2].Value

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('repultion_handoff_test_' + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot | Out-Null

try {
  $scriptPath = Join-Path $tempRoot 'apply_portable.ps1'
  [System.IO.File]::WriteAllText($scriptPath, $portableScript, [System.Text.UTF8Encoding]::new($true))

  $sysRoot = [System.Environment]::GetEnvironmentVariable('SystemRoot')
  $psExe = if ([string]::IsNullOrWhiteSpace($sysRoot)) {
    'pwsh'
  } else {
    Join-Path $sysRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  }
  if (-not (Test-Path -LiteralPath $psExe -PathType Leaf)) {
    $psExe = 'pwsh'
  }

  # Helper to populate a fake Repultion bundle directory.
  function New-FakeBundle([string]$dir, [string]$tag, [switch]$includeStale) {
    New-Item -ItemType Directory -Path (Join-Path $dir 'data') -Force | Out-Null
    foreach ($rel in @('repultion.exe', 'flutter_windows.dll', 'agy_core.dll', 'data\app.so')) {
      [System.IO.File]::WriteAllText((Join-Path $dir $rel), "${tag}:$rel")
    }
    if ($includeStale) {
      [System.IO.File]::WriteAllText((Join-Path $dir 'stale.txt'), 'remove-me')
    }
  }

  # 1. Happy path (-ElevatedCopyOnly skips parent wait, kill, and relaunch).
  $installDir = Join-Path $tempRoot 'app'
  $stagedDir = Join-Path $tempRoot 'staged'
  $workDir = Join-Path $tempRoot 'work_ok'
  $resultFile = Join-Path $tempRoot 'result_ok.json'
  New-Item -ItemType Directory -Path $workDir | Out-Null
  New-FakeBundle -dir $installDir -tag 'old' -includeStale
  New-FakeBundle -dir $stagedDir -tag 'new'

  & $psExe -NoProfile -ExecutionPolicy Bypass -File $scriptPath `
    -StagedDir $stagedDir `
    -InstallDir $installDir `
    -AppExecutable (Join-Path $installDir 'repultion.exe') `
    -ParentPid 999999999 `
    -WorkDir $workDir `
    -ResultFile $resultFile `
    -Version '0.9.9-test' `
    -ElevatedCopyOnly
  if ($LASTEXITCODE -ne 0) {
    throw "Happy-path handoff exited with code $LASTEXITCODE"
  }
  foreach ($rel in @('repultion.exe', 'flutter_windows.dll', 'agy_core.dll', 'data\app.so')) {
    $actual = [System.IO.File]::ReadAllText((Join-Path $installDir $rel))
    if ($actual -ne "new:$rel") {
      throw "Expected $rel to be updated, got '$actual'"
    }
  }
  if (Test-Path -LiteralPath (Join-Path $installDir 'stale.txt')) {
    throw 'Expected stale.txt to be removed after atomic swap'
  }
  $leftovers = @(Get-ChildItem -LiteralPath $tempRoot -Directory -Force -Filter '.repultion_ota_*')
  if ($leftovers.Count -ne 0) {
    throw "Expected no leftover OTA directories, found: $($leftovers.Name -join ', ')"
  }
  $okJson = Get-Content -LiteralPath $resultFile -Raw | ConvertFrom-Json
  if (-not $okJson.ok -or $okJson.code -ne 0 -or $okJson.version -ne '0.9.9-test') {
    throw "Unexpected happy-path result JSON: $($okJson | ConvertTo-Json -Compress)"
  }

  # 2. Invalid root InstallDir fails fast without modifying existing bundle.
  $rootResultFile = Join-Path $tempRoot 'result_root.json'
  $driveRoot = [System.IO.Path]::GetPathRoot($tempRoot)
  & $psExe -NoProfile -ExecutionPolicy Bypass -File $scriptPath `
    -StagedDir $stagedDir `
    -InstallDir $driveRoot `
    -AppExecutable (Join-Path $driveRoot 'repultion.exe') `
    -ParentPid 999999999 `
    -WorkDir $workDir `
    -ResultFile $rootResultFile `
    -Version '0.9.9-root' `
    -ElevatedCopyOnly
  if ($LASTEXITCODE -eq 0) {
    throw 'Expected root InstallDir handoff to exit non-zero'
  }
  $rootJson = Get-Content -LiteralPath $rootResultFile -Raw | ConvertFrom-Json
  if ($rootJson.ok -or $rootJson.code -eq 0 -or $rootJson.version -ne '0.9.9-root') {
    throw "Unexpected root-dir result JSON: $($rootJson | ConvertTo-Json -Compress)"
  }

  # 3. Stale started marker is rejected before copying.
  $staleWorkDir = Join-Path $tempRoot 'work_stale'
  New-Item -ItemType Directory -Path $staleWorkDir | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $staleWorkDir 'started'), 'stale')
  $preservedExe = Join-Path $installDir 'repultion.exe'
  [System.IO.File]::WriteAllText($preservedExe, 'stale-marker-preserved')
  & $psExe -NoProfile -ExecutionPolicy Bypass -File $scriptPath `
    -StagedDir $stagedDir `
    -InstallDir $installDir `
    -AppExecutable $preservedExe `
    -ParentPid 999999999 `
    -WorkDir $staleWorkDir
  if ($LASTEXITCODE -ne 1) {
    throw "Expected stale marker check to exit with 1, got $LASTEXITCODE"
  }
  $afterStale = [System.IO.File]::ReadAllText($preservedExe)
  if ($afterStale -ne 'stale-marker-preserved') {
    throw "Expected installDir to remain untouched on stale marker, got '$afterStale'"
  }

  Write-Host 'Windows portable handoff script tests passed.'
} finally {
  if (Test-Path -LiteralPath $tempRoot) {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}
