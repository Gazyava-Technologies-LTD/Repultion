import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../../core/services/android_sidecar.dart';
import '../theme.dart' show kCodeFontFamily;
import 'dialog_lifecycle.dart';
import 'plugin_chat_widgets.dart';

/// Native (zero-WebView) Sidecar Panel for Antigravity 2.0 plugins:
/// 1. Android Device Hub: ADB devices, AVDs, live screen mirror with touch tap,
///    and hardware Back / Home / Recents buttons.
/// 2. Compose Preview: scans workspace Kotlin files for `@Preview` functions
///    and renders previews via `android preview render`.
class NativeSidecarsPanel extends StatefulWidget {
  const NativeSidecarsPanel({
    super.key,
    required this.controller,
    this.focusedSidecarId,
    this.focusedViewPath,
    this.focusedMcpApp,
    this.onOpenPlugin,
    this.processRunner,
    this.previewScanner,
  });

  final AgyController controller;
  final String? focusedSidecarId;
  final String? focusedViewPath;
  final FocusedMcpApp? focusedMcpApp;
  final ValueChanged<String>? onOpenPlugin;
  final ProcessRunner? processRunner;
  final Future<List<({String filePath, String fnName})>> Function(
    String rootPath,
  )?
  previewScanner;

  @override
  State<NativeSidecarsPanel> createState() => _NativeSidecarsPanelState();
}

class _NativeSidecarsPanelState extends State<NativeSidecarsPanel> {
  int _mode = 0; // 0 = Device Hub, 1 = Compose Preview, 2 = Plugin Panels
  late ProcessRunner _runner;
  bool _devicesScanned = false;
  bool _composeScanned = false;
  bool _loadingDevices = false;
  List<({String serial, String state, String model})> _adbDevices = const [];
  List<String> _avds = const [];
  final Set<String> _launchingAvds = {};
  final Map<String, int> _inFlightAvdLaunches = {};
  String? _selectedSerial;
  ({Uint8List png, Size size})? _screen;
  (AgyController, int, String?)? _workspaceScope;
  int _devicesRequest = 0;
  int _screenRequest = 0;
  int _scanRequest = 0;
  int _renderRequest = 0;
  String? _deviceError;

  bool _loadingPreviews = false;
  List<({String filePath, String fnName})> _composePreviews = const [];
  Uint8List? _previewPng;
  String? _previewStatus;

  @override
  void initState() {
    super.initState();
    _runner = widget.processRunner ?? ProcessRunner();
    if (widget.focusedSidecarId != null || widget.focusedMcpApp != null) {
      _mode = 2;
    }
    widget.controller.workspaceChanges.addListener(_syncWorkspace);
    widget.controller.settingsChanges.addListener(_syncWorkspace);
    _syncWorkspace();
  }

