import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';

import 'releases.dart';

/// Normalizes and compares two Windows directory paths case-insensitively,
/// ignoring trailing slashes.
bool isSameWindowsInstallDir(String? registered, String executableDir) {
  if (registered == null || registered.trim().isEmpty) return false;
  if (executableDir.trim().isEmpty) return false;
  String norm(String value) {
    var normalized = p.windows.normalize(value.trim()).toLowerCase();
    while (normalized.length > 3 && normalized.endsWith(r'\')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  return norm(registered) == norm(executableDir);
}

/// Resolves the directory where `app_update_state.json` is persisted,
/// matching Repultion's `AgyClient` config directory layout.
Directory resolveDefaultAppUpdateDataDir({
  String? dataDirOverride,
  String? operatingSystem,
  Map<String, String>? environment,
}) {
  final override = dataDirOverride?.trim() ?? '';
  if (override.isNotEmpty) return Directory(override);

  final os = operatingSystem ?? Platform.operatingSystem;
  final env = environment ?? Platform.environment;
  final home = env[os == 'windows' ? 'USERPROFILE' : 'HOME'] ?? '';
  final roaming = env['APPDATA'] ?? '';
  final xdg = env['XDG_CONFIG_HOME'] ?? '';

  final pathStr = switch (os) {
    'windows' when roaming.isNotEmpty => p.windows.join(
      roaming,
      'gitveu',
      'AgyClient',
      'config',
    ),
    'macos' when home.isNotEmpty => p.posix.join(
      home,
      'Library',
      'Application Support',
      'dev.gitveu.AgyClient',
    ),
    'linux' when home.isNotEmpty => p.posix.join(
      xdg.isNotEmpty && p.posix.isAbsolute(xdg)
          ? xdg
          : p.posix.join(home, '.config'),
      'agyclient',
    ),
    _ => p.join(home.isNotEmpty ? home : Directory.systemTemp.path, '.agy_client'),
  };
  return Directory(pathStr);
}

/// Finds the extracted bundle directory containing [executableName], handling
/// both flat archives (binary at root) and single-folder archives.
String? findExtractedPayloadRoot(Directory root, String executableName) {
  final direct = File(p.join(root.path, executableName));
  if (direct.existsSync()) return root.path;

  final subdirs = root
      .listSync(followLinks: false)
      .whereType<Directory>()
      .where((d) => !p.basename(d.path).startsWith('.'))
      .toList();
  for (final dir in subdirs) {
    if (File(p.join(dir.path, executableName)).existsSync()) {
      return dir.path;
    }
  }
  return null;
}

typedef ProcessRunnerFn = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Encoding? stdoutEncoding,
});

typedef ProcessStarterFn = Future<Process> Function(
  String executable,
  List<String> arguments, {
  ProcessStartMode mode,
});

const List<String> _kWindowsUninstallKeys = [
  r'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\'
      '${kRepultionInnoAppId}_is1',
  r'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\'
      '${kRepultionInnoAppId}_is1',
  r'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\'
      '${kRepultionInnoAppId}_is1',
];

/// Classifies a Windows installation as Inno Setup installed or portable ZIP.
Future<AppInstallKind> detectWindowsInstallKind({
  String? executablePath,
  Future<bool> Function(String path)? fileExists,
  Future<List<String>> Function()? lookupRegisteredLocations,
}) async {
  final exe = executablePath ?? Platform.resolvedExecutable;
  final dir = p.windows.dirname(exe);
  final checkFile =
      fileExists ?? (String path) => File(path).exists();

  if (await checkFile(p.windows.join(dir, 'unins000.exe'))) {
    return AppInstallKind.windowsInstaller;
  }

  final locations = await (lookupRegisteredLocations ??
      _queryWindowsInnoInstallLocations)();
  for (final location in locations) {
    if (isSameWindowsInstallDir(location, dir)) {
      return AppInstallKind.windowsInstaller;
    }
  }
  return AppInstallKind.windowsPortable;
}

Future<List<String>> _queryWindowsInnoInstallLocations({
  ProcessRunnerFn runProcess = Process.run,
}) async {
  final keyLiterals = _kWindowsUninstallKeys.map((k) => "'$k'").join(', ');
  final cmd =
      '[Console]::OutputEncoding = [Text.Encoding]::UTF8; '
      "foreach (\$k in @($keyLiterals)) { "
      'try { '
      '\$loc = (Get-ItemProperty -LiteralPath \$k -ErrorAction Stop).InstallLocation; '
      'if (\$loc) { Write-Output \$loc } '
      '} catch {} '
      '}';
  try {
    final result = await runProcess(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', cmd],
      stdoutEncoding: utf8,
    );
    if (result.exitCode != 0) return const [];
    return const LineSplitter()
        .convert('${result.stdout}')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_REG', e, st, 'DEBUG');
    return const [];
  }
}

/// Classifies a Linux installation to pick the matching update mechanism.
Future<AppInstallKind> detectLinuxInstallKind({
  String? appImageEnv,
  String? executablePath,
  Future<bool> Function(String path)? fileExists,
  Future<bool> Function(String tool, List<String> args)? ownsPackage,
  Future<bool> Function(String dir)? isWritableDir,
}) async {
  final exe = executablePath ?? Platform.resolvedExecutable;
  final checkFile = fileExists ?? (String path) => File(path).exists();
  final appImage = (appImageEnv ?? Platform.environment['APPIMAGE'] ?? '').trim();
  if (appImage.isNotEmpty && await checkFile(appImage)) {
    return AppInstallKind.linuxAppImage;
  }

  final checkOwner = ownsPackage ?? _defaultLinuxPackageOwner;
  if (await checkOwner('dpkg-query', ['-S', exe])) {
    return AppInstallKind.linuxDeb;
  }
  if (await checkOwner('rpm', ['-qf', exe])) {
    return AppInstallKind.linuxRpm;
  }
  if (await checkOwner('pacman', ['-Qo', exe])) {
    return AppInstallKind.linuxPacman;
  }

  if (exe.startsWith('/nix/store/')) {
    return AppInstallKind.linuxReadOnly;
  }

  final checkWritable = isWritableDir ?? probeWritableDir;
  final dir = p.posix.dirname(exe);
  return await checkWritable(dir)
      ? AppInstallKind.linuxPortable
      : AppInstallKind.linuxReadOnly;
}

Future<bool> _defaultLinuxPackageOwner(String tool, List<String> args) async {
  try {
    final result = await Process.run(tool, args);
    return result.exitCode == 0;
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_PKG', e, st, 'DEBUG');
    return false;
  }
}

Future<bool> probeWritableDir(String dirPath) async {
  final probe = File(p.join(dirPath, '.repultion_ota_probe_$pid'));
  try {
    await probe.writeAsString('', flush: true);
    await probe.delete();
    return true;
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_PROBE', e, st, 'DEBUG');
    return false;
  }
}

/// Builds the PowerShell helper script that waits for Repultion to exit,
/// runs the Inno Setup installer silently, relaunches Repultion, and cleans up.
String buildWindowsSetupUpdaterScript() => r'''
param(
  [Parameter(Mandatory = $true)][string]$InstallerPath,
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$AppExecutable,
  [Parameter(Mandatory = $true)][int]$ParentPid,
  [Parameter(Mandatory = $true)][string]$CleanupDir
)

$ErrorActionPreference = 'Continue'
$logFile = Join-Path $env:TEMP 'repultion_ota_update.log'
function Write-Log([string]$msg) {
  try { "$(Get-Date -Format o) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8 } catch {}
}

Write-Log "Begin Windows setup update: installer=$InstallerPath dir=$InstallDir pid=$ParentPid"

for ($tick = 0; $tick -lt 120; $tick++) {
  if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Seconds 1
}
Start-Sleep -Seconds 1

# Close any additional Repultion windows strictly inside this install folder.
$installPrefix = $InstallDir.TrimEnd('\', '/') + '\'
Get-Process -Name 'repultion' -ErrorAction SilentlyContinue | Where-Object {
  try {
    $_.Path -and $_.Path.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase)
  } catch { $false }
} | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 500

$innoLog = Join-Path $env:TEMP 'repultion_setup_install.log'
$exitCode = -1
try {
  $proc = Start-Process -FilePath $InstallerPath -PassThru -Wait -ArgumentList @(
    '/SP-', '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$innoLog`""
  )
  $exitCode = $proc.ExitCode
} catch {
  Write-Log "Installer invocation failed: $_"
}
Write-Log "Installer exit code: $exitCode"

try {
  Start-Process -FilePath $AppExecutable -WorkingDirectory $InstallDir
  Write-Log "Relaunched $AppExecutable"
} catch {
  Write-Log "Relaunch failed: $_"
}

Remove-Item -LiteralPath $InstallerPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $CleanupDir -Recurse -Force -ErrorAction SilentlyContinue
''';

/// Builds a parameterized PowerShell script that extracts a Windows ZIP archive
/// without shell string interpolation.
String buildWindowsExtractZipScript() => r'''
param(
  [Parameter(Mandatory = $true)][string]$ZipPath,
  [Parameter(Mandatory = $true)][string]$DestinationPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Expand-Archive -LiteralPath $ZipPath -DestinationPath $DestinationPath -Force
''';

/// Builds the PowerShell helper script that replaces a portable Windows bundle
/// after the running app exits, verifies key binaries, and relaunches.
String buildWindowsPortableUpdaterScript() => r'''
param(
  [Parameter(Mandatory = $true)][string]$StagedDir,
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$AppExecutable,
  [Parameter(Mandatory = $true)][int]$ParentPid,
  [Parameter(Mandatory = $true)][string]$WorkDir
)

$ErrorActionPreference = 'Continue'
$logFile = Join-Path $env:TEMP 'repultion_ota_update.log'
function Write-Log([string]$msg) {
  try { "$(Get-Date -Format o) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8 } catch {}
}

function Format-CliArg([string]$raw) {
  '"' + (($raw -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Trim-TrailingSep([string]$pathVal) {
  if ($pathVal.Length -gt 3) { return $pathVal.TrimEnd('\', '/') }
  return $pathVal
}

Write-Log "Begin Windows portable update: staged=$StagedDir dir=$InstallDir pid=$ParentPid"

for ($tick = 0; $tick -lt 120; $tick++) {
  if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Seconds 1
}
Start-Sleep -Seconds 2

$installPrefix = $InstallDir.TrimEnd('\', '/') + '\'
foreach ($procName in @('repultion', 'language_server')) {
  Get-Process -Name $procName -ErrorAction SilentlyContinue | Where-Object {
    try {
      $_.Path -and $_.Path.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase)
    } catch { $false }
  } | Stop-Process -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Seconds 1

$canWrite = $false
try {
  $probePath = Join-Path $InstallDir ('.repultion_ota_' + [System.Guid]::NewGuid().ToString('N'))
  [System.IO.File]::WriteAllText($probePath, 'ok')
  Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
  $canWrite = $true
} catch {
  $canWrite = $false
}

$elevated = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator
)

$skipCopy = $false
if (-not $canWrite -and -not $elevated) {
  Write-Log "Install directory is not writable; requesting UAC elevation."
  try {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
      '-File', (Format-CliArg $PSCommandPath),
      '-StagedDir', (Format-CliArg $StagedDir),
      '-InstallDir', (Format-CliArg $InstallDir),
      '-AppExecutable', (Format-CliArg $AppExecutable),
      '-ParentPid', "$ParentPid",
      '-WorkDir', (Format-CliArg $WorkDir)
    )
    exit 0
  } catch {
    Write-Log "Elevation cancelled or failed: $_"
    $skipCopy = $true
  }
}

$roboSrc = Trim-TrailingSep $StagedDir
$roboDst = Trim-TrailingSep $InstallDir
$criticalRelative = @('repultion.exe', 'agy_core.dll', 'data\app.so')
$success = $false
if (-not $skipCopy) {
  for ($tryNum = 1; $tryNum -le 8; $tryNum++) {
    $null = & robocopy $roboSrc $roboDst /E /IS /IT /IM /R:5 /W:3 /NFL /NDL /NJH /NJS /NP 2>&1
    $rc = $LASTEXITCODE
    Write-Log "robocopy pass $tryNum exited with $rc"

    $verified = $true
    foreach ($rel in $criticalRelative) {
      $srcPath = Join-Path $StagedDir $rel
      if (-not (Test-Path -LiteralPath $srcPath)) { continue }
      $dstPath = Join-Path $InstallDir $rel
      $matched = $false
      if (Test-Path -LiteralPath $dstPath) {
        $hSrc = (Get-FileHash -LiteralPath $srcPath -Algorithm SHA256).Hash
        $hDst = (Get-FileHash -LiteralPath $dstPath -Algorithm SHA256).Hash
        $matched = ($hSrc -eq $hDst)
      }
      if (-not $matched) {
        Write-Log "Retrying direct copy for $rel"
        try {
          $parentDir = Split-Path -Parent $dstPath
          if (-not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
          }
          Copy-Item -LiteralPath $srcPath -Destination $dstPath -Force
          $hSrc2 = (Get-FileHash -LiteralPath $srcPath -Algorithm SHA256).Hash
          $hDst2 = (Get-FileHash -LiteralPath $dstPath -Algorithm SHA256).Hash
          $matched = ($hSrc2 -eq $hDst2)
        } catch {
          Write-Log "Direct copy failed for ${rel}: $_"
          $matched = $false
        }
      }
      if (-not $matched) { $verified = $false }
    }

    if ($rc -lt 8 -and $verified) {
      $success = $true
      break
    }
    Start-Sleep -Seconds 2
  }
}

if (-not $success) {
  Write-Log "Portable copy skipped or did not verify; relaunching existing installation."
}

try {
  Start-Process -FilePath $AppExecutable -WorkingDirectory $InstallDir
  Write-Log "Relaunched $AppExecutable"
} catch {
  Write-Log "Relaunch failed: $_"
}

Start-Sleep -Seconds 2
Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
''';

const String _kPosixWaitPreamble = r'''
#!/bin/sh
SCRIPT_SELF="$0"
trap 'rm -f "$SCRIPT_SELF" 2>/dev/null; rmdir "$(dirname "$SCRIPT_SELF")" 2>/dev/null' EXIT
PARENT_PID="$1"
shift
LOG_FILE="${TMPDIR:-/tmp}/repultion_ota_update.log"
log_msg() {
  printf '%s %s\n' "$(date -Is 2>/dev/null || echo now)" "$1" >>"$LOG_FILE" 2>/dev/null || true
}
relaunch_detached() {
  if command -v setsid >/dev/null 2>&1; then
    setsid "$1" >/dev/null 2>&1 < /dev/null &
  else
    nohup "$1" >/dev/null 2>&1 < /dev/null &
  fi
}
elapsed=0
while [ "$elapsed" -lt 120 ]; do
  kill -0 "$PARENT_PID" 2>/dev/null || break
  sleep 1
  elapsed=$((elapsed + 1))
done
sleep 1
''';

/// Builds the POSIX shell script for replacing a portable Linux bundle.
String buildLinuxPortableUpdaterScript() =>
    '$_kPosixWaitPreamble'
    r'''
SRC_DIR="$1"
DST_DIR="$2"
APP_EXE="$3"
STAGING_DIR="$4"
DOWNLOAD_DIR="$5"
log_msg "Applying Linux portable update: $SRC_DIR -> $DST_DIR"
if cp -a --remove-destination "$SRC_DIR/." "$DST_DIR/" 2>>"$LOG_FILE"; then
  log_msg "Bundle replaced successfully"
else
  log_msg "Bundle copy failed"
fi
rm -rf "$STAGING_DIR" "$DOWNLOAD_DIR" 2>/dev/null || true
relaunch_detached "$APP_EXE"
''';

/// Builds the POSIX shell script for replacing an AppImage in place.
String buildLinuxAppImageUpdaterScript() =>
    '$_kPosixWaitPreamble'
    r'''
NEW_IMAGE="$1"
TARGET_IMAGE="$2"
DOWNLOAD_DIR="$3"
log_msg "Applying Linux AppImage update: $NEW_IMAGE -> $TARGET_IMAGE"
chmod +x "$NEW_IMAGE" 2>/dev/null || true
if ! mv -f "$NEW_IMAGE" "$TARGET_IMAGE" 2>>"$LOG_FILE"; then
  cp -f "$NEW_IMAGE" "$TARGET_IMAGE" 2>>"$LOG_FILE" || log_msg "AppImage replace failed"
  rm -f "$NEW_IMAGE" 2>/dev/null || true
fi
rm -rf "$DOWNLOAD_DIR" 2>/dev/null || true
chmod +x "$TARGET_IMAGE" 2>/dev/null || true
relaunch_detached "$TARGET_IMAGE"
''';

/// Builds the POSIX shell script that relaunches Repultion after package upgrade.
String buildLinuxRelaunchScript() =>
    '$_kPosixWaitPreamble'
    r'''
APP_EXE="$1"
log_msg "Relaunching after package update: $APP_EXE"
relaunch_detached "$APP_EXE"
''';
