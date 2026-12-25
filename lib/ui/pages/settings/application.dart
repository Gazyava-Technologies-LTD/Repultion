import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/app_updater.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../../core/update_checker.dart';
import '../../theme.dart';
import '../../widgets/agy_animated_size.dart';
import '../../widgets/app_update_dialog.dart';
import '../../widgets/dialog_lifecycle.dart';

import 'controls.dart';
import 'diagnostics.dart';
import 'ssh.dart';

class ApplicationDraft {
  final deviceName = TextEditingController();
  bool deviceNameInitialized = false;
  bool showAdvancedLogs = false;
  String? selectedBackendVersion;
  bool showBackendChangelog = true;
}

class ApplicationSettings extends StatefulWidget {
  const ApplicationSettings(this.controller, this.draft, {super.key});

  final AgyController controller;
  final ApplicationDraft draft;

  @override
  State<ApplicationSettings> createState() => _ApplicationSettingsState();
}

class _ApplicationSettingsState extends State<ApplicationSettings> {
  AgyController get ctrl => widget.controller;
  ApplicationDraft get draft => widget.draft;
  List<String>? _sshHosts;

  @override
  void initState() {
    super.initState();
    _loadSshHosts();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([ctrl.settingsChanges, ctrl.serverChanges]),
    builder: (context, _) => buildContent(context),
  );

