import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';

import 'handoff.dart' show AppUpdateHandoff;
import 'releases.dart';

/// Normalizes and compares two Windows directory paths case-insensitively,
/// ignoring trailing slashes.
bool isSameWindowsInstallDir(String? registered, String executableDir) {
  if (registered == null || registered.trim().isEmpty) return false;
  if (executableDir.trim().isEmpty) return false;
  String norm(String value) {
    var cleaned = value.trim();
    if (cleaned.length >= 2 &&
        cleaned.startsWith('"') &&
        cleaned.endsWith('"')) {
      cleaned = cleaned.substring(1, cleaned.length - 1).trim();
    }
    if (cleaned.isEmpty) return '';
    if (cleaned.startsWith(r'\\?\')) {
      final rest = cleaned.substring(4);
      if (rest.length >= 4 && rest.substring(0, 4).toUpperCase() == r'UNC\') {
        cleaned = r'\\' + rest.substring(4);
      } else {
        cleaned = rest;
      }
    }
    if (cleaned.isEmpty) return '';
    var normalized = p.windows.normalize(cleaned).toLowerCase();
    while (normalized.length > 3 && normalized.endsWith(r'\')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  final left = norm(registered);
  final right = norm(executableDir);
  if (left.isEmpty || right.isEmpty) return false;
  if (left == right) return true;
  if (Platform.isWindows) {
    try {
      final leftResolved = Directory(left).resolveSymbolicLinksSync();
      final rightResolved = Directory(right).resolveSymbolicLinksSync();
      return norm(leftResolved) == norm(rightResolved);
    } on FileSystemException catch (e) {
      reportCaughtError('APP_UPDATER_RESOLVE_DIR', e, null, 'DEBUG');
    }
  }
  return false;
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
      AppUpdateHandoff.resolveWindowsPowerShellPath(Platform.environment),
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

/// Filename of the structured result written by platform updater scripts.
const String kAppUpdateLastResultFileName = 'last_update_result.json';

/// Parsed outcome written to `<appDataDir>/last_update_result.json`.
class AppUpdateLastResult {
  const AppUpdateLastResult({
    required this.ok,
    required this.code,
    required this.message,
    required this.version,
  });

  final bool ok;
  final int code;
  final String message;
  final String version;

  static AppUpdateLastResult? fromJson(Object? decoded) {
    if (decoded is! Map<String, dynamic>) return null;
    final ok = decoded['ok'];
    if (ok is! bool) return null;
    final rawCode = decoded['code'];
    final code = rawCode is num ? rawCode.toInt() : (ok ? 0 : -1);
    final message = decoded['message']?.toString().trim() ?? '';
    final version = decoded['version']?.toString().trim() ?? '';
    return AppUpdateLastResult(
      ok: ok,
      code: code,
      message: message,
      version: version,
    );
  }
}

/// Resolves the running macOS `.app` bundle path when it is a regular installed
/// bundle that can safely be replaced in place (excludes mounted `/Volumes/`
/// images, Gatekeeper `/AppTranslocation/`, and symlinked bundles).
String? currentMacosAppBundlePath({
  String? executablePath,
  bool Function(String path)? fileExists,
  bool Function(String path)? linkExists,
}) {
  final rawExe = executablePath ?? Platform.resolvedExecutable;
  final exe = p.posix.normalize(rawExe.replaceAll('\\', '/'));
  final macosDir = p.posix.dirname(exe);
  if (p.posix.basename(macosDir) != 'MacOS') return null;
  final contentsDir = p.posix.dirname(macosDir);
  if (p.posix.basename(contentsDir) != 'Contents') return null;
  final appBundle = p.posix.dirname(contentsDir);
  if (!appBundle.toLowerCase().endsWith('.app')) return null;

  if (appBundle.startsWith('/Volumes/') ||
      appBundle.contains('/AppTranslocation/')) {
    return null;
  }
  final checkLink = linkExists ?? (String path) => Link(path).existsSync();
  if (checkLink(appBundle)) return null;
  final checkFile = fileExists ?? (String path) => File(path).existsSync();
  if (!checkFile(p.posix.join(contentsDir, 'Info.plist'))) return null;
  return appBundle;
}

/// Classifies a macOS installation as an in-place updatable `.app` bundle or
/// manual download when running from a read-only/translocated volume.
Future<AppInstallKind> detectMacosInstallKind({
  String? executablePath,
  bool Function(String path)? fileExists,
  bool Function(String path)? linkExists,
  Future<bool> Function(String dir)? isWritableDir,
}) async {
  final bundle = currentMacosAppBundlePath(
    executablePath: executablePath,
    fileExists: fileExists,
    linkExists: linkExists,
  );
  if (bundle == null) return AppInstallKind.unsupported;
  final checkWritable = isWritableDir ?? probeWritableDir;
  final parentDir = p.posix.dirname(bundle);
  final contentsDir = p.posix.join(bundle, 'Contents');
  if (!await checkWritable(parentDir) || !await checkWritable(contentsDir)) {
    return AppInstallKind.unsupported;
  }
  return AppInstallKind.macosBundle;
}

/// Finds the valid `.app` bundle inside a mounted macOS `.dmg` directory.
String? findMacosAppBundleInMount(
  Directory mountDir, {
  String appBundleName = 'Repultion.app',
  String executableName = 'repultion',
}) {
  bool isValid(Directory bundle) {
    if (!bundle.existsSync() || Link(bundle.path).existsSync()) return false;
    final plist = File(p.join(bundle.path, 'Contents', 'Info.plist'));
    if (!plist.existsSync()) return false;
    final macosDir = Directory(p.join(bundle.path, 'Contents', 'MacOS'));
    if (!macosDir.existsSync()) return false;
    if (File(p.join(macosDir.path, executableName)).existsSync()) return true;
    final capitalized = executableName.isEmpty
        ? executableName
        : '${executableName[0].toUpperCase()}${executableName.substring(1)}';
    return File(p.join(macosDir.path, capitalized)).existsSync();
  }

  final preferred = Directory(p.join(mountDir.path, appBundleName));
  if (isValid(preferred)) return preferred.path;

  final candidates = <Directory>[];
  for (final entity in mountDir.listSync(followLinks: false)) {
    if (entity is Directory &&
        entity.path.toLowerCase().endsWith('.app') &&
        !p.basename(entity.path).startsWith('.') &&
        isValid(entity)) {
      candidates.add(entity);
    }
  }
  if (candidates.length == 1) return candidates.single.path;
  return null;
}

/// Classifies a Linux installation to pick the matching update mechanism.
Future<AppInstallKind> detectLinuxInstallKind({
  String? executablePath,
  Map<String, String>? environment,
  Future<bool> Function(String tool, List<String> args)? ownsPackage,
  Future<bool> Function(String dir)? isWritableDir,
  Future<bool> Function(String path)? fileExists,
}) async {
  final env = environment ?? Platform.environment;
  final appImage = env['APPIMAGE']?.trim() ?? '';
  if (appImage.isNotEmpty) {
    final checkFile = fileExists ?? (String path) => File(path).exists();
    final checkWritable = isWritableDir ?? probeWritableDir;
    if (await checkFile(appImage) &&
        await checkWritable(p.posix.dirname(appImage))) {
      return AppInstallKind.linuxAppImage;
    }
  }

  final exe = executablePath ?? Platform.resolvedExecutable;
  final checkOwner = ownsPackage ?? _defaultLinuxPackageOwner;
  if (await checkOwner('pacman', ['-Qo', exe])) {
    return AppInstallKind.linuxPacman;
  }

  if (exe.startsWith('/nix/store/')) {
    return AppInstallKind.linuxReadOnly;
  }

  final checkWritable = isWritableDir ?? probeWritableDir;
  final dir = p.posix.normalize(p.posix.dirname(exe));
  if (dir == '/' || !await checkWritable(dir)) {
    return AppInstallKind.linuxReadOnly;
  }
  return await checkWritable(p.posix.dirname(dir))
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

const String _kWindowsWriteResultHelper = r'''
function Write-UpdateResult([bool]$ok, [int]$code, [string]$message, [string]$version) {
  if ([string]::IsNullOrWhiteSpace($ResultFile)) { return }
  try {
    $resultDir = Split-Path -Parent $ResultFile
    if (-not [string]::IsNullOrWhiteSpace($resultDir) -and -not (Test-Path -LiteralPath $resultDir)) {
      New-Item -ItemType Directory -Path $resultDir -Force | Out-Null
    }
    $payload = [ordered]@{
      ok = $ok
      code = $code
      message = [string]$message
      version = [string]$version
    } | ConvertTo-Json -Compress
    $tmpResult = "$ResultFile.tmp.$PID"
    [System.IO.File]::WriteAllText($tmpResult, $payload, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmpResult -Destination $ResultFile -Force
  } catch {
    Write-Log "Failed to write result file: $_"
  }
}
''';

/// Builds the PowerShell helper script that waits for Repultion to exit,
/// runs the Inno Setup installer silently, records its exit code, relaunches
/// Repultion, and cleans up.
String buildWindowsSetupUpdaterScript() =>
    r'''
param(
  [Parameter(Mandatory = $true)][string]$InstallerPath,
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$AppExecutable,
  [Parameter(Mandatory = $true)][int]$ParentPid,
  [Parameter(Mandatory = $true)][string]$CleanupDir,
  [string]$ResultFile = '',
  [string]$Version = ''
)

try {
  $workItem = Get-Item -LiteralPath $CleanupDir -Force -ErrorAction Stop
  if (-not $workItem.PSIsContainer -or ($workItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { exit 1 }
  $startedMarker = [System.IO.File]::Open((Join-Path $CleanupDir 'started'), [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
  $startedMarker.Dispose()
} catch {
  exit 1
}

$ErrorActionPreference = 'Continue'
$logFile = Join-Path $env:TEMP 'repultion_ota_update.log'
function Write-Log([string]$msg) {
  try { "$(Get-Date -Format o) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8 } catch {}
}
'''
    '$_kWindowsWriteResultHelper'
    r'''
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
$installError = ''
try {
  $proc = Start-Process -FilePath $InstallerPath -PassThru -Wait -ArgumentList @(
    '/SP-', '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$innoLog`""
  )
  if ($null -ne $proc -and $null -ne $proc.ExitCode) {
    $exitCode = [int]$proc.ExitCode
  }
} catch {
  $installError = "$_"
  $exitCode = -1
  Write-Log "Installer invocation failed: $_"
}
Write-Log "Installer exit code: $exitCode"
$installOk = ($exitCode -eq 0)
$installMessage = if ($installOk) {
  'Update installed successfully.'
} elseif (-not [string]::IsNullOrWhiteSpace($installError)) {
  "Installer failed: $installError"
} else {
  "Installer exited with code $exitCode."
}
Write-UpdateResult -ok $installOk -code $exitCode -message $installMessage -version $Version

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
/// after the running app exits, verifies key binaries, records the result, and
/// relaunches without staying elevated.
String buildWindowsPortableUpdaterScript() =>
    r'''
param(
  [Parameter(Mandatory = $true)][string]$StagedDir,
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$AppExecutable,
  [Parameter(Mandatory = $true)][int]$ParentPid,
  [Parameter(Mandatory = $true)][string]$WorkDir,
  [string]$ResultFile = '',
  [string]$Version = '',
  [switch]$ElevatedCopyOnly
)

if (-not $ElevatedCopyOnly) {
  try {
    $workItem = Get-Item -LiteralPath $WorkDir -Force -ErrorAction Stop
    if (-not $workItem.PSIsContainer -or ($workItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { exit 1 }
    $startedMarker = [System.IO.File]::Open((Join-Path $WorkDir 'started'), [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $startedMarker.Dispose()
  } catch {
    exit 1
  }
}

$ErrorActionPreference = 'Continue'
$logFile = Join-Path $env:TEMP 'repultion_ota_update.log'
function Write-Log([string]$msg) {
  try { "$(Get-Date -Format o) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8 } catch {}
}
'''
    '$_kWindowsWriteResultHelper'
    r'''
function Format-CliArg([string]$raw) {
  '"' + (($raw -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Trim-TrailingSep([string]$pathVal) {
  if ($pathVal.Length -gt 3) { return $pathVal.TrimEnd('\', '/') }
  return $pathVal
}

Write-Log "Begin Windows portable update: staged=$StagedDir dir=$InstallDir pid=$ParentPid elevatedCopyOnly=$ElevatedCopyOnly"

if (-not $ElevatedCopyOnly) {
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
}

$cleanInstallProbeDir = Trim-TrailingSep $InstallDir
$parentProbeDir = Split-Path -Parent $cleanInstallProbeDir
$hasValidParent = -not [string]::IsNullOrWhiteSpace($parentProbeDir)

$canWrite = $false
if ($hasValidParent) {
  try {
    $probePath = Join-Path $InstallDir ('.repultion_ota_' + [System.Guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($probePath, 'ok')
    Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
    $parentProbePath = Join-Path $parentProbeDir ('.repultion_ota_' + [System.Guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($parentProbePath, 'ok')
    Remove-Item -LiteralPath $parentProbePath -Force -ErrorAction SilentlyContinue
    $canWrite = $true
  } catch {
    $canWrite = $false
  }
}

$elevated = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator
)

$skipCopy = $false
$delegatedToElevated = $false
$success = $false
$resultCode = -1
$resultMessage = 'Portable update did not complete.'
if (-not $hasValidParent) {
  $skipCopy = $true
  $resultCode = 1
  $resultMessage = "Cannot determine parent directory for $InstallDir."
  Write-Log $resultMessage
} elseif (-not $canWrite -and -not $ElevatedCopyOnly -and -not $elevated) {
  Write-Log "Install directory is not writable; requesting UAC elevation."
  try {
    if (-not [string]::IsNullOrWhiteSpace($ResultFile)) {
      Remove-Item -LiteralPath $ResultFile -Force -ErrorAction SilentlyContinue
    }
    $elevatedArgs = @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
      '-File', (Format-CliArg $PSCommandPath),
      '-StagedDir', (Format-CliArg $StagedDir),
      '-InstallDir', (Format-CliArg $InstallDir),
      '-AppExecutable', (Format-CliArg $AppExecutable),
      '-ParentPid', "$ParentPid",
      '-WorkDir', (Format-CliArg $WorkDir),
      '-ElevatedCopyOnly'
    )
    if (-not [string]::IsNullOrWhiteSpace($ResultFile)) {
      $elevatedArgs += @('-ResultFile', (Format-CliArg $ResultFile))
    }
    if (-not [string]::IsNullOrWhiteSpace($Version)) {
      $elevatedArgs += @('-Version', (Format-CliArg $Version))
    }
    $sysRoot = if ([string]::IsNullOrWhiteSpace($env:SystemRoot)) { 'C:\Windows' } else { $env:SystemRoot.Trim() }
    $psExe = Join-Path $sysRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $elevatedProc = Start-Process -FilePath $psExe -Verb RunAs -Wait -PassThru -ArgumentList $elevatedArgs
    $delegatedToElevated = $true
    $skipCopy = $true
    if ($null -ne $elevatedProc -and $null -ne $elevatedProc.ExitCode) {
      $resultCode = [int]$elevatedProc.ExitCode
    } else {
      $resultCode = -1
    }
    $success = ($resultCode -eq 0)
    if ($success) {
      $resultMessage = 'Portable bundle replaced successfully.'
    } else {
      $resultMessage = "Elevated update exited with code $resultCode."
    }
  } catch {
    Write-Log "Elevation cancelled or failed: $_"
    $skipCopy = $true
    $resultCode = -1
    $resultMessage = "Elevation cancelled or failed: $_"
  }
}

$criticalRelative = @('repultion.exe', 'flutter_windows.dll', 'agy_core.dll', 'data\app.so')
if (-not $skipCopy) {
  $cleanInstallDir = Trim-TrailingSep $InstallDir
  $parentInstallDir = Split-Path -Parent $cleanInstallDir
  if ([string]::IsNullOrWhiteSpace($parentInstallDir)) {
    $resultCode = 1
    $resultMessage = "Cannot determine parent directory for $InstallDir."
    Write-Log $resultMessage
  } else {
    $token = [System.Guid]::NewGuid().ToString('N')
    $stageDst = Join-Path $parentInstallDir (".repultion_ota_new_$token")
    $backupDir = Join-Path $parentInstallDir (".repultion_ota_old_$token")
    $roboSrc = Trim-TrailingSep $StagedDir
    $roboDst = Trim-TrailingSep $stageDst
    $lastRc = -1
    try {
      New-Item -ItemType Directory -Path $stageDst -Force | Out-Null
      for ($tryNum = 1; $tryNum -le 8; $tryNum++) {
        $null = & robocopy $roboSrc $roboDst /E /IS /IT /IM /R:5 /W:3 /NFL /NDL /NJH /NJS /NP 2>&1
        $rc = $LASTEXITCODE
        $lastRc = $rc
        Write-Log "robocopy pass $tryNum exited with $rc"

        $verified = $true
        foreach ($rel in $criticalRelative) {
          $srcPath = Join-Path $StagedDir $rel
          if (-not (Test-Path -LiteralPath $srcPath)) { continue }
          $dstPath = Join-Path $stageDst $rel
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

      if ($success) {
        $movedOld = $false
        try {
          if (Test-Path -LiteralPath $cleanInstallDir) {
            Move-Item -LiteralPath $cleanInstallDir -Destination $backupDir -ErrorAction Stop
            $movedOld = $true
          }
          Move-Item -LiteralPath $stageDst -Destination $cleanInstallDir -ErrorAction Stop
          if ($movedOld) {
            Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
          }
          $resultCode = 0
          $resultMessage = 'Portable bundle replaced successfully.'
          Write-Log $resultMessage
        } catch {
          $swapErr = "$_"
          $success = $false
          $resultCode = if ($lastRc -ge 8) { $lastRc } else { 1 }
          Write-Log "Directory swap failed: $swapErr"
          if ($movedOld -and -not (Test-Path -LiteralPath $cleanInstallDir)) {
            try {
              Move-Item -LiteralPath $backupDir -Destination $cleanInstallDir -ErrorAction Stop
              $resultMessage = "Directory swap failed ($swapErr); rolled back previous bundle."
            } catch {
              $resultMessage = "Directory swap failed ($swapErr); rollback failed (backup at $backupDir)."
            }
          } else {
            $resultMessage = "Directory swap failed: $swapErr"
          }
        }
      } else {
        $resultCode = if ($lastRc -ne 0) { $lastRc } else { 1 }
        $resultMessage = "Portable copy failed or verification did not pass (robocopy exit $lastRc)."
      }
    } catch {
      $success = $false
      $resultCode = 1
      $resultMessage = "Portable staging failed: $_"
      Write-Log $resultMessage
    } finally {
      if (Test-Path -LiteralPath $stageDst) {
        Remove-Item -LiteralPath $stageDst -Recurse -Force -ErrorAction SilentlyContinue
      }
    }
  }
}

if ($ElevatedCopyOnly) {
  Write-UpdateResult -ok $success -code $resultCode -message $resultMessage -version $Version
  if ($success) { exit 0 }
  if ($resultCode -ne 0) { exit $resultCode }
  exit 1
}

if (-not $success) {
  Write-Log "Portable copy skipped or did not verify; relaunching existing installation."
}

if (-not $delegatedToElevated -or [string]::IsNullOrWhiteSpace($ResultFile) -or -not (Test-Path -LiteralPath $ResultFile)) {
  Write-UpdateResult -ok $success -code $resultCode -message $resultMessage -version $Version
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
MARKER_DIR="$(dirname -- "$SCRIPT_SELF")"
MARKER_FILE=""
trap 'rm -f -- "$SCRIPT_SELF" ${MARKER_FILE:+"$MARKER_FILE"} 2>/dev/null; rmdir -- "$MARKER_DIR" 2>/dev/null' EXIT
if [ ! -d "$MARKER_DIR" ] || [ -L "$MARKER_DIR" ] || [ -e "$MARKER_DIR/started" ] || [ -L "$MARKER_DIR/started" ]; then
  exit 1
fi
if ! (set -C; : >"$MARKER_DIR/started") 2>/dev/null; then
  exit 1
fi
MARKER_FILE="$MARKER_DIR/started"
PARENT_PID="$1"
shift
LOG_DIR=""
case "${XDG_STATE_HOME:-}" in
  /*) LOG_DIR="${XDG_STATE_HOME}/repultion" ;;
  *)
    case "${HOME:-}" in
      /*) LOG_DIR="${HOME}/.local/state/repultion" ;;
    esac
    ;;
esac
LOG_FILE=""
if [ -n "$LOG_DIR" ]; then
  if [ ! -L "$LOG_DIR" ]; then
    mkdir -p -- "$LOG_DIR" 2>/dev/null || true
  fi
  if [ -d "$LOG_DIR" ] && [ ! -L "$LOG_DIR" ]; then
    LOG_FILE="$LOG_DIR/repultion_ota_update.log"
    if [ ! -L "$LOG_FILE" ] && ( : >>"$LOG_FILE" ) 2>/dev/null; then
      exec 2>>"$LOG_FILE"
    fi
  fi
fi
log_msg() {
  if [ -n "$LOG_DIR" ] && [ -n "$LOG_FILE" ] && [ ! -L "$LOG_DIR" ] && [ ! -L "$LOG_FILE" ] && ( : >>"$LOG_FILE" ) 2>/dev/null; then
    printf '%s %s\n' "$(date -Is 2>/dev/null || echo now)" "$1" >>"$LOG_FILE" 2>/dev/null || true
  fi
}
json_escape() {
  LC_ALL=C awk '
    BEGIN {
      for (i = 1; i < 32; i++) {
        c = sprintf("%c", i)
        if (i == 8) esc[c] = "\\b"
        else if (i == 9) esc[c] = "\\t"
        else if (i == 10) esc[c] = "\\n"
        else if (i == 12) esc[c] = "\\f"
        else if (i == 13) esc[c] = "\\r"
        else esc[c] = sprintf("\\u%04x", i)
      }
      esc["\\"] = "\\\\"
      esc["\""] = "\\\""
    }
    {
      if (NR > 1) printf "\\n"
      n = length($0)
      for (i = 1; i <= n; i++) {
        ch = substr($0, i, 1)
        if (ch in esc) printf "%s", esc[ch]
        else printf "%s", ch
      }
    }
  '
}
write_result() {
  [ -n "${RESULT_FILE:-}" ] || return 0
  wr_ok="$1"
  wr_code="$2"
  wr_msg="$(printf '%s' "$3" | json_escape)"
  wr_ver="$(printf '%s' "$4" | json_escape)"
  wr_dir="$(dirname -- "$RESULT_FILE")"
  mkdir -p -- "$wr_dir" 2>/dev/null || true
  wr_tmp="$RESULT_FILE.tmp.$$"
  if printf '{"ok":%s,"code":%s,"message":"%s","version":"%s"}\n' "$wr_ok" "$wr_code" "$wr_msg" "$wr_ver" >"$wr_tmp" 2>/dev/null; then
    mv -f -- "$wr_tmp" "$RESULT_FILE" 2>/dev/null || rm -f -- "$wr_tmp" 2>/dev/null || true
  else
    rm -f -- "$wr_tmp" 2>/dev/null || true
  fi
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
while [ "${DST_DIR%/}" != "$DST_DIR" ]; do
  DST_DIR="${DST_DIR%/}"
done
APP_EXE="$3"
STAGING_DIR="$4"
DOWNLOAD_DIR="$5"
RESULT_FILE="${6:-}"
TARGET_VERSION="${7:-}"
log_msg "Applying Linux portable update: $SRC_DIR -> $DST_DIR"
RESULT_OK=false
RESULT_CODE=1
RESULT_MSG="Bundle copy failed"
KEEP_TXN=false
TXN_DIR=""
case "$DST_DIR" in
  ""|/)
    RESULT_MSG="Refusing to replace root directory"
    log_msg "$RESULT_MSG"
    ;;
  *)
    if [ ! -d "$SRC_DIR" ]; then
      RESULT_MSG="Source bundle directory does not exist: $SRC_DIR"
      log_msg "$RESULT_MSG"
    else
      PARENT_DIR="$(dirname -- "$DST_DIR")"
      if TXN_DIR="$(mktemp -d "${PARENT_DIR}/.repultion_ota.XXXXXX")"; then
        STAGE_DST="$TXN_DIR/new"
        BACKUP_DIR="$TXN_DIR/old"
        if mkdir -- "$STAGE_DST"; then
          if cp -a --remove-destination -- "$SRC_DIR/." "$STAGE_DST/"; then
            if [ -e "$DST_DIR" ] || [ -L "$DST_DIR" ]; then
              if mv -- "$DST_DIR" "$BACKUP_DIR"; then
                if mv -- "$STAGE_DST" "$DST_DIR"; then
                  RESULT_OK=true
                  RESULT_CODE=0
                  RESULT_MSG="Bundle replaced successfully"
                  log_msg "$RESULT_MSG"
                else
                  mv_rc=$?
                  RESULT_CODE=$mv_rc
                  log_msg "Promoting staged bundle failed (exit $mv_rc); rolling back"
                  if mv -- "$BACKUP_DIR" "$DST_DIR"; then
                    RESULT_MSG="Bundle swap failed (exit $mv_rc); rolled back previous bundle"
                  else
                    KEEP_TXN=true
                    RESULT_MSG="Bundle swap failed (exit $mv_rc); rollback failed (backup at $BACKUP_DIR)"
                  fi
                  log_msg "$RESULT_MSG"
                fi
              else
                mv_rc=$?
                RESULT_CODE=$mv_rc
                RESULT_MSG="Failed to move existing bundle aside (exit $mv_rc)"
                log_msg "$RESULT_MSG"
              fi
            else
              if mv -- "$STAGE_DST" "$DST_DIR"; then
                RESULT_OK=true
                RESULT_CODE=0
                RESULT_MSG="Bundle installed successfully"
                log_msg "$RESULT_MSG"
              else
                mv_rc=$?
                RESULT_CODE=$mv_rc
                RESULT_MSG="Failed to place new bundle (exit $mv_rc)"
                log_msg "$RESULT_MSG"
              fi
            fi
          else
            cp_rc=$?
            RESULT_CODE=$cp_rc
            RESULT_MSG="Bundle copy failed (exit $cp_rc)"
            log_msg "$RESULT_MSG"
          fi
        else
          mk_rc=$?
          RESULT_CODE=$mk_rc
          RESULT_MSG="Failed to prepare staging directory (exit $mk_rc)"
          log_msg "$RESULT_MSG"
        fi
        if [ "$KEEP_TXN" != "true" ] && [ -n "$TXN_DIR" ]; then
          rm -rf -- "$TXN_DIR" 2>/dev/null || true
        fi
      else
        mk_rc=$?
        RESULT_CODE=$mk_rc
        RESULT_MSG="Failed to create staging directory next to $DST_DIR (exit $mk_rc)"
        log_msg "$RESULT_MSG"
      fi
    fi
    ;;
esac
rm -rf -- "$STAGING_DIR" "$DOWNLOAD_DIR" 2>/dev/null || true
write_result "$RESULT_OK" "$RESULT_CODE" "$RESULT_MSG" "$TARGET_VERSION"
relaunch_detached "$APP_EXE"
''';

/// Builds the POSIX shell script that atomically replaces a macOS `.app` bundle
/// after the running process exits, rolling back if replacement or relaunch fails.
String buildMacosDmgUpdaterScript({bool relaunch = true}) =>
    '$_kPosixWaitPreamble'
    '''
STAGED="\$1"
TARGET="\$2"
DMG="\${3:-}"
DOWNLOAD_DIR="\${4:-}"
RESULT_FILE="\${5:-}"
TARGET_VERSION="\${6:-}"
BACKUP="\${TARGET}.old.\$\$"

launch_app() {
  /usr/bin/touch "\$TARGET" 2>/dev/null || true
  ${relaunch ? '/usr/bin/open -n "\$TARGET" >/dev/null 2>&1' : ':'}
}

restore_previous() {
  if [ ! -e "\$BACKUP" ]; then return 1; fi
  if [ -e "\$TARGET" ]; then
    if [ -e "\$STAGED" ] || ! mv "\$TARGET" "\$STAGED" 2>/dev/null; then
      log_msg "Could not move failed update; previous bundle kept at \$BACKUP"
      return 1
    fi
  fi
  if ! mv "\$BACKUP" "\$TARGET" 2>/dev/null; then
    log_msg "Could not restore previous bundle; kept at \$BACKUP"
    return 1
  fi
  rm -rf -- "\$STAGED" 2>/dev/null || true
  log_msg "Restored previous bundle at \$TARGET"
  launch_app || log_msg "Could not relaunch previous app"
}

log_msg "Applying macOS DMG update: staged=\$STAGED target=\$TARGET"
RESULT_OK=false
RESULT_CODE=1
RESULT_MSG="macOS update did not complete"

if [ ! -d "\$STAGED" ]; then
  RESULT_MSG="Staged app bundle missing: \$STAGED"
  log_msg "\$RESULT_MSG"
elif [ -e "\$TARGET" ] && { [ -e "\$BACKUP" ] || ! mv "\$TARGET" "\$BACKUP"; }; then
  RESULT_MSG="Failed to move current bundle to backup"
  log_msg "\$RESULT_MSG"
  rm -rf -- "\$STAGED" 2>/dev/null || true
  launch_app || true
elif ! mv "\$STAGED" "\$TARGET"; then
  RESULT_MSG="Failed to move staged bundle into \$TARGET; rolled back"
  log_msg "\$RESULT_MSG"
  restore_previous || true
elif ! launch_app; then
  RESULT_MSG="Relaunch failed after swap; rolled back"
  log_msg "\$RESULT_MSG"
  restore_previous || true
else
  RESULT_OK=true
  RESULT_CODE=0
  RESULT_MSG="Updated macOS bundle successfully"
  log_msg "\$RESULT_MSG"
  rm -rf -- "\$BACKUP" 2>/dev/null || true
fi

if [ -n "\$DMG" ]; then rm -f -- "\$DMG" 2>/dev/null || true; fi
if [ -n "\$DOWNLOAD_DIR" ]; then rm -rf -- "\$DOWNLOAD_DIR" 2>/dev/null || true; fi
write_result "\$RESULT_OK" "\$RESULT_CODE" "\$RESULT_MSG" "\$TARGET_VERSION"
''';

/// Builds the POSIX shell script that replaces a Linux `.AppImage` in place
/// via same-filesystem staging, atomic swap, rollback on failure, and relaunch.
String buildLinuxAppImageUpdaterScript() =>
    '$_kPosixWaitPreamble'
    r'''
NEW_APPIMAGE="$1"
TARGET_APPIMAGE="$2"
DOWNLOAD_DIR="${3:-}"
RESULT_FILE="${4:-}"
TARGET_VERSION="${5:-}"
log_msg "Applying Linux AppImage update: $NEW_APPIMAGE -> $TARGET_APPIMAGE"
RESULT_OK=false
RESULT_CODE=1
RESULT_MSG="AppImage replacement failed"

STAGED="${TARGET_APPIMAGE}.staging.$$"
BACKUP="${TARGET_APPIMAGE}.bak.$$"

restore_backup() {
  if [ -f "$BACKUP" ]; then
    mv -f -- "$BACKUP" "$TARGET_APPIMAGE" 2>/dev/null || true
  fi
}

if [ ! -f "$NEW_APPIMAGE" ]; then
  RESULT_MSG="Downloaded AppImage missing: $NEW_APPIMAGE"
  log_msg "$RESULT_MSG"
else
  rm -f -- "$STAGED" "$BACKUP" 2>/dev/null || true
  NEW_SIZE=$(wc -c < "$NEW_APPIMAGE" 2>/dev/null | tr -d '[:space:]')
  if [ -z "$NEW_SIZE" ] || [ "$NEW_SIZE" -le 0 ] 2>/dev/null; then
    RESULT_MSG="Downloaded AppImage is empty: $NEW_APPIMAGE"
    log_msg "$RESULT_MSG"
  elif ! cp -- "$NEW_APPIMAGE" "$STAGED" 2>/dev/null; then
    rm -f -- "$STAGED" 2>/dev/null || true
    RESULT_MSG="Failed to stage AppImage next to $TARGET_APPIMAGE"
    log_msg "$RESULT_MSG"
  else
    STAGED_SIZE=$(wc -c < "$STAGED" 2>/dev/null | tr -d '[:space:]')
    if [ "$STAGED_SIZE" != "$NEW_SIZE" ]; then
      rm -f -- "$STAGED" 2>/dev/null || true
      RESULT_MSG="Staged AppImage size mismatch ($STAGED_SIZE != $NEW_SIZE)"
      log_msg "$RESULT_MSG"
    elif ! chmod +x -- "$STAGED" 2>/dev/null; then
      rm -f -- "$STAGED" 2>/dev/null || true
      RESULT_MSG="Failed to mark staged AppImage executable"
      log_msg "$RESULT_MSG"
    else
      BACKUP_OK=true
      if [ -f "$TARGET_APPIMAGE" ]; then
        if ! ln -- "$TARGET_APPIMAGE" "$BACKUP" 2>/dev/null && ! cp -p -- "$TARGET_APPIMAGE" "$BACKUP" 2>/dev/null; then
          BACKUP_OK=false
        fi
      fi
      if [ "$BACKUP_OK" != "true" ]; then
        rm -f -- "$STAGED" "$BACKUP" 2>/dev/null || true
        RESULT_MSG="Failed to create rollback backup for $TARGET_APPIMAGE"
        log_msg "$RESULT_MSG"
      elif mv -f -- "$STAGED" "$TARGET_APPIMAGE" 2>/dev/null; then
        rm -f -- "$BACKUP" "$NEW_APPIMAGE" 2>/dev/null || true
        RESULT_OK=true
        RESULT_CODE=0
        RESULT_MSG="AppImage replaced successfully"
        log_msg "$RESULT_MSG"
      else
        rm -f -- "$STAGED" 2>/dev/null || true
        restore_backup
        RESULT_MSG="Failed to swap staged AppImage into $TARGET_APPIMAGE; rolled back"
        log_msg "$RESULT_MSG"
      fi
    fi
  fi
fi

if [ -n "$DOWNLOAD_DIR" ]; then rm -rf -- "$DOWNLOAD_DIR" 2>/dev/null || true; fi
write_result "$RESULT_OK" "$RESULT_CODE" "$RESULT_MSG" "$TARGET_VERSION"
relaunch_detached "$TARGET_APPIMAGE"
''';

/// Builds the POSIX shell script that relaunches Repultion after package upgrade.
String buildLinuxRelaunchScript() =>
    '$_kPosixWaitPreamble'
    r'''
APP_EXE="$1"
log_msg "Relaunching after package update: $APP_EXE"
relaunch_detached "$APP_EXE"
''';