  @override
  void didUpdateWidget(covariant NativeSidecarsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.processRunner != widget.processRunner) {
      _runner.cancelActive();
      _runner = widget.processRunner ?? ProcessRunner();
    }
    if ((widget.focusedSidecarId != null &&
            widget.focusedSidecarId != oldWidget.focusedSidecarId) ||
        (widget.focusedMcpApp != null &&
            widget.focusedMcpApp != oldWidget.focusedMcpApp)) {
      _mode = 2;
    }
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller.workspaceChanges.removeListener(_syncWorkspace);
    oldWidget.controller.settingsChanges.removeListener(_syncWorkspace);
    widget.controller.workspaceChanges.addListener(_syncWorkspace);
    widget.controller.settingsChanges.addListener(_syncWorkspace);
    _syncWorkspace();
  }

  @override
  void dispose() {
    _runner.cancelActive();
    widget.controller.workspaceChanges.removeListener(_syncWorkspace);
    widget.controller.settingsChanges.removeListener(_syncWorkspace);
    super.dispose();
  }

  (AgyController, int, String?) get _currentWorkspace => (
    widget.controller,
    widget.controller.workspaceGeneration,
    widget.controller.settings.activeWorkspaceUri,
  );

  void _syncWorkspace() {
    final workspace = _currentWorkspace;
    if (_workspaceScope == workspace) return;
    _runner.cancelActive();
    setState(() {
      _workspaceScope = workspace;
      _devicesRequest++;
      _screenRequest++;
      _scanRequest++;
      _renderRequest++;
      _devicesScanned = false;
      _composeScanned = false;
      _loadingDevices = false;
      _loadingPreviews = false;
      _adbDevices = const [];
      _avds = const [];
      _launchingAvds.clear();
      _selectedSerial = null;
      _screen = null;
      _deviceError = null;
      _composePreviews = const [];
      _previewPng = null;
      _previewStatus = null;
    });
    if (_mode == 1) {
      unawaited(_scanComposePreviews());
    }
  }

  bool _isDeviceReady(String? serial) =>
      serial != null &&
      _adbDevices.any((d) => d.serial == serial && d.state == 'device');

  String _unavailableDeviceReason(
    ({String serial, String state, String model}) device,
  ) => switch (device.state) {
    'unauthorized' =>
      context.tr('{0} ({1}) is unauthorized. Unlock the device and accept the USB debugging prompt.', [device.model, device.serial]),
    'offline' =>
      context.tr('{0} ({1}) is offline. Reconnect the device or restart ADB.', [device.model, device.serial]),
    _ =>
      context.tr('{0} ({1}) is in "{2}" state and cannot capture screen.', [device.model, device.serial, device.state]),
  };

  Future<void> _refreshAndroidDevices() async {
    if (_loadingDevices) return;
    final language = widget.controller.settings.uiLanguage;
    final workspace = _currentWorkspace;
    final request = ++_devicesRequest;
    final launchingAtStart = Set<String>.of(_launchingAvds);
    bool isCurrent() =>
        mounted && workspace == _currentWorkspace && request == _devicesRequest;
    setState(() {
      _loadingDevices = true;
      _deviceError = null;
    });
    final devices = <({String serial, String state, String model})>[];
    final avds = <String>[];
    String? deviceError;
    try {
      try {
        final adbPath = await _runner.resolveTool(
          'adb',
          isCancelled: () => !isCurrent(),
        );
        if (!isCurrent()) return;
        if (adbPath == null) {
          deviceError =
              translate(language, 'adb not found in ANDROID_HOME/ANDROID_SDK_ROOT or PATH. Install Android SDK Platform-Tools.');
        } else {
          final res = await _runner.run(
            adbPath,
            const ['devices', '-l'],
            timeout: _runner.commandTimeout,
            isCancelled: () => !isCurrent(),
          );
          if (!isCurrent()) return;
          if (res.timedOut) {
            deviceError = translate(language, 'adb timed out while listing devices.');
          } else if (res.exitCode == 0) {
            devices.addAll(parseAdbDevices(res.stdout));
          } else if (!res.cancelled) {
            deviceError = translate(language, 'adb exited with code {0}', [res.exitCode]);
          }
        }
      } catch (e) {
        reportCaughtError('SIDECAR_ADB', e, null, 'DEBUG');
        deviceError = translate(language, 'adb failed to run: {0}', [e]);
      }
      if (!isCurrent()) return;
      try {
        final emulatorPath = await _runner.resolveTool(
          'emulator',
          isCancelled: () => !isCurrent(),
        );
        if (!isCurrent()) return;
        if (emulatorPath != null) {
          final res = await _runner.run(
            emulatorPath,
            const ['-list-avds'],
            timeout: _runner.commandTimeout,
            isCancelled: () => !isCurrent(),
          );
          if (!isCurrent()) return;
          if (res.exitCode == 0 && !res.timedOut && !res.cancelled) {
            avds.addAll(parseAvdList(res.stdout));
          }
        }
      } catch (e) {
        reportCaughtError('SIDECAR_AVD', e, null, 'DEBUG');
      }

      if (!isCurrent()) return;
      setState(() {
        _devicesScanned = true;
        _deviceError = deviceError;
        _adbDevices = devices;
        _avds = avds;
        if (deviceError == null) {
          _launchingAvds.removeAll(
            launchingAtStart.difference(_inFlightAvdLaunches.keys.toSet()),
          );
        }
        final keepSelected = devices.any(
          (device) =>
              device.serial == _selectedSerial && device.state == 'device',
        );
        if (!keepSelected) {
          _selectedSerial = devices
              .where((device) => device.state == 'device')
              .firstOrNull
              ?.serial;
          _screen = null;
          _screenRequest++;
        }
        _loadingDevices = false;
      });
      if (_isDeviceReady(_selectedSerial)) {
        await _captureAdbScreen();
      }
    } finally {
      if (isCurrent() && _loadingDevices) {
        setState(() => _loadingDevices = false);
      }
    }
  }

  Future<void> _captureAdbScreen() async {
    final serial = _selectedSerial;
    if (!_isDeviceReady(serial)) return;
    final workspace = _currentWorkspace;
    final request = ++_screenRequest;
    bool isCurrent() =>
        mounted && workspace == _currentWorkspace && request == _screenRequest;
    try {
      final adbPath = await _runner.resolveTool('adb', isCancelled: () => !isCurrent());
      if (adbPath == null || !isCurrent()) return;
      final res = await _runner.run(
        adbPath,
        ['-s', serial!, 'exec-out', 'screencap', '-p'],
        binaryStdout: true,
        timeout: _runner.commandTimeout,
        isCancelled: () => !isCurrent(),
      );
      if (!isCurrent() ||
          res.timedOut ||
          res.cancelled ||
          res.exitCode != 0 ||
          res.stdoutBytes == null) {
        return;
      }
      final bytes = res.stdoutBytes!;
      final size = parsePngFrameSize(bytes);
      if (size == null) return;
      setState(() => _screen = (png: bytes, size: size));
    } catch (e) {
      reportCaughtError('SIDECAR_ADB_SCREEN', e, null, 'DEBUG');
    }
  }

  Future<void> _sendAdbKeyEvent(int keycode) async {
    final serial = _selectedSerial;
    if (!_isDeviceReady(serial)) return;
    final workspace = _currentWorkspace;
    bool isCurrent() =>
        mounted && workspace == _currentWorkspace && serial == _selectedSerial;
    try {
      final adbPath = await _runner.resolveTool('adb', isCancelled: () => !isCurrent());
      if (adbPath == null || !isCurrent()) return;
      await _runner.run(
        adbPath,
        ['-s', serial!, 'shell', 'input', 'keyevent', '$keycode'],
        timeout: _runner.commandTimeout,
        isCancelled: () => !isCurrent(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (isCurrent()) {
        await _captureAdbScreen();
      }
    } catch (e) {
      reportCaughtError('SIDECAR_ADB_KEY', e);
    }
  }

  Future<void> _sendAdbTap(String serial, int x, int y) async {
    if (serial != _selectedSerial || !_isDeviceReady(serial)) return;
    final workspace = _currentWorkspace;
    bool isCurrent() =>
        mounted && workspace == _currentWorkspace && serial == _selectedSerial;
    try {
      final adbPath = await _runner.resolveTool('adb', isCancelled: () => !isCurrent());
      if (adbPath == null || !isCurrent()) return;
      await _runner.run(
        adbPath,
        ['-s', serial, 'shell', 'input', 'tap', '$x', '$y'],
        timeout: _runner.commandTimeout,
        isCancelled: () => !isCurrent(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (isCurrent()) {
        await _captureAdbScreen();
      }
    } catch (e) {
      reportCaughtError('SIDECAR_ADB_TAP', e);
    }
  }

  Future<void> _launchAvd(String avdName) async {
    if (!_launchingAvds.add(avdName)) return;
    _inFlightAvdLaunches[avdName] = (_inFlightAvdLaunches[avdName] ?? 0) + 1;
    final workspace = _currentWorkspace;
    setState(() => _deviceError = null);
    try {
      final emulatorPath = await _runner.resolveTool(
        'emulator',
        isCancelled: () => !mounted || workspace != _currentWorkspace,
      );
      if (!mounted || workspace != _currentWorkspace) return;
      if (emulatorPath == null) {
        setState(() {
          _launchingAvds.remove(avdName);
          _deviceError =
              context.tr('emulator not found in ANDROID_HOME/ANDROID_SDK_ROOT or PATH.');
        });
        return;
      }
      await _runner.start(
        emulatorPath,
        ['-avd', avdName],
        mode: ProcessStartMode.detached,
        runInShell: false,
      );
      if (mounted && workspace == _currentWorkspace) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.tr('Starting AVD {0}…', [avdName])),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted && workspace == _currentWorkspace) {
        setState(() {
          _launchingAvds.remove(avdName);
          _deviceError = context.tr('Could not start AVD: {0}', [e]);
        });
      }
    } finally {
      final remaining = (_inFlightAvdLaunches[avdName] ?? 1) - 1;
      if (remaining <= 0) {
        _inFlightAvdLaunches.remove(avdName);
      } else {
        _inFlightAvdLaunches[avdName] = remaining;
      }
    }
  }

  Future<void> _scanComposePreviews() async {
    if (_loadingPreviews) return;
    final workspace = _currentWorkspace;
    final wsUri = workspace.$3;
    if (wsUri == null || wsUri.isEmpty) {
      setState(() => _composeScanned = true);
      return;
    }
    final rootPath = fileUriToPath(wsUri);
    if (rootPath.isEmpty) {
      setState(() => _composeScanned = true);
      return;
    }
    final request = ++_scanRequest;
    bool isCurrent() =>
        mounted && workspace == _currentWorkspace && request == _scanRequest;
    setState(() => _loadingPreviews = true);
    var found = const <({String filePath, String fnName})>[];
    try {
      found =
          await (widget.previewScanner?.call(rootPath) ??
              scanComposePreviewsInIsolate(
                rootPath,
                onError: (e) =>
                    reportCaughtError('COMPOSE_PREVIEW_SCAN', e, null, 'DEBUG'),
              ));
    } catch (e) {
      reportCaughtError('COMPOSE_PREVIEW_SCAN', e, null, 'DEBUG');
    } finally {
      if (isCurrent()) {
        setState(() {
          _composeScanned = true;
          _composePreviews = found;
          _loadingPreviews = false;
        });
      }
    }
  }

  Future<void> _renderComposePreview(String filePath, String fnName) async {
    final workspace = _currentWorkspace;
    final wsUri = workspace.$3;
    final wsPath = wsUri == null ? p.dirname(filePath) : fileUriToPath(wsUri);
    if (wsPath.isEmpty) return;
    final request = ++_renderRequest;
    bool isCurrent() =>
        mounted && workspace == _currentWorkspace && request == _renderRequest;
    setState(() {
      _previewStatus = context.tr('Rendering {0}…', [fnName]);
      _previewPng = null;
    });
    Directory? tempDir;
    try {
      final androidPath = await _runner.resolveTool(
        'android',
        isCancelled: () => !isCurrent(),
      );
      if (!isCurrent()) return;
      if (androidPath == null) {
        setState(() {
          _previewStatus =
              context.tr('android CLI not found in ANDROID_HOME/ANDROID_SDK_ROOT or PATH. Install android-cli to render Compose @Preview.');
        });
        return;
      }
      tempDir = await Directory.systemTemp.createTemp('agy_compose_');
      if (!isCurrent()) return;
      final tmpOut = p.join(tempDir.path, 'preview.png');
      final res = await _runner.run(
        androidPath,
        [
          'preview',
          'render',
          '--file',
          filePath,
          '--function',
          fnName,
          '--output',
          tmpOut,
        ],
        workingDirectory: wsPath,
        timeout: _runner.renderTimeout,
        isCancelled: () => !isCurrent(),
      );
      if (!isCurrent()) return;
      if (res.timedOut) {
        setState(() => _previewStatus = context.tr('android preview render timed out.'));
        return;
      }
      final outFile = File(tmpOut);
      if (res.exitCode == 0 && await outFile.exists()) {
        final bytes = await outFile.readAsBytes();
        if (isCurrent()) {
          setState(() {
            _previewPng = bytes;
            _previewStatus = context.tr('Rendered {0}', [fnName]);
          });
        }
      } else if (isCurrent()) {
        setState(() {
          _previewStatus = res.stderr.trim().isNotEmpty
              ? res.stderr.trim()
              : context.tr('android CLI exited with code {0}', [res.exitCode]);
        });
      }
    } catch (e) {
      reportCaughtError('COMPOSE_PREVIEW_RENDER', e, null, 'DEBUG');
      if (isCurrent()) {
        setState(() {
          _previewStatus =
              context.tr('android CLI failed to render Compose @Preview: {0}', [e]);
        });
      }
    } finally {
      try {
        await tempDir?.delete(recursive: true);
      } catch (e) {
        reportCaughtError('COMPOSE_PREVIEW_CLEANUP', e, null, 'DEBUG');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final showPluginPanels = widget.controller.sidecarItems.isNotEmpty ||
        widget.focusedSidecarId != null ||
        widget.focusedMcpApp != null ||
        _mode == 2;
    final effectiveMode = !showPluginPanels && _mode == 2 ? 0 : _mode;

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) => SegmentedButton<int>(
              direction: constraints.maxWidth <
                      72 +
                          MediaQuery.textScalerOf(context).scale(
                            showPluginPanels ? 260 : 184,
                          )
                  ? Axis.vertical
                  : Axis.horizontal,
              segments: [
                ButtonSegment(
                  value: 0,
                  icon: Icon(Symbols.phone_android_rounded, size: 16),
                  label: Text(context.tr('Device Hub')),
                ),
                ButtonSegment(
                  value: 1,
                  icon: Icon(Symbols.preview_rounded, size: 16),
                  label: Text(context.tr('Compose Preview')),
                ),
                if (showPluginPanels)
                  ButtonSegment(
                    value: 2,
                    icon: Icon(Symbols.space_dashboard_rounded, size: 16),
                    label: Text(context.tr('Plugin Panels')),
                  ),
              ],
              selected: {effectiveMode},
              showSelectedIcon: false,
              style: SegmentedButton.styleFrom(
                visualDensity: VisualDensity.standard,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                textStyle: textTheme.labelMedium,
              ),
              onSelectionChanged: (s) {
                final next = s.first;
                setState(() => _mode = next);
                if (next == 1 && !_composeScanned && !_loadingPreviews) {
                  unawaited(_scanComposePreviews());
                }
              },
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: switch (effectiveMode) {
              0 => _buildDeviceHub(scheme, textTheme),
              1 => _buildComposePreview(scheme, textTheme),
              _ => _buildPluginPanels(scheme, textTheme),
            },
          ),
        ],
      ),
    );
  }

  Future<void> _showSidecarLogs(SidecarStatusItem sidecar) async {
    final logs = await widget.controller.fetchSidecarLogs(sidecar.sidecarId);
    final error = widget.controller.sidecarLogsErrorFor(sidecar.sidecarId);
    if (!mounted) return;
    await showManagedDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('{0} logs', [sidecar.effectiveDisplayName])),
        content: SizedBox(
          width: 600,
          height: 360,
          child: error != null
              ? Center(
                  child: Text(
                    error,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                  ),
                )
              : logs.trim().isEmpty
              ? Center(child: Text(ctx.tr('No logs available.')))
              : SingleChildScrollView(
                  child: SelectableText(
                    logs,
                    style: const TextStyle(
                      fontFamily: kCodeFontFamily,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(ctx.tr('Close')),
          ),
        ],
      ),
    );
  }

  Widget _buildPluginPanels(ColorScheme scheme, TextTheme textTheme) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl.extensionsChanges,
      builder: (context, _) {
        final mcpApp = widget.focusedMcpApp;
        final sidecars = ctrl.sidecarItems;
        final focusedId = widget.focusedSidecarId;
        final ordered = [
          ...sidecars.where((s) => s.sidecarId == focusedId),
          ...sidecars.where((s) => s.sidecarId != focusedId),
        ];

        return ListView(
          padding: EdgeInsets.zero,
          children: [
            if (mcpApp != null) ...[
              Text(
                context.tr('Active MCP App'),
                style: textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              McpAppInlineCard(
                appView: mcpApp.view,
                serverName: mcpApp.serverName,
                toolName: mcpApp.toolName,
                toolArgsJson: mcpApp.toolArgsJson,
                cascadeId: mcpApp.cascadeId,
                pluginName: ctrl
                    .findPluginForMcpServer(
                      ctrl.mcpServers
                          .where((m) => m.name == mcpApp.serverName)
                          .firstOrNull ??
                      McpServerItem(name: mcpApp.serverName, status: ''),
                    )
                    ?.effectiveDisplayName,
                controller: ctrl,
              ),
              const SizedBox(height: 12),
            ],
            Row(
              children: [
                Expanded(
                  child: Text(
                    context.tr('UI Plugin Sidecars ({0})', [ordered.length]),
                    style: textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: context.tr('Refresh sidecars'),
                  iconSize: 16,
                  onPressed: () => unawaited(ctrl.refreshTriggersAndSidecars()),
                  icon: const Icon(Symbols.refresh_rounded),
                ),
              ],
            ),
            const SizedBox(height: 4),
            if (ordered.isEmpty && mcpApp == null)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  context.tr('No plugin sidecar panels are currently registered.'),
                  textAlign: TextAlign.center,
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              for (final sidecar in ordered)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: ExpressiveCard(
                    corner: 10,
                    color: sidecar.sidecarId == focusedId
                        ? scheme.primaryContainer.withValues(alpha: 0.35)
                        : scheme.surfaceContainerLow,
                    padding: const EdgeInsets.all(12),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: sidecar.isRunning
                                      ? scheme.primary
                                      : (sidecar.isErrored
                                          ? scheme.error
                                          : scheme.outline),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              Text(
                                sidecar.effectiveDisplayName,
                                style: textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerHigh,
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  context.tr(sidecar.shortStatus),
                                  style: textTheme.labelSmall,
                                ),
                              ),
                            ],
                          ),
                          if (sidecar.description.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              sidecar.description,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                          if (sidecar.lastError.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              sidecar.lastError,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.error,
                              ),
                            ),
                          ],
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              if (sidecar.resolvedViewUrl(
                                    sidecar.sidecarId == focusedId
                                        ? (widget.focusedViewPath ?? '/')
                                        : '/',
                                  ) !=
                                  null)
                                FilledButton.tonalIcon(
                                  onPressed: () => unawaited(
                                    ctrl.openExternalPluginUrl(
                                      sidecar.resolvedViewUrl(
                                        sidecar.sidecarId == focusedId
                                            ? (widget.focusedViewPath ?? '/')
                                            : '/',
                                      )!,
                                    ),
                                  ),
                                  icon: const Icon(
                                    Symbols.open_in_new_rounded,
                                    size: 14,
                                  ),
                                  label: Text(context.tr('Open Web UI')),
                                ),
                              OutlinedButton(
                                onPressed:
                                    !ctrl.serverStatus.isRunning ||
                                        ctrl.isSidecarBusy(sidecar.sidecarId)
                                    ? null
                                    : () => unawaited(
                                        ctrl.manageSidecar(
                                          sidecar.sidecarId,
                                          'SIDECAR_ACTION_RESTART',
                                        ),
                                      ),
                                child: Text(context.tr('Restart')),
                              ),
                              TextButton(
                                onPressed: () => _showSidecarLogs(sidecar),
                                child: Text(context.tr('Logs')),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
        );
      },
    );
  }

  String _devicePreviewMessage() {
    final selected = _selectedSerial == null
        ? null
        : _adbDevices.where((d) => d.serial == _selectedSerial).firstOrNull;
    if (selected != null && selected.state != 'device') {
      return _unavailableDeviceReason(selected);
    }
    if (_adbDevices.isNotEmpty && selected == null) {
      return _unavailableDeviceReason(_adbDevices.first);
    }
    if (!_devicesScanned &&
        !_loadingDevices &&
        _adbDevices.isEmpty &&
        _avds.isEmpty &&
        _deviceError == null) {
      return context.tr('Tap Refresh to detect Android devices and AVDs.');
    }
    if (_adbDevices.isEmpty) {
      return context.tr('No connected Android devices.');
    }
    return context.tr('Tap Refresh to capture device screen.');
  }

  Widget _buildDeviceHub(ColorScheme scheme, TextTheme textTheme) {
    final screen = _screen;
    final serial = _selectedSerial;
    return _buildDevicePreviewScrollView(
      controls: [
        Row(
          children: [
            Expanded(
              child: Text(
                context.tr('ADB Devices ({0}) · AVDs ({1})', [_adbDevices.length, _avds.length]),
                style: textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            IconButton(
              tooltip: context.tr('Refresh ADB & AVDs'),
              iconSize: 16,
              onPressed: _loadingDevices ? null : _refreshAndroidDevices,
              icon: const Icon(Symbols.refresh_rounded),
            ),
          ],
        ),
        if (_deviceError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _deviceError!,
              style: textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        if (_adbDevices.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final d in _adbDevices)
                ChoiceChip(
                  label: Text('${d.model} (${d.state})'),
                  selected: _selectedSerial == d.serial,
                  onSelected: (_) {
                    if (d.serial != _selectedSerial) {
                      setState(() {
                        _selectedSerial = d.serial;
                        _screen = null;
                        _screenRequest++;
                      });
                    }
                    if (d.state == 'device') {
                      unawaited(_captureAdbScreen());
                    }
                  },
                ),
            ],
          ),
        if (_avds.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final avd in _avds)
                ActionChip(
                  avatar: const Icon(Symbols.play_arrow_rounded, size: 15),
                  label: Text(avd),
                  onPressed: _launchingAvds.contains(avd)
                      ? null
                      : () => _launchAvd(avd),
                ),
            ],
          ),
        ],
        const SizedBox(height: 6),
      ],
      preview: Material(
        color: scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: screen == null || serial == null || !_isDeviceReady(serial)
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    _devicePreviewMessage(),
                    textAlign: TextAlign.center,
                    style: textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              )
            : Column(
                children: [
                  Expanded(
                    child: AndroidScreenPreview(
                      png: screen.png,
                      frameSize: screen.size,
                      onTap: (x, y) => _sendAdbTap(serial, x, y),
                    ),
                  ),
                  Container(
                    color: scheme.surfaceContainer,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 4,
                      children: [
                        IconButton(
                          tooltip: context.tr('Back'),
                          onPressed: () => _sendAdbKeyEvent(4),
                          icon: const Icon(Symbols.arrow_back_rounded, size: 18),
                        ),
                        IconButton(
                          tooltip: context.tr('Home'),
                          onPressed: () => _sendAdbKeyEvent(3),
                          icon: const Icon(Symbols.circle_rounded, size: 17),
                        ),
                        IconButton(
                          tooltip: context.tr('Recents'),
                          onPressed: () => _sendAdbKeyEvent(187),
                          icon: const Icon(Symbols.crop_square_rounded, size: 17),
                        ),
                        IconButton(
                          tooltip: context.tr('Capture screen'),
                          onPressed: _captureAdbScreen,
                          icon: const Icon(Symbols.camera_alt_rounded, size: 17),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }

  Widget _buildComposePreview(ColorScheme scheme, TextTheme textTheme) {
    return LayoutBuilder(
      builder: (context, constraints) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: constraints.maxHeight * 0.45,
            ),
            child: ListView.builder(
              key: const PageStorageKey('compose-preview-functions'),
              padding: EdgeInsets.zero,
              primary: false,
              shrinkWrap: true,
              itemCount: _composePreviews.isEmpty
                  ? 2
                  : _composePreviews.length + 1,
              itemBuilder: (context, index) {
                if (index == 0) {
                  return Row(
                    children: [
                      Expanded(
                        child: Text(
                          context.tr('@Preview functions ({0})', [_composePreviews.length]),
                          style: textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: context.tr('Rescan @Preview'),
                        iconSize: 16,
                        onPressed: _loadingPreviews
                            ? null
                            : _scanComposePreviews,
                        icon: const Icon(Symbols.refresh_rounded),
                      ),
                    ],
                  );
                }
                if (_composePreviews.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      context.tr('No Jetpack Compose @Preview functions found in the active workspace.'),
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  );
                }
                final item = _composePreviews[index - 1];
                return ListTile(
                  dense: true,
                  leading: Icon(
                    Symbols.widgets_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  ),
                  title: Text(
                    item.fnName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall,
                  ),
                  subtitle: Text(
                    p.basename(item.filePath),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => _renderComposePreview(item.filePath, item.fnName),
                );
              },
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Material(
                color: scheme.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(8),
                clipBehavior: Clip.antiAlias,
                child: _previewPng != null
                    ? InteractiveViewer(
                        minScale: 0.5,
                        maxScale: 5.0,
                        child: Center(
                          child: Image.memory(
                            _previewPng!,
                            fit: BoxFit.contain,
                            cacheWidth: boundedImageCachePxForDpr(
                              1920,
                              MediaQuery.devicePixelRatioOf(context),
                              maxPx: 2560,
                            ),
                          ),
                        ),
                      )
                    : ComposePreviewStatus(
                        message: _previewStatus ??
                            context.tr('Select a @Preview function to render.'),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDevicePreviewScrollView({
    required List<Widget> controls,
    required Widget preview,
  }) => CustomScrollView(
    key: const PageStorageKey('device-hub'),
    primary: false,
    slivers: [
      SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: controls,
        ),
      ),
      SliverFillRemaining(
        hasScrollBody: false,
        child: SizedBox(height: 176, child: preview),
      ),
    ],
  );
}

const List<int> _kPngSignature = <int>[137, 80, 78, 71, 13, 10, 26, 10];

/// Returns true when [bytes] starts with the full 8-byte PNG signature.
bool hasPngSignature(List<int> bytes) {
  if (bytes.length < _kPngSignature.length) return false;
  for (var i = 0; i < _kPngSignature.length; i++) {
    if (bytes[i] != _kPngSignature[i]) return false;
  }
  return true;
}

/// Extracts frame dimensions from a PNG's IHDR chunk, or returns null when
/// [bytes] lacks the full 8-byte PNG signature, `IHDR` tag, or positive size.
Size? parsePngFrameSize(Uint8List bytes) {
  // The PNG IHDR chunk stores the frame dimensions in big-endian order.
  if (bytes.length < 24 || !hasPngSignature(bytes)) return null;
  if (String.fromCharCodes(bytes, 12, 16) != 'IHDR') return null;
  final header = ByteData.sublistView(bytes, 16, 24);
  final width = header.getUint32(0);
  final height = header.getUint32(4);
  if (width == 0 || height == 0) return null;
  return Size(width.toDouble(), height.toDouble());
}

/// Maps a local tap [point] inside [renderSize] to integer device coordinates
/// clamped into `[0, frameSize.width - 1]` x `[0, frameSize.height - 1]`.
(int x, int y)? mapScreenPreviewTap(
  Offset point,
  Size renderSize,
  Size frameSize,
) {
  if (renderSize.isEmpty ||
      !renderSize.isFinite ||
      frameSize.isEmpty ||
      !frameSize.isFinite) {
    return null;
  }
  final maxX = frameSize.width.floor() - 1;
  final maxY = frameSize.height.floor() - 1;
  if (maxX < 0 || maxY < 0) return null;
  if (!(Offset.zero & renderSize).contains(point)) return null;
  final normX = (point.dx / renderSize.width).clamp(0.0, 1.0);
  final normY = (point.dy / renderSize.height).clamp(0.0, 1.0);
  final x = (normX * frameSize.width).floor().clamp(0, maxX);
  final y = (normY * frameSize.height).floor().clamp(0, maxY);
  return (x, y);
}

/// Shows preview progress or diagnostics in the available output area.
class ComposePreviewStatus extends StatelessWidget {
  const ComposePreviewStatus({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.all(10),
        child: Text(
          message,
          textAlign: message.contains('\n') ? TextAlign.start : TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// Maps touches inside a painted Android screenshot to ADB pixel coordinates.
class AndroidScreenPreview extends StatelessWidget {
  const AndroidScreenPreview({
    super.key,
    required this.png,
    required this.frameSize,
    required this.onTap,
  });

  final Uint8List png;
  final Size frameSize;
  final void Function(int x, int y) onTap;

  Widget _buildFallback(BuildContext context, Size size) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: size.width,
      height: size.height,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        ),
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Icon(
              Symbols.broken_image_rounded,
              size: 24,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Center(
    child: LayoutBuilder(
      builder: (context, constraints) {
        if (frameSize.isEmpty || !frameSize.isFinite) {
          return const SizedBox.shrink();
        }
        final size = constraints.constrainSizeAndAttemptToPreserveAspectRatio(
          frameSize,
        );
        if (size.isEmpty || !size.isFinite) {
          return const SizedBox.shrink();
        }
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final isLandscape = size.width >= size.height;
        final content = hasPngSignature(png)
            ? Image.memory(
                png,
                width: size.width,
                height: size.height,
                fit: BoxFit.contain,
                cacheWidth: isLandscape
                    ? boundedImageCachePxForDpr(size.width, dpr)
                    : null,
                cacheHeight: isLandscape
                    ? null
                    : boundedImageCachePxForDpr(size.height, dpr),
                gaplessPlayback: true,
                errorBuilder: (context, _, _) => _buildFallback(context, size),
              )
            : _buildFallback(context, size);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) {
            final coords = mapScreenPreviewTap(
              details.localPosition,
              size,
              frameSize,
            );
            if (coords != null) onTap(coords.$1, coords.$2);
          },
          child: content,
        );
      },
    ),
  );
}