  Widget buildContent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return pageShell(
      context,
      page: SettingsPageId.application,
      title: 'Application',
      subtitle: 'Manage Antigravity app settings.',
      children: [
        ..._buildGeneral(context),
        ..._buildRemoteControl(context),
        ..._buildNotifications(context),
        if (Platform.isWindows) ..._buildWsl(context),
        const SettingsHeading(
          'Connect over SSH',
          subtitle: 'Hosts discovered in ~/.ssh/config or connect directly by user@host.',
        ),
        _buildSshHostsGroup(context, ctrl, scheme),
        const SettingsHeading('Language Server'),
        SettingsGroup(
          children: [
            SettingsValueBuilder(
              changes: ctrl.sidebarChanges,
              select: () => ctrl.serverStatus.isRunning
                  ? ctrl.conversations.length
                  : null,
              builder: _buildServerStatus,
            ),
            SettingsTile(child: _BackendUpdateSettings(ctrl, draft)),
            ..._buildServerPaths(context),
          ],
        ),
        ..._buildVersionAndLogs(context),
      ],
    );
  }

  List<Widget> _buildGeneral(BuildContext context) {
    final settings = ctrl.settings;
    return [
      const SettingsHeading('General'),
      SettingsGroup(
        children: [
          if (defaultTargetPlatform == TargetPlatform.windows)
            switchTile(
              context,
              title: 'Prevent sleep',
              subtitle:
                  'Uses OS sleep lock (SetThreadExecutionState) while Repultion is running.',
              value: settings.preventSleep,
              onChanged: (v) => ctrl.updateClientSettings(
                settings.copyWith(preventSleep: v),
              ),
            ),
          switchTile(
            context,
            title: 'Auto-start language_server',
            subtitle: 'Start the local Antigravity backend automatically on launch.',
            value: settings.autoStartServer,
            onChanged: (v) => ctrl.updateClientSettings(
              settings.copyWith(autoStartServer: v),
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildRemoteControl(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final gus = ctrl.geminiUserSettings;
    final rcInfo = ctrl.remoteControlInfo;
    final currentHost = gus.remoteControlHostname.isNotEmpty
        ? gus.remoteControlHostname
        : Platform.localHostname;
    if (!draft.deviceNameInitialized) {
      draft.deviceName.text = currentHost;
      draft.deviceNameInitialized = true;
    }

    void saveDeviceName() {
      final name = draft.deviceName.text.trim();
      if (name.isNotEmpty) {
        ctrl.updateGeminiUserSettings(gus.copyWith(remoteControlHostname: name));
      }
    }

    return [
      const SettingsHeading('Remote Control'),
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: 'Enable Remote Control',
            subtitle:
                'Work with local agents from another device (persisted in config.json).',
            value: gus.remoteControlEnabled,
            onChanged: (v) => ctrl.updateGeminiUserSettings(
              gus.copyWith(remoteControlEnabled: v),
            ),
          ),
          SettingsTile(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Device name',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                const SizedBox(height: 10),
                settingsActionRow(
                  gap: 8,
                  label: TextField(
                    controller: draft.deviceName,
                    onSubmitted: (_) => saveDeviceName(),
                    style: Theme.of(context).textTheme.bodyMedium,
                    textAlignVertical: TextAlignVertical.center,
                    decoration: agyFieldDecoration(context),
                  ),
                  action: FilledButton.tonal(
                    onPressed: saveDeviceName,
                    child: const Text('Save'),
                  ),
                ),
                if (rcInfo.companionLink.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  settingsActionRow(
                    label: Text(
                      rcInfo.companionLink,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            fontFamily: kCodeFontFamily,
                            color: scheme.onSurfaceVariant,
                          ),
                    ),
                    action: TextButton(
                      onPressed: () {
                        Clipboard.setData(
                          ClipboardData(text: rcInfo.companionLink),
                        );
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Remote Control link copied'),
                            duration: Duration(seconds: 2),
                          ),
                        );
                      },
                      child: const Text('Copy link'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildNotifications(BuildContext context) {
    final isLinux = defaultTargetPlatform == TargetPlatform.linux;
    return [
      const SettingsHeading('Notifications'),
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: 'Notification settings',
            subtitle: isLinux
                ? 'Manage notification preferences in your desktop environment settings.'
                : 'Open your operating system\'s notification preferences.',
            action: isLinux
                ? const SizedBox.shrink()
                : FilledButton.tonal(
                    onPressed: ctrl.openSystemNotificationSettings,
                    child: const Text(
                      'Open System Preferences',
                      textAlign: TextAlign.center,
                    ),
                  ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildWsl(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return [
      const SettingsHeading(
        'Windows Subsystem for Linux',
        subtitle: 'Detected local WSL distributions on this machine.',
      ),
      SettingsGroup(
        children: [
          if (ctrl.wslDistros.isEmpty)
            SettingsTile(
              child: settingsActionRow(
                label: Text(
                  'No WSL distributions detected.',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
                action: TextButton(
                  onPressed: ctrl.refreshWslDistros,
                  child: const Text('Refresh'),
                ),
              ),
            )
          else
            for (final distro in ctrl.wslDistros)
              SettingsTile(
                child: settingsActionRow(
                  label: Text(
                    distro,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  action: Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      TextButton(
                        onPressed: () => ctrl.openWslFiles(distro),
                        child: const Text('Files'),
                      ),
                      FilledButton.tonal(
                        onPressed: () => ctrl.openWslTerminal(distro),
                        child: const Text('Open Terminal'),
                      ),
                    ],
                  ),
                ),
              ),
        ],
      ),
    ];
  }

  Widget _buildServerStatus(BuildContext context) {
    final status = ctrl.serverStatus;
    return settingTile(
      context,
      title: status.isRunning
          ? 'Running on 127.0.0.1:${status.port}'
          : 'Status: ${status.state}',
      subtitle: status.isRunning
          ? 'PID ${status.pid ?? "-"} • ${ctrl.models.length} models • ${ctrl.conversations.length} chats'
          : 'Official standalone Antigravity backend',
      action: status.isRunning
          ? Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              children: [
                TextButton(onPressed: ctrl.stopServer, child: const Text('Stop')),
                FilledButton.tonal(
                  onPressed: ctrl.startServer,
                  child: const Text('Restart'),
                ),
              ],
            )
          : FilledButton(
              onPressed: status.isStarting ? null : ctrl.startServer,
              child: Text(status.isStarting ? 'Starting…' : 'Start'),
            ),
    );
  }

  List<Widget> _buildServerPaths(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final settings = ctrl.settings;
    return [
      SettingsTile(
        onTap: _pickBackendsDir,
        child: settingsActionRow(
          label: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Backends folder',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              Text(
                ctrl.effectiveBackendsFolderPath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      color: scheme.onSurfaceVariant,
                    ),
              ),
            ],
          ),
          action: Wrap(
            spacing: 4,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if ((settings.managedBackendsDir ?? '').trim().isNotEmpty) ...[
                TextButton(
                  onPressed: () => ctrl.updateClientSettings(
                    settings.copyWith(clearManagedBackendsDir: true),
                  ),
                  child: const Text('Reset'),
                ),
              ],
              IconButton(
                tooltip: 'Select folder',
                onPressed: _pickBackendsDir,
                icon: Icon(
                  Icons.folder_open_rounded,
                  size: 20,
                  color: scheme.primary,
                ),
              ),
            ],
          ),
        ),
      ),
      SettingsTile(
        onTap: _pickLsBinary,
        child: settingsActionRow(
          label: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Binary path',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              Text(
                settings.languageServerPath ??
                    ctrl.discoveredBinaryPath ??
                    'Not detected',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily: kCodeFontFamily,
                      color: scheme.onSurfaceVariant,
                    ),
              ),
            ],
          ),
          action: Wrap(
            spacing: 4,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if ((settings.languageServerPath ?? '').trim().isNotEmpty) ...[
                TextButton(
                  onPressed: () => ctrl.updateClientSettings(
                    settings.copyWith(clearLanguageServerPath: true),
                  ),
                  child: const Text('Reset'),
                ),
              ],
              IconButton(
                tooltip: 'Select binary',
                onPressed: _pickLsBinary,
                icon: Icon(
                  Icons.folder_open_rounded,
                  size: 20,
                  color: scheme.primary,
                ),
              ),
            ],
          ),
        ),
      ),
      switchTile(
        context,
        title: 'Region fix (experimental)',
        subtitle: _alphaGateSubtitle(ctrl, settings),
        value: ctrl.alphaGateState != 'read_only' && ctrl.effectiveAlphaOverride,
        onChanged: ctrl.alphaGateState == 'read_only' ? null : ctrl.setAlphaChannelOverride,
      ),
    ];
  }

  String _alphaGateSubtitle(AgyController ctrl, ClientSettings settings) {
    final actionVerb = ctrl.serverStatus.isRunning ? 'restart' : 'start';
    final binaryName = defaultTargetPlatform == TargetPlatform.windows
        ? 'language_server.exe'
        : 'language_server';
    return switch (ctrl.alphaGateState) {
      'read_only' =>
        'Unavailable in this build. Repultion leaves the server executable unchanged.',
      'patched' when !ctrl.alphaGateCanRestore =>
        'Active on disk (1) — patched externally without backup; switch to a clean version to revert to 0.',
      'patched' when settings.alphaChannelOverride =>
        'Active on disk (1) — turn off and $actionVerb server to restore original (0).',
      'patched' =>
        'Patched on disk (1) — $actionVerb server to restore original (0).',
      'unpatched' when settings.alphaChannelOverride =>
        'Inactive on disk (0) — $actionVerb server to apply region fix (1).',
      'unpatched' =>
        'Inactive on disk (0) — applies region fix (1) to $binaryName before launch.',
      _ =>
        'Region fix pattern not found on current $binaryName.',
    };
  }

  List<Widget> _buildVersionAndLogs(BuildContext context) {
    return [
      const SettingsHeading('Version & Updates'),
      _AppUpdateVersionGroup(ctrl),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: () =>
              setState(() => draft.showAdvancedLogs = !draft.showAdvancedLogs),
          icon: Icon(
            draft.showAdvancedLogs
                ? Icons.keyboard_arrow_down_rounded
                : Icons.chevron_right_rounded,
            size: 18,
          ),
          label: Text('Advanced Settings (${ctrl.logs.length} logs)'),
        ),
      ),
      AgyAnimatedSize(
        alignment: AlignmentDirectional.topStart,
        duration: ExpressiveMotion.durationFast,
        curve: ExpressiveMotion.emphasizedDecelerate,
        child: draft.showAdvancedLogs
            ? Padding(
                padding: const EdgeInsets.only(top: 6),
                child: logsCard(context, ctrl, SettingsPageId.application),
              )
            : const SizedBox.shrink(),
      ),
    ];
  }

  Future<void> _pickLsBinary() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: 'Select language_server binary',
    );
    final path = files.isNotEmpty ? files.first.path : null;
    if (path != null && path.isNotEmpty) {
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(languageServerPath: path),
      );
    }
  }

  Future<void> _pickBackendsDir() async {
    // ignore: deprecated_member_use
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: 'Select folder for downloaded language_server versions',
    );
    if (dir != null && dir.trim().isNotEmpty) {
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(managedBackendsDir: dir.trim()),
      );
    }
  }

  Future<void> _loadSshHosts() async {
    final home =
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        '';
    var hosts = const <String>[];
    if (home.isNotEmpty) {
      final cfg = File(
        '$home${Platform.pathSeparator}.ssh${Platform.pathSeparator}config',
      );
      try {
        if (await cfg.exists()) {
          hosts = parseSshConfigHosts(await cfg.readAsString());
        }
      } catch (e) {
        reportCaughtError('SSH_CONFIG', e, null, 'DEBUG');
      }
    }
    if (mounted) setState(() => _sshHosts = hosts);
  }

  Future<void> _launchSshSession(BuildContext context, String host) async {
    final trimmed = host.trim();
    if (trimmed.isEmpty) return;
    final candidates = buildSshLaunchCandidates(
      trimmed,
      environment: Platform.environment,
    );
    if (candidates.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Invalid SSH host or destination.')),
        );
      }
      return;
    }
    ProcessException? lastProcessError;
    ProcessException? lastNonEnoentError;
    for (final cmd in candidates) {
      try {
        await Process.start(
          cmd.executable,
          cmd.arguments,
          mode: ProcessStartMode.detached,
        );
        return;
      } on ProcessException catch (e) {
        lastProcessError = e;
        if (e.errorCode != 2) {
          lastNonEnoentError = e;
        }
        reportCaughtError('SSH_LAUNCH', e, null, 'DEBUG');
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('SSH launch failed: $e')),
          );
        }
        return;
      }
    }
    if (context.mounted) {
      final message = lastNonEnoentError != null
          ? 'SSH launch failed (${lastNonEnoentError.executable}): ${lastNonEnoentError.message}'
          : (defaultTargetPlatform == TargetPlatform.linux
                ? kMissingLinuxTerminalMessage
                : 'SSH launch failed: $lastProcessError');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    }
  }

  Widget _buildSshHostsGroup(
    BuildContext context,
    AgyController ctrl,
    ColorScheme scheme,
  ) {
    final hosts = _sshHosts ?? const [];
    final hostsLabel = _sshHosts == null
        ? 'Loading SSH hosts…'
        : hosts.isEmpty
        ? 'No hosts in ~/.ssh/config'
        : hosts.length > 8
        ? 'Showing 8 of ${hosts.length} SSH hosts configured'
        : '${hosts.length} SSH host${hosts.length == 1 ? '' : 's'} configured';
    return SettingsGroup(
      children: [
        SettingsTile(
          child: settingsActionRow(
            label: Text(
              hostsLabel,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
            ),
            action: FilledButton.tonalIcon(
              onPressed: () async {
                final hostCtrl = TextEditingController();
                final target = await showManagedDialog<String>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Connect over SSH'),
                    content: TextField(
                      controller: hostCtrl,
                      autofocus: true,
                      decoration: agyFieldDecoration(ctx, hintText: 'dev@192.168.1.10').copyWith(
                        labelText: 'Host or user@hostname',
                      ),
                      onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(),
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.of(ctx).pop(hostCtrl.text.trim()),
                        child: const Text('Connect'),
                      ),
                    ],
                  ),
                );
                hostCtrl.dispose();
                if (target != null && target.isNotEmpty && context.mounted) {
                  await _launchSshSession(context, target);
                }
              },
              icon: const Icon(Icons.terminal_rounded, size: 15),
              label: const Text('Connect host…'),
            ),
          ),
        ),
        for (final host in hosts.take(8))
          SettingsTile(
            child: settingsActionRow(
              label: Row(
                children: [
                  Icon(Icons.dns_outlined, size: 16, color: scheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      host,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            fontFamily: kCodeFontFamily,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                ],
              ),
              action: FilledButton.tonal(
                onPressed: () => _launchSshSession(context, host),
                child: const Text('SSH'),
              ),
            ),
          ),
      ],
    );
  }
}

