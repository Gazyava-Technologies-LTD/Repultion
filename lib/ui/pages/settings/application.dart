import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/app_updater.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../../core/update_checker.dart';
import '../../shell/layout.dart' show openFolderLabel;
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
      title: context.tr('Application'),
      subtitle: context.tr('Manage Antigravity app settings.'),
      children: [
        ..._buildGeneral(context),
        ..._buildRemoteControl(context),
        ..._buildNotifications(context),
        if (Platform.isWindows) ..._buildWsl(context),
        SettingsHeading(
          context.tr('Connect over SSH'),
          subtitle: context.tr('Hosts discovered in ~/.ssh/config or connect directly by user@host.'),
        ),
        _buildSshHostsGroup(context, ctrl, scheme),
        SettingsHeading(context.tr('Language Server')),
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
      SettingsHeading(context.tr('General')),
      SettingsGroup(
        children: [
          if (defaultTargetPlatform == TargetPlatform.windows)
            switchTile(
              context,
              title: context.tr('Prevent sleep'),
              subtitle:
                  context.tr('Uses OS sleep lock (SetThreadExecutionState) while Repultion is running.'),
              value: settings.preventSleep,
              onChanged: (v) => ctrl.updateClientSettings(
                settings.copyWith(preventSleep: v),
              ),
            ),
          switchTile(
            context,
            title: context.tr('Auto-start language_server'),
            subtitle: context.tr('Start the local Antigravity backend automatically on launch.'),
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
      SettingsHeading(context.tr('Remote Control')),
      SettingsGroup(
        children: [
          switchTile(
            context,
            title: context.tr('Enable Remote Control'),
            subtitle:
                context.tr('Work with local agents from another device (persisted in config.json).'),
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
                  context.tr('Device name'),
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
                    child: Text(context.tr('Save')),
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
                          SnackBar(
                            content: Text(context.tr('Remote Control link copied')),
                            duration: Duration(seconds: 2),
                          ),
                        );
                      },
                      child: Text(context.tr('Copy link')),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                settingsActionRow(
                  label: Text(
                    ctrl.remoteControlPairing?.pairingCode.isNotEmpty == true
                        ? context.tr('Pairing code: {0}', [
                            ctrl.remoteControlPairing!.pairingCode,
                          ])
                        : context.tr('Pair a companion device'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontFamily:
                          ctrl.remoteControlPairing?.pairingCode.isNotEmpty ==
                              true
                          ? kCodeFontFamily
                          : null,
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  action: Wrap(
                    spacing: 6,
                    children: [
                      if (ctrl.remoteControlPairing?.pairingCode.isNotEmpty ==
                          true)
                        TextButton(
                          onPressed: () {
                            final text = ctrl
                                .remoteControlPairing!
                                .pairingLink
                                .isNotEmpty
                                ? ctrl.remoteControlPairing!.pairingLink
                                : ctrl.remoteControlPairing!.pairingCode;
                            Clipboard.setData(ClipboardData(text: text));
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  context.tr('Pairing code copied'),
                                ),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          },
                          child: Text(context.tr('Copy')),
                        ),
                      FilledButton.tonal(
                        onPressed: ctrl.mintingRemoteControlPairing
                            ? null
                            : () => unawaited(
                                ctrl.mintRemoteControlPairingSecret(),
                              ),
                        child: Text(
                          ctrl.remoteControlPairing == null
                              ? context.tr('Generate pairing code')
                              : context.tr('Refresh'),
                        ),
                      ),
                    ],
                  ),
                ),
                if (ctrl.remoteControlSessions.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    context.tr('Connected devices ({0})', [
                      ctrl.remoteControlSessions.length,
                    ]),
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final session in ctrl.remoteControlSessions)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: settingsActionRow(
                        label: Text(
                          session.displayLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        action: session.clientInstanceId.isNotEmpty
                            ? TextButton(
                                onPressed: () => unawaited(
                                  ctrl.unpairRemoteControlDevice(
                                    session.clientInstanceId,
                                  ),
                                ),
                                child: Text(context.tr('Unpair')),
                              )
                            : const SizedBox.shrink(),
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
      SettingsHeading(context.tr('Notifications')),
      SettingsGroup(
        children: [
          settingTile(
            context,
            title: context.tr('Notification settings'),
            subtitle: isLinux
                ? context.tr('Manage notification preferences in your desktop environment settings.')
                : context.tr('Open your operating system\'s notification preferences.'),
            action: isLinux
                ? const SizedBox.shrink()
                : FilledButton.tonal(
                    onPressed: ctrl.openSystemNotificationSettings,
                    child: Text(
                      context.tr('Open System Preferences'),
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
      SettingsHeading(
        'Windows Subsystem for Linux',
        subtitle: context.tr('Detected local WSL distributions on this machine.'),
      ),
      SettingsGroup(
        children: [
          if (ctrl.wslDistros.isEmpty)
            SettingsTile(
              child: settingsActionRow(
                label: Text(
                  context.tr('No WSL distributions detected.'),
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
                action: TextButton(
                  onPressed: ctrl.refreshWslDistros,
                  child: Text(context.tr('Refresh')),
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
                        child: Text(context.tr('Files')),
                      ),
                      FilledButton.tonal(
                        onPressed: () => ctrl.openWslTerminal(distro),
                        child: Text(context.tr('Open Terminal')),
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
          ? context.tr('Running on 127.0.0.1:{0}', [status.port])
          : context.tr('Status: {0}', [context.tr(status.state)]),
      subtitle: status.isRunning
          ? context.tr('PID {0} • {1} models • {2} chats', [status.pid ?? "-", ctrl.models.length, ctrl.conversations.length])
          : context.tr('Official standalone Antigravity backend'),
      action: status.isRunning
          ? Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              children: [
                TextButton(onPressed: ctrl.stopServer, child: Text(context.tr('Stop'))),
                FilledButton.tonal(
                  onPressed: ctrl.startServer,
                  child: Text(context.tr('Restart')),
                ),
              ],
            )
          : FilledButton(
              onPressed: status.isStarting ? null : ctrl.startServer,
              child: Text(status.isStarting ? context.tr('Starting…') : context.tr('Start')),
            ),
    );
  }

  Future<void> _revealPath(String fsPath, {required bool isDirectory}) async {
    var target = fsPath.trim();
    if (target.isEmpty) return;
    try {
      var openAsDir = isDirectory;
      if (isDirectory) {
        var dir = Directory(target);
        if (!await dir.exists()) {
          while (true) {
            final parent = dir.parent;
            if (parent.path == dir.path) break;
            dir = parent;
            if (await dir.exists()) {
              target = dir.path;
              break;
            }
          }
        }
      } else if (!await File(target).exists()) {
        var dir = Directory(target).parent;
        while (true) {
          if (await dir.exists()) {
            target = dir.path;
            openAsDir = true;
            break;
          }
          final parent = dir.parent;
          if (parent.path == dir.path) break;
          dir = parent;
        }
      }
      await revealPathInFileManager(target, isDirectory: openAsDir);
    } catch (e, st) {
      reportCaughtError('REVEAL_FILE', e, st);
    }
  }

  List<Widget> _buildServerPaths(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final settings = ctrl.settings;
    final backendsPath = ctrl.effectiveBackendsFolderPath.trim();
    final effectiveBinaryPath =
        (settings.languageServerPath ?? ctrl.discoveredBinaryPath ?? '').trim();
    return [
      SettingsTile(
        onTap: _pickBackendsDir,
        child: settingsActionRow(
          label: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.tr('Backends folder'),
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
                  child: Text(context.tr('Reset')),
                ),
              ],
              IconButton(
                key: const ValueKey('btn_open_backends_folder'),
                tooltip: context.tr(openFolderLabel()),
                onPressed: backendsPath.isNotEmpty
                    ? () => _revealPath(backendsPath, isDirectory: true)
                    : null,
                icon: Icon(
                  Symbols.open_in_new_rounded,
                  size: 18,
                  color: backendsPath.isNotEmpty
                      ? scheme.onSurfaceVariant
                      : scheme.onSurface.withValues(alpha: 0.38),
                ),
              ),
              IconButton(
                tooltip: context.tr('Select folder'),
                onPressed: _pickBackendsDir,
                icon: Icon(
                  Symbols.folder_open_rounded,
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
                context.tr('Binary path'),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              Text(
                effectiveBinaryPath.isNotEmpty
                    ? effectiveBinaryPath
                    : context.tr('Not detected'),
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
                  child: Text(context.tr('Reset')),
                ),
              ],
              IconButton(
                key: const ValueKey('btn_reveal_binary_path'),
                tooltip: context.tr('Reveal in folder'),
                onPressed: effectiveBinaryPath.isNotEmpty
                    ? () => _revealPath(effectiveBinaryPath, isDirectory: false)
                    : null,
                icon: Icon(
                  Symbols.open_in_new_rounded,
                  size: 18,
                  color: effectiveBinaryPath.isNotEmpty
                      ? scheme.onSurfaceVariant
                      : scheme.onSurface.withValues(alpha: 0.38),
                ),
              ),
              IconButton(
                tooltip: context.tr('Select binary'),
                onPressed: _pickLsBinary,
                icon: Icon(
                  Symbols.folder_open_rounded,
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
        title: context.tr('Region fix (experimental)'),
        subtitle: _alphaGateSubtitle(ctrl, settings),
        value: ctrl.alphaGateState != 'read_only' && ctrl.effectiveAlphaOverride,
        onChanged: ctrl.alphaGateState == 'read_only' ? null : ctrl.setAlphaChannelOverride,
      ),
    ];
  }

  String _alphaGateSubtitle(AgyController ctrl, ClientSettings settings) {
    final actionVerb = ctrl.serverStatus.isRunning ? context.tr('restart') : context.tr('start');
    final binaryName = defaultTargetPlatform == TargetPlatform.windows
        ? 'language_server.exe'
        : 'language_server';
    return switch (ctrl.alphaGateState) {
      'read_only' =>
        context.tr('Unavailable in this build. Repultion leaves the server executable unchanged.'),
      'patched' when !ctrl.alphaGateCanRestore =>
        context.tr('Active on disk (1) — patched externally without backup; switch to a clean version to revert to 0.'),
      'patched' when settings.alphaChannelOverride =>
        context.tr('Active on disk (1) — turn off and {0} server to restore original (0).', [actionVerb]),
      'patched' =>
        context.tr('Patched on disk (1) — {0} server to restore original (0).', [actionVerb]),
      'unpatched' when settings.alphaChannelOverride =>
        context.tr('Inactive on disk (0) — {0} server to apply region fix (1).', [actionVerb]),
      'unpatched' =>
        context.tr('Inactive on disk (0) — applies region fix (1) to {0} before launch.', [binaryName]),
      _ =>
        context.tr('Region fix pattern not found on current {0}.', [binaryName]),
    };
  }

  List<Widget> _buildVersionAndLogs(BuildContext context) {
    return [
      SettingsHeading(context.tr('Version & Updates')),
      _AppUpdateVersionGroup(ctrl),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: () =>
              setState(() => draft.showAdvancedLogs = !draft.showAdvancedLogs),
          icon: Icon(
            draft.showAdvancedLogs
                ? Symbols.keyboard_arrow_down_rounded
                : Symbols.chevron_right_rounded,
            size: 18,
          ),
          label: Text(context.tr('Advanced Settings ({0} logs)', [ctrl.logs.length])),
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
      dialogTitle: context.tr('Select language_server binary'),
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
      dialogTitle: context.tr('Select folder for downloaded language_server versions'),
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

  Future<void> _launchSshSession(
    BuildContext context,
    String host, {
    String? identityFile,
  }) async {
    final trimmed = host.trim();
    if (trimmed.isEmpty) return;
    final candidates = buildSshLaunchCandidates(
      trimmed,
      identityFile: identityFile,
      environment: Platform.environment,
    );
    if (candidates.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.tr('Invalid SSH host or key path.')),
          ),
        );
      }
      return;
    }
    ProcessException? lastProcessError;
    ProcessException? lastNonEnoentError;
    for (final cmd in candidates) {
      try {
        await startDetachedProcess(cmd.executable, cmd.arguments);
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
            SnackBar(content: Text(context.tr('SSH launch failed: {0}', [e]))),
          );
        }
        return;
      }
    }
    if (context.mounted) {
      final message = lastNonEnoentError != null
          ? context.tr('SSH launch failed ({0}): {1}', [lastNonEnoentError.executable, lastNonEnoentError.message])
          : (defaultTargetPlatform == TargetPlatform.linux
                ? context.tr(kMissingLinuxTerminalMessage)
                : context.tr('SSH launch failed: {0}', [lastProcessError]));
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
        ? context.tr('Loading SSH hosts…')
        : hosts.isEmpty
        ? context.tr('No hosts in ~/.ssh/config')
        : hosts.length > 8
        ? context.tr('Showing 8 of {0} SSH hosts configured', [hosts.length])
        : context.tr(hosts.length == 1 ? '{0} SSH host configured' : '{0} SSH hosts configured', [hosts.length]);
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
                String? pickedKey;
                final home =
                    Platform.environment['USERPROFILE'] ??
                    Platform.environment['HOME'] ??
                    '';
                final result = await showManagedDialog<({String host, String? key})>(
                  context: context,
                  builder: (ctx) => StatefulBuilder(
                    builder: (ctx, setDialogState) => AlertDialog(
                      title: Text(ctx.tr('Connect over SSH')),
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: hostCtrl,
                            autofocus: true,
                            decoration: agyFieldDecoration(
                              ctx,
                              hintText: 'dev@192.168.1.10',
                            ).copyWith(
                              labelText: ctx.tr('Host or user@hostname'),
                            ),
                            onSubmitted: (v) => Navigator.of(ctx).pop((
                              host: v.trim(),
                              key: pickedKey,
                            )),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Icon(
                                Symbols.key_rounded,
                                size: 16,
                                color: pickedKey != null
                                    ? Theme.of(ctx).colorScheme.primary
                                    : Theme.of(ctx).colorScheme.onSurfaceVariant,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  pickedKey != null
                                      ? sshIdentityFileLabel(pickedKey!)
                                      : ctx.tr('SSH key (optional)'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(ctx).textTheme.bodySmall,
                                ),
                              ),
                              if (pickedKey != null)
                                IconButton(
                                  tooltip: ctx.tr('Clear SSH key'),
                                  visualDensity: VisualDensity.compact,
                                  onPressed: () =>
                                      setDialogState(() => pickedKey = null),
                                  icon: const Icon(
                                    Symbols.close_rounded,
                                    size: 16,
                                  ),
                                ),
                              TextButton.icon(
                                onPressed: () async {
                                  String? sshInitDir;
                                  if (home.isNotEmpty) {
                                    final candidate =
                                        '$home${Platform.pathSeparator}.ssh';
                                    if (await Directory(candidate).exists()) {
                                      sshInitDir = candidate;
                                    }
                                  }
                                  if (!ctx.mounted) return;
                                  final files = await FilePicker.pickFiles(
                                    dialogTitle: ctx.tr(
                                      'Select SSH private key',
                                    ),
                                    initialDirectory: sshInitDir,
                                  );
                                  final path = files.isNotEmpty
                                      ? files.first.path?.trim()
                                      : null;
                                  if (path != null &&
                                      path.isNotEmpty &&
                                      ctx.mounted) {
                                    setDialogState(() => pickedKey = path);
                                  }
                                },
                                icon: const Icon(
                                  Symbols.folder_open_rounded,
                                  size: 15,
                                ),
                                label: Text(ctx.tr('Choose key…')),
                              ),
                            ],
                          ),
                        ],
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.of(ctx).pop(),
                          child: Text(ctx.tr('Cancel')),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.of(ctx).pop((
                            host: hostCtrl.text.trim(),
                            key: pickedKey,
                          )),
                          child: Text(ctx.tr('Connect')),
                        ),
                      ],
                    ),
                  ),
                );
                hostCtrl.dispose();
                if (result != null &&
                    result.host.isNotEmpty &&
                    context.mounted) {
                  await _launchSshSession(
                    context,
                    result.host,
                    identityFile: result.key,
                  );
                }
              },
              icon: const Icon(Symbols.terminal_rounded, size: 15),
              label: Text(context.tr('Connect host…')),
            ),
          ),
        ),
        for (final host in hosts.take(8))
          SettingsTile(
            child: settingsActionRow(
              label: Row(
                children: [
                  Icon(Symbols.dns_rounded, size: 16, color: scheme.primary),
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
            statusText = context.tr('Checking for updates…');
            statusColor = scheme.onSurfaceVariant;
          case AppUpdatePhase.upToDate:
            statusText = context.tr('Up to date');
            statusColor = scheme.primary;
          case AppUpdatePhase.available:
            statusText = result != null && result.latestVersion.isNotEmpty
                ? context.tr('Update v{0} available', [result.latestVersion])
                : context.tr('Update available');
            statusColor = scheme.primary;
          case AppUpdatePhase.downloading:
          case AppUpdatePhase.verifying:
          case AppUpdatePhase.applying:
            statusText = state.stageMessage.isNotEmpty
                ? context.tr(state.stageMessage)
                : context.tr('Updating Repultion…');
            statusColor = scheme.primary;
          case AppUpdatePhase.error:
            statusText = state.errorMessage ?? context.tr('Update check failed');
            statusColor = scheme.error;
          case AppUpdatePhase.idle:
            statusText = context.tr('Automatic desktop updates from GitHub Releases.');
            statusColor = null;
        }

        final metaParts = result == null
            ? const <String>[]
            : <String>[
                context.tr(result.installKindLabel),
                if (result.formattedSize.isNotEmpty) result.formattedSize,
                if (state.isSkipped) context.tr('Skipped'),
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
                      : () async {
                          final res = await updater.checkForUpdates(
                            force: true,
                          );
                          if (context.mounted &&
                              res != null &&
                              res.updateAvailable) {
                            await showAppUpdateDialog(context, updater);
                          }
                        },
                  icon: state.isChecking
                      ? (reduceMotion
                            ? const Icon(Symbols.hourglass_top_rounded, size: 16)
                            : const SizedBox.square(
                                dimension: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  padding: EdgeInsets.zero,
                                ),
                              ))
                      : const Icon(Symbols.refresh_rounded, size: 16),
                  label: Text(
                    state.isChecking ? context.tr('Checking…') : context.tr('Check for updates'),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
            settingTile(
              context,
              title: context.tr('Update prompts'),
              subtitle: context.tr(
                'How often to prompt automatically when a new Repultion release is available.',
              ),
              action: choiceGroup(
                context,
                options: [
                  ('1', context.tr('Daily')),
                  ('3', context.tr('Every 3 days')),
                  ('7', context.tr('Weekly')),
                  ('0', context.tr('Off')),
                ],
                selected: '${state.promptIntervalDays}',
                onSelected: (days) => unawaited(
                  updater.setPromptIntervalDays(int.tryParse(days) ?? 1),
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
                          child: Text(context.tr('View notes')),
                        ),
                        FilledButton.icon(
                          key: const ValueKey('settings_open_app_update_button'),
                          onPressed: () => showAppUpdateDialog(context, updater),
                          icon: Icon(
                            result.openInBrowser
                                ? Symbols.open_in_new_rounded
                                : Symbols.download_rounded,
                            size: 16,
                          ),
                          label: Text(
                            result.openInBrowser ? context.tr('Open release') : context.tr('Update'),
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
          ? context.tr('Backend update available: v{0} → v{1}', [upd.currentVersion, upd.latestVersion])
          : context.tr('Backend update available: v{0}', [upd.latestVersion]);
    } else if (upd.hasError) {
      title = context.tr('Update check failed');
    } else if (upd.isUpToDate) {
      title = context.tr('Backend up to date (v{0})', [upd.currentVersion]);
    } else if (upd.checked && upd.latestVersion.isNotEmpty) {
      title = context.tr('Latest Antigravity release: v{0}', [upd.latestVersion]);
    } else if (upd.currentVersion.isNotEmpty) {
      title = 'language_server v${upd.currentVersion}';
    } else {
      title = context.tr('Backend updates & versions');
    }

    final String subtitle;
    if (upd.message.isNotEmpty) {
      subtitle = upd.message;
    } else if (upd.updateAvailable) {
      subtitle = upd.releaseDate.isNotEmpty
          ? context.tr('Released {0}. Standalone language_server extraction (no Electron app).', [upd.releaseDate])
          : context.tr('Standalone language_server extraction (no Electron app).');
    } else {
      subtitle = context.tr('Select any version to extract only language_server, or switch installed binaries.');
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
              ctrl.checkingBackendUpdates ? context.tr('Checking…') : context.tr('Check updates'),
              textAlign: TextAlign.center,
            ),
          ),
        ),
        if (versions.isNotEmpty && selected != null) ...[
          const SizedBox(height: 12),
          _buildVersionActions(context, versions, selected),
          if (ctrl.deletableManagedBackends.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildUnusedCleanupRow(context, ctrl.deletableManagedBackends),
          ],
          if (defaultTargetPlatform == TargetPlatform.linux &&
              !(upd.releaseByVersion(selected)?.hasPackageSha256 ?? false)) ...[
            const SizedBox(height: 6),
            Text(
              context.tr('Linux check: format check only (no package hash in feed).'),
              style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ],
        if (ctrl.lastError case final error?
            when error.startsWith('Cannot reinstall ') ||
                error.startsWith('Failed to reinstall ') ||
                error.startsWith('Cannot delete ') ||
                error.startsWith('Failed to delete ')) ...[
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
    final busy = ctrl.applyingBackendUpdate || ctrl.isDeletingBackend;
    final canDeleteSelected =
        selectedInstalled != null &&
        ctrl.canDeleteBackendVersion(selectedInstalled);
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
                tags.add(context.tr('Active'));
              }
              if (upd.latestVersion.isNotEmpty &&
                  compareSemver(ver, upd.latestVersion) == 0) {
                tags.add(context.tr('Latest'));
              }
              if (inst != null) {
                final sizeSuffix =
                    inst.source == 'managed' && (inst.sizeBytes ?? 0) > 0
                    ? ' · ${formatByteSize(inst.sizeBytes!)}'
                    : '';
                tags.add(
                  inst.source == 'managed'
                      ? '${context.tr('Standalone')}$sizeSuffix'
                      : context.tr('Installed'),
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
            onChanged: busy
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
              onPressed: busy
                  ? null
                  : () => ctrl.reinstallBackendVersion(selected),
              child: Text(context.tr('Reinstall v{0}', [selected])),
            )
          else if (isSelectedActive)
            FilledButton.tonal(onPressed: null, child: Text(context.tr('Active')))
          else if (selectedInstalled != null)
            FilledButton.tonal(
              onPressed: busy
                  ? null
                  : () => ctrl.switchBackendBinary(selectedInstalled.binaryPath),
              child: Text(context.tr('Switch to v{0}', [selected])),
            )
          else if (selectedRelease != null && selectedRelease.canDirectInstall)
            FilledButton(
              onPressed: busy
                  ? null
                  : () => ctrl.installAndSwitchBackendVersion(selectedRelease),
              child: Text(
                ctrl.applyingBackendUpdate &&
                        ctrl.installingBackendVersion == selected
                    ? context.tr('Installing…')
                    : context.tr('Install v{0}', [selected]),
              ),
            )
          else
            FilledButton.tonal(
              onPressed: ctrl.checkingBackendUpdates || busy
                  ? null
                  : () => ctrl.checkBackendUpdates(),
              child: Text(context.tr('Load packages')),
            ),
          if (canDeleteSelected)
            IconButton(
              key: const ValueKey('btn_delete_backend_version'),
              tooltip: context.tr('Delete v{0}', [selected]),
              visualDensity: VisualDensity.compact,
              onPressed: busy
                  ? null
                  : () => _confirmDeleteBackend(context, selectedInstalled),
              icon: Icon(
                Symbols.delete_rounded,
                size: 18,
                color: busy ? null : scheme.error,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildUnusedCleanupRow(
    BuildContext context,
    List<InstalledBackendVersion> unused,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final busy = ctrl.applyingBackendUpdate || ctrl.isDeletingBackend;
    final totalBytes = unused.fold<int>(
      0,
      (sum, item) => sum + (item.sizeBytes ?? 0),
    );
    final label = totalBytes > 0
        ? context.tr(
            unused.length == 1
                ? '{0} old standalone version ({1})'
                : '{0} old standalone versions ({1})',
            [unused.length, formatByteSize(totalBytes)],
          )
        : context.tr(
            unused.length == 1
                ? '{0} old standalone version'
                : '{0} old standalone versions',
            [unused.length],
          );
    return KeyedSubtree(
      key: const ValueKey('row_cleanup_old_backends'),
      child: settingsActionRow(
        gap: 8,
        label: Text(
          label,
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        action: TextButton.icon(
          key: const ValueKey('btn_cleanup_old_backends'),
          onPressed: busy
              ? null
              : () => _confirmDeleteUnusedBackends(context, unused, totalBytes),
          style: TextButton.styleFrom(
            foregroundColor: scheme.error,
            visualDensity: VisualDensity.compact,
          ),
          icon: const Icon(Symbols.delete_sweep_rounded, size: 17),
          label: Text(
            ctrl.isDeletingBackend
                ? context.tr('Deleting…')
                : context.tr('Clean up'),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDeleteBackend(
    BuildContext context,
    InstalledBackendVersion target,
  ) async {
    final scheme = Theme.of(context).colorScheme;
    final sizeBytes = target.sizeBytes ?? 0;
    final body = sizeBytes > 0
        ? context.tr(
            'This removes the standalone files from disk and frees {0}.',
            [formatByteSize(sizeBytes)],
          )
        : context.tr('This removes the standalone files from disk.');
    final confirmed = await showManagedDialog<bool>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(dCtx.tr('Delete language_server v{0}?', [target.version])),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(dCtx, false),
            child: Text(dCtx.tr('Cancel')),
          ),
          FilledButton(
            key: const ValueKey('btn_confirm_delete_backend'),
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => popRouteOnce(dCtx, true),
            child: Text(dCtx.tr('Delete')),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await ctrl.deleteManagedBackendVersion(target.version);
    }
  }

  Future<void> _confirmDeleteUnusedBackends(
    BuildContext context,
    List<InstalledBackendVersion> targets,
    int totalBytes,
  ) async {
    final scheme = Theme.of(context).colorScheme;
    final intro = totalBytes > 0
        ? context.tr(
            'This removes {0} unused standalone versions from disk and frees {1}:',
            [targets.length, formatByteSize(totalBytes)],
          )
        : context.tr(
            'This removes {0} unused standalone versions from disk:',
            [targets.length],
          );
    final versionsList = targets
        .map(
          (b) => (b.sizeBytes ?? 0) > 0
              ? 'v${b.version} (${formatByteSize(b.sizeBytes!)})'
              : 'v${b.version}',
        )
        .join(', ');
    final confirmed = await showManagedDialog<bool>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(dCtx.tr('Delete old backend versions')),
        content: Text('$intro\n\n$versionsList'),
        actions: [
          TextButton(
            onPressed: () => popRouteOnce(dCtx, false),
            child: Text(dCtx.tr('Cancel')),
          ),
          FilledButton(
            key: const ValueKey('btn_confirm_cleanup_backends'),
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => popRouteOnce(dCtx, true),
            child: Text(dCtx.tr('Delete all')),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await ctrl.deleteUnusedManagedBackends();
    }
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
                          ? Symbols.expand_more_rounded
                          : Symbols.chevron_right_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        upd.currentVersion.isNotEmpty &&
                                compareSemver(upd.currentVersion, selected) != 0
                            ? (isDowngrade
                                  ? context.tr(changelogItems.length == 1 ? 'Changes between v{0} and v{1} ({2} release)' : 'Changes between v{0} and v{1} ({2} releases)', [selected, upd.currentVersion, changelogItems.length])
                                  : context.tr(changelogItems.length == 1 ? 'Changelog: v{0} → v{1} ({2} release)' : 'Changelog: v{0} → v{1} ({2} releases)', [upd.currentVersion, selected, changelogItems.length]))
                            : context.tr('Changelog: v{0}', [selected]),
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
              child: Text(context.tr('Open on web')),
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
          bulletGroup(context.tr('Improvements'), rel.improvements),
        if (rel.fixes.isNotEmpty)
          bulletGroup(context.tr('Fixes'), rel.fixes),
        if (rel.patches.isNotEmpty)
          bulletGroup(context.tr('Patches'), rel.patches),
      ],
    );
  }
}