class _AppUpdateVersionGroup extends StatelessWidget {
  const _AppUpdateVersionGroup(this.ctrl);

  final AgyController ctrl;

  @override
  Widget build(BuildContext context) {
    final updater = ctrl.appUpdater;
    return ListenableBuilder(
      listenable: updater,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final textTheme = Theme.of(context).textTheme;
        final reduceMotion = MediaQuery.disableAnimationsOf(context);
        final state = updater.state;
        final result = state.result;
        final version = state.currentVersion.isNotEmpty
            ? state.currentVersion
            : kRepultionAppVersion;

        final String statusText;
        final Color? statusColor;
        switch (state.phase) {
          case AppUpdatePhase.checking:
            statusText = 'Checking for updates…';
            statusColor = scheme.onSurfaceVariant;
          case AppUpdatePhase.upToDate:
            statusText = 'Up to date';
            statusColor = scheme.primary;
          case AppUpdatePhase.available:
            statusText = result != null && result.latestVersion.isNotEmpty
                ? 'Update v${result.latestVersion} available'
                : 'Update available';
            statusColor = scheme.primary;
          case AppUpdatePhase.downloading:
          case AppUpdatePhase.verifying:
          case AppUpdatePhase.applying:
            statusText = state.stageMessage.isNotEmpty
                ? state.stageMessage
                : 'Updating Repultion…';
            statusColor = scheme.primary;
          case AppUpdatePhase.error:
            statusText = state.errorMessage ?? 'Update check failed';
            statusColor = scheme.error;
          case AppUpdatePhase.idle:
            statusText = 'Automatic desktop updates from GitHub Releases.';
            statusColor = null;
        }

        final metaParts = result == null
            ? const <String>[]
            : <String>[
                result.installKindLabel,
                if (result.formattedSize.isNotEmpty) result.formattedSize,
                if (state.isSkipped) 'Skipped',
              ];

        return SettingsGroup(
          children: [
            SettingsTile(
              child: settingsActionRow(
                label: settingLabel(
                  context,
                  'Repultion v$version',
                  statusText,
                  subtitleColor: statusColor,
                ),
                action: FilledButton.tonalIcon(
                  key: const ValueKey('settings_check_app_updates_button'),
                  onPressed: (state.isChecking || state.isBusy)
                      ? null
                      : () => unawaited(updater.checkForUpdates(force: true)),
                  icon: state.isChecking
                      ? (reduceMotion
                            ? const Icon(Icons.hourglass_top_rounded, size: 16)
                            : const SizedBox.square(
                                dimension: 14,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ))
                      : const Icon(Icons.refresh_rounded, size: 16),
                  label: Text(
                    state.isChecking ? 'Checking…' : 'Check for updates',
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
            if (state.hasUpdate && result != null)
              SettingsTile(
                color: scheme.secondaryContainer.withValues(alpha: 0.72),
                onTap: () => showAppUpdateDialog(context, updater),
                child: KeyedSubtree(
                  key: const ValueKey('settings_app_update_card'),
                  child: settingsActionRow(
                    label: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Repultion v$version → v${result.latestVersion}',
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onSecondaryContainer,
                          ),
                        ),
                        if (metaParts.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            metaParts.join(' · '),
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSecondaryContainer.withValues(
                                alpha: 0.8,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    action: Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        TextButton(
                          onPressed: () => showAppUpdateDialog(context, updater),
                          child: const Text('View notes'),
                        ),
                        FilledButton.icon(
                          key: const ValueKey('settings_open_app_update_button'),
                          onPressed: () => showAppUpdateDialog(context, updater),
                          icon: Icon(
                            result.openInBrowser
                                ? Icons.open_in_new_rounded
                                : Icons.download_rounded,
                            size: 16,
                          ),
                          label: Text(
                            result.openInBrowser ? 'Open release' : 'Update',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _BackendUpdateSettings extends StatefulWidget {
  const _BackendUpdateSettings(this.controller, this.draft);

  final AgyController controller;
  final ApplicationDraft draft;

  @override
  State<_BackendUpdateSettings> createState() => _BackendUpdateSettingsState();
}

class _BackendUpdateSettingsState extends State<_BackendUpdateSettings> {
  AgyController get ctrl => widget.controller;
  ApplicationDraft get draft => widget.draft;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: ctrl.serverChanges,
    builder: (context, _) => buildContent(context),
  );

  Widget buildContent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final upd = ctrl.backendUpdateStatus;
    final textTheme = Theme.of(context).textTheme;

    final String title;
    if (upd.updateAvailable) {
      title = upd.currentVersion.isNotEmpty
          ? 'Backend update available: v${upd.currentVersion} → v${upd.latestVersion}'
          : 'Backend update available: v${upd.latestVersion}';
    } else if (upd.hasError) {
      title = 'Update check failed';
    } else if (upd.isUpToDate) {
      title = 'Backend up to date (v${upd.currentVersion})';
    } else if (upd.checked && upd.latestVersion.isNotEmpty) {
      title = 'Latest Antigravity release: v${upd.latestVersion}';
    } else if (upd.currentVersion.isNotEmpty) {
      title = 'language_server v${upd.currentVersion}';
    } else {
      title = 'Backend updates & versions';
    }

    final String subtitle;
    if (upd.message.isNotEmpty) {
      subtitle = upd.message;
    } else if (upd.updateAvailable) {
      subtitle = upd.releaseDate.isNotEmpty
          ? 'Released ${upd.releaseDate}. Standalone language_server extraction (no Electron app).'
          : 'Standalone language_server extraction (no Electron app).';
    } else {
      subtitle = 'Select any version to extract only language_server, or switch installed binaries.';
    }

    // Build deduplicated selectable version list (installed + top 25 releases).
    final versionSet = <String>{};
    final versions = <String>[];
    for (final b in upd.installedBackends) {
      if (b.version.isNotEmpty && versionSet.add(b.version)) {
        versions.add(b.version);
      }
    }
    var addedReleases = 0;
    for (final r in upd.releases) {
      if (r.version.isEmpty) continue;
      if (versionSet.add(r.version)) {
        versions.add(r.version);
        addedReleases++;
        if (addedReleases >= 25) break;
      }
    }
    versions.sort((a, b) => compareSemver(b, a));

    String? selected = draft.selectedBackendVersion;
    if (selected == null || !versions.contains(selected)) {
      if (upd.updateAvailable && versions.contains(upd.latestVersion)) {
        selected = upd.latestVersion;
      } else if (upd.currentVersion.isNotEmpty && versions.contains(upd.currentVersion)) {
        selected = upd.currentVersion;
      } else if (versions.isNotEmpty) {
        selected = versions.first;
      } else {
        selected = null;
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        settingsActionRow(
          label: settingLabel(
            context,
            title,
            subtitle,
            subtitleColor: upd.hasError ? scheme.error : null,
          ),
          action: FilledButton.tonal(
            onPressed: ctrl.checkingBackendUpdates
                ? null
                : () => ctrl.checkBackendUpdates(),
            child: Text(
              ctrl.checkingBackendUpdates ? 'Checking…' : 'Check updates',
              textAlign: TextAlign.center,
            ),
          ),
        ),
        if (versions.isNotEmpty && selected != null) ...[
          const SizedBox(height: 12),
          _buildVersionActions(context, versions, selected),
          if (defaultTargetPlatform == TargetPlatform.linux &&
              !(upd.releaseByVersion(selected)?.hasPackageSha256 ?? false)) ...[
            const SizedBox(height: 6),
            Text(
              'Linux check: format check only (no package hash in feed).',
              style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ],
        if (ctrl.lastError case final error?
            when error.startsWith('Cannot reinstall ') ||
                error.startsWith('Failed to reinstall ')) ...[
          const SizedBox(height: 8),
          Text(error, style: textTheme.bodySmall?.copyWith(color: scheme.error)),
        ],
        if (ctrl.applyingBackendUpdate && ctrl.backendInstallStage.isNotEmpty) ...[
          const SizedBox(height: 10),
          LinearProgressIndicator(
            value: ctrl.backendInstallProgress,
            borderRadius: BorderRadius.circular(4),
          ),
          const SizedBox(height: 4),
          Text(
            ctrl.backendInstallStage,
            style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
        if (selected != null) ..._buildChangelog(context, selected),
      ],
    );
  }

  Widget _buildVersionActions(
    BuildContext context,
    List<String> versions,
    String selected,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final upd = ctrl.backendUpdateStatus;
    final textTheme = Theme.of(context).textTheme;
    final selectedRelease = upd.releaseByVersion(selected);
    final selectedInstalled = upd.installedByVersion(selected);
    final needsReinstall = upd.installedBackends.any(
      (installed) =>
          installed.version == selected && ctrl.backendNeedsReinstall(installed),
    );
    final isSelectedActive =
        upd.currentVersion.isNotEmpty &&
        compareSemver(selected, upd.currentVersion) == 0;
    return settingsActionRow(
      gap: 8,
      label: Container(
        constraints: const BoxConstraints(minHeight: 34),
        alignment: AlignmentDirectional.centerStart,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(8),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<String>(
            isDense: true,
            value: selected,
            isExpanded: true,
            menuMaxHeight: 300,
            borderRadius: BorderRadius.circular(14),
            dropdownColor: scheme.surfaceContainerHigh,
            style: textTheme.bodyMedium?.copyWith(color: scheme.onSurface),
            items: versions.map((ver) {
              final rel = upd.releaseByVersion(ver);
              final inst = upd.installedByVersion(ver);
              final tags = <String>[];
              if (upd.currentVersion.isNotEmpty &&
                  compareSemver(ver, upd.currentVersion) == 0) {
                tags.add('Active');
              }
              if (upd.latestVersion.isNotEmpty &&
                  compareSemver(ver, upd.latestVersion) == 0) {
                tags.add('Latest');
              }
              if (inst != null) {
                tags.add(
                  inst.source == 'managed' ? 'Standalone' : 'Installed',
                );
              }
              final dateSuffix = (rel != null && rel.date.isNotEmpty)
                  ? ' · ${rel.date}'
                  : '';
              final tagSuffix = tags.isNotEmpty
                  ? ' (${tags.join(', ')})'
                  : '';
              return DropdownMenuItem<String>(
                value: ver,
                child: Text(
                  'v$ver$tagSuffix$dateSuffix',
                  overflow: TextOverflow.ellipsis,
                ),
              );
            }).toList(),
            onChanged: ctrl.applyingBackendUpdate
                ? null
                : (val) {
                    if (val != null) {
                      setState(() => draft.selectedBackendVersion = val);
                    }
                  },
          ),
        ),
      ),
      action: Wrap(
        spacing: 4,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (needsReinstall)
            FilledButton.tonal(
              onPressed: ctrl.applyingBackendUpdate
                  ? null
                  : () => ctrl.reinstallBackendVersion(selected),
              child: Text('Reinstall v$selected'),
            )
          else if (isSelectedActive)
            FilledButton.tonal(onPressed: null, child: const Text('Active'))
          else if (selectedInstalled != null)
            FilledButton.tonal(
              onPressed: ctrl.applyingBackendUpdate
                  ? null
                  : () => ctrl.switchBackendBinary(selectedInstalled.binaryPath),
              child: Text('Switch to v$selected'),
            )
          else if (selectedRelease != null && selectedRelease.canDirectInstall)
            FilledButton(
              onPressed: ctrl.applyingBackendUpdate
                  ? null
                  : () => ctrl.installAndSwitchBackendVersion(selectedRelease),
              child: Text(
                ctrl.applyingBackendUpdate &&
                        ctrl.installingBackendVersion == selected
                    ? 'Installing…'
                    : 'Install v$selected',
              ),
            )
          else
            FilledButton.tonal(
              onPressed: ctrl.checkingBackendUpdates
                  ? null
                  : () => ctrl.checkBackendUpdates(),
              child: const Text('Load packages'),
            ),
        ],
      ),
    );
  }

  List<Widget> _buildChangelog(BuildContext context, String selected) {
    final scheme = Theme.of(context).colorScheme;
    final upd = ctrl.backendUpdateStatus;
    final textTheme = Theme.of(context).textTheme;
    final changelogItems = upd.releases.isEmpty
        ? const <HubReleaseInfo>[]
        : changelogBetweenVersions(upd.releases, upd.currentVersion, selected);
    if (changelogItems.isEmpty) return const [];
    final isDowngrade =
        upd.currentVersion.isNotEmpty &&
        compareSemver(selected, upd.currentVersion) < 0;
    return [
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => setState(
                () => draft.showBackendChangelog = !draft.showBackendChangelog,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Icon(
                      draft.showBackendChangelog
                          ? Icons.expand_more_rounded
                          : Icons.chevron_right_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        upd.currentVersion.isNotEmpty &&
                                compareSemver(upd.currentVersion, selected) != 0
                            ? (isDowngrade
                                  ? 'Changes between v$selected and v${upd.currentVersion} (${changelogItems.length} ${changelogItems.length == 1 ? 'release' : 'releases'})'
                                  : 'Changelog: v${upd.currentVersion} → v$selected (${changelogItems.length} ${changelogItems.length == 1 ? 'release' : 'releases'})')
                            : 'Changelog: v$selected',
                        style: textTheme.labelLarge?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (upd.changelogUrl.isNotEmpty)
            TextButton(
              onPressed: ctrl.openBackendChangelog,
              child: const Text('Open on web'),
            ),
        ],
      ),
      if (draft.showBackendChangelog) ...[
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 320),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(14),
          ),
          child: SingleChildScrollView(
            key: PageStorageKey(('changelog', selected)),
            primary: false,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < changelogItems.length; i++) ...[
                  _buildReleaseChangelogCard(
                    context,
                    changelogItems[i],
                    scheme,
                  ),
                  if (i + 1 < changelogItems.length)
                    Divider(
                      height: 20,
                      color: scheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                ],
              ],
            ),
          ),
        ),
      ],
    ];
  }

  Widget _buildReleaseChangelogCard(
    BuildContext context,
    HubReleaseInfo rel,
    ColorScheme scheme,
  ) {
    final textTheme = Theme.of(context).textTheme;
    final changesLabel = rel.changesSummaryLabel;

    Widget bulletGroup(String heading, List<String> items) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              heading,
              style: textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 3),
            for (final item in items)
              Padding(
                padding: const EdgeInsets.only(bottom: 3, left: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '• ',
                      style: textTheme.bodySmall?.copyWith(color: scheme.primary),
                    ),
                    Expanded(
                      child: SelectableText(
                        item,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              'v${rel.version}',
              style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (rel.date.isNotEmpty)
              Text(
                rel.date,
                style: textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            if (changesLabel.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  changesLabel,
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),
        if (rel.description.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            rel.description,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurface,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
        if (rel.improvements.isNotEmpty)
          bulletGroup('Improvements', rel.improvements),
        if (rel.fixes.isNotEmpty)
          bulletGroup('Fixes', rel.fixes),
        if (rel.patches.isNotEmpty)
          bulletGroup('Patches', rel.patches),
      ],
    );
  }
}
