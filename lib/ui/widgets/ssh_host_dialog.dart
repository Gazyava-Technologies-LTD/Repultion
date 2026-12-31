import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import '../theme.dart' show agyFieldDecoration;
import 'dialog_lifecycle.dart';

Future<String?> _pickSshIdentityFile(BuildContext context) async {
  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '';
  String? initialDir;
  if (home.isNotEmpty) {
    final sshDir = '$home${Platform.pathSeparator}.ssh';
    if (await Directory(sshDir).exists()) {
      initialDir = sshDir;
    }
  }
  if (!context.mounted) return null;
  final files = await FilePicker.pickFiles(
    dialogTitle: context.tr('Select SSH private key'),
    initialDirectory: initialDir,
  );
  final path = files.isNotEmpty ? files.first.path?.trim() : null;
  return (path != null && path.isNotEmpty) ? path : null;
}

/// Opens the Antigravity 2.0 `Connect to SSH Host` dialog.
/// Returns the connected `remoteId` if a host was connected or selected.
Future<String?> showSshHostConnectDialog(
  BuildContext context,
  AgyController controller, {
  String? initialHost,
  bool autoConnect = false,
  Future<String?> Function()? onPickKeyFile,
}) {
  return showManagedDialog<String?>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => _SshHostConnectDialog(
      controller: controller,
      initialHost: initialHost,
      autoConnect: autoConnect,
      onPickKeyFile: onPickKeyFile,
    ),
  );
}

class _SshHostConnectDialog extends StatefulWidget {
  const _SshHostConnectDialog({
    required this.controller,
    this.initialHost,
    this.autoConnect = false,
    this.onPickKeyFile,
  });

  final AgyController controller;
  final String? initialHost;
  final bool autoConnect;
  final Future<String?> Function()? onPickKeyFile;

  @override
  State<_SshHostConnectDialog> createState() => _SshHostConnectDialogState();
}

class _SshHostConnectDialogState extends State<_SshHostConnectDialog> {
  late final TextEditingController _hostCtrl = TextEditingController(
    text: widget.initialHost ?? '',
  );
  final TextEditingController _promptCtrl = TextEditingController();
  final FocusNode _hostFocus = FocusNode();
  final FocusNode _promptFocus = FocusNode();
  String? _identityFile;
  bool _identityFileCleared = false;
  bool _savingHost = false;
  String? _localError;
  bool _showConnectError = true;
  bool _submittingPrompt = false;

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.refreshRemotes());
    if (widget.autoConnect &&
        widget.initialHost != null &&
        widget.initialHost!.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_connectTarget(widget.initialHost!.trim()));
        }
      });
    }
  }

  @override
  void dispose() {
    _hostCtrl.dispose();
    _promptCtrl.dispose();
    _hostFocus.dispose();
    _promptFocus.dispose();
    super.dispose();
  }

  Future<void> _pickKeyFile() async {
    final picked = widget.onPickKeyFile != null
        ? await widget.onPickKeyFile!()
        : await _pickSshIdentityFile(context);
    if (!mounted || picked == null || picked.trim().isEmpty) return;
    final trimmed = picked.trim();
    if (!isValidSshIdentityFilePath(trimmed)) {
      setState(() => _localError = context.tr('Invalid SSH key path.'));
      return;
    }
    setState(() {
      _identityFile = trimmed;
      _identityFileCleared = false;
      _localError = null;
      _showConnectError = false;
    });
  }

  Future<void> _saveHostOnly() async {
    final trimmed = _hostCtrl.text.trim();
    if (trimmed.isEmpty || _savingHost) return;
    if (normalizeSshMultiHop(trimmed) == null) {
      setState(() {
        _localError = context.tr(
          'Enter a valid SSH host (e.g. user@host, host:2222, or an alias from ~/.ssh/config).',
        );
      });
      return;
    }
    setState(() {
      _savingHost = true;
      _localError = null;
    });
    final ok = await widget.controller.saveRemoteHost(
      trimmed,
      identityFile: _identityFile,
      clearIdentityFile: _identityFileCleared,
    );
    if (!mounted) return;
    setState(() {
      _savingHost = false;
      if (!ok) {
        _localError = context.tr('Could not save SSH host.');
      }
    });
  }

  Future<void> _connectTarget(
    String rawHost, {
    String? name,
    String? identityFile,
  }) async {
    final trimmed = rawHost.trim();
    if (trimmed.isEmpty) return;
    if (normalizeSshMultiHop(trimmed) == null) {
      setState(() {
        _localError =
            context.tr('Enter a valid SSH host (e.g. user@host, host:2222, or an alias from ~/.ssh/config).');
      });
      return;
    }
    setState(() {
      _localError = null;
      _showConnectError = true;
    });
    final effectiveKey = (identityFile ?? '').trim().isNotEmpty
        ? identityFile!.trim()
        : _identityFile;
    final clearKey =
        (identityFile ?? '').trim().isEmpty && _identityFileCleared;
    final res = await widget.controller.connectRemote(
      trimmed,
      name: name,
      identityFile: effectiveKey,
      clearIdentityFile: clearKey,
      save: true,
    );
    if (!mounted) return;
    if (res.ok && res.remoteId != null) {
      popRouteOnce(context, res.remoteId);
    } else if (res.error != null) {
      setState(() => _localError = res.error);
    }
  }

  Future<void> _submitPrompt() async {
    if (_submittingPrompt) return;
    setState(() => _submittingPrompt = true);
    final ok = await widget.controller.respondToRemotePrompt(_promptCtrl.text);
    if (!mounted) return;
    _promptCtrl.clear();
    setState(() => _submittingPrompt = false);
    if (!ok && widget.controller.remoteConnectError != null) {
      setState(() => _localError = widget.controller.remoteConnectError);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([ctrl.serverChanges, ctrl.workspaceChanges]),
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final textTheme = Theme.of(context).textTheme;
        final query = _hostCtrl.text.trim().toLowerCase();
        final connected = ctrl.connectedRemotes;
        final available = ctrl.availableRemotes.where((r) {
          if (query.isEmpty) return true;
          return r.displayName.toLowerCase().contains(query) ||
              r.hostTarget.toLowerCase().contains(query) ||
              r.description.toLowerCase().contains(query);
        }).toList();
        final connecting = ctrl.isConnectingRemote;
        final prompt = ctrl.pendingRemotePrompt;
        final error =
            _localError ?? (_showConnectError ? ctrl.remoteConnectError : null);

        final dialog = Dialog(
          insetPadding: const EdgeInsets.all(16),
          constraints: const BoxConstraints(maxWidth: 480),
          backgroundColor: scheme.surfaceContainerHigh,
          surfaceTintColor: Colors.transparent,
          elevation: 6,
          shadowColor: scheme.shadow,
          shape: ExpressiveShape.border(ExpressiveShape.medium),
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Symbols.terminal_rounded,
                      size: 18,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        context.tr('Connect to SSH Host'),
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: context.tr('Refresh hosts'),
                      visualDensity: VisualDensity.compact,
                      onPressed: connecting ? null : ctrl.refreshRemotes,
                      icon: const Icon(Symbols.refresh_rounded, size: 18),
                    ),
                    IconButton(
                      tooltip: context.tr('Close'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Symbols.close_rounded, size: 18),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  context.tr('Select a host from ~/.ssh/config or enter user@host[:port] to run conversations directly over SSH.'),
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _hostCtrl,
                        focusNode: _hostFocus,
                        autofocus: !widget.autoConnect,
                        enabled: !connecting,
                        onChanged: (_) => setState(() {
                          _localError = null;
                          _showConnectError = false;
                        }),
                        onSubmitted: (v) => unawaited(_connectTarget(v)),
                        decoration: agyFieldDecoration(
                          context,
                          hintText: context.tr('user@host or ~/.ssh/config alias…'),
                        ).copyWith(
                          prefixIcon: const Icon(Symbols.dns_rounded, size: 16),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: connecting || _hostCtrl.text.trim().isEmpty
                          ? null
                          : () => unawaited(_connectTarget(_hostCtrl.text)),
                      child: Text(context.tr('Connect')),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainer,
                    borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Symbols.key_rounded,
                        size: 16,
                        color: _identityFile != null
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Tooltip(
                          message: _identityFile ?? '',
                          child: Text(
                            _identityFile != null
                                ? sshIdentityFileLabel(_identityFile!)
                                : context.tr('SSH key (optional)'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              color: _identityFile != null
                                  ? scheme.onSurface
                                  : scheme.onSurfaceVariant,
                              fontWeight: _identityFile != null
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ),
                      ),
                      if (_identityFile != null)
                        IconButton(
                          key: const ValueKey('ssh_clear_key_button'),
                          tooltip: context.tr('Clear SSH key'),
                          visualDensity: VisualDensity.compact,
                          onPressed: connecting
                              ? null
                              : () => setState(() {
                                    _identityFile = null;
                                    _identityFileCleared = true;
                                  }),
                          icon: const Icon(Symbols.close_rounded, size: 15),
                        ),
                      TextButton.icon(
                        key: const ValueKey('ssh_pick_key_button'),
                        onPressed: connecting ? null : () => unawaited(_pickKeyFile()),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        icon: const Icon(Symbols.folder_open_rounded, size: 15),
                        label: Text(
                          _identityFile != null
                              ? context.tr('Change')
                              : context.tr('Choose key…'),
                        ),
                      ),
                      if (_hostCtrl.text.trim().isNotEmpty)
                        IconButton(
                          key: const ValueKey('ssh_save_host_button'),
                          tooltip: context.tr('Save host'),
                          visualDensity: VisualDensity.compact,
                          onPressed: (connecting || _savingHost)
                              ? null
                              : () => unawaited(_saveHostOnly()),
                          icon: const Icon(
                            Symbols.bookmark_add_rounded,
                            size: 16,
                          ),
                        ),
                    ],
                  ),
                ),
                if (connecting) ...[
                  const SizedBox(height: 12),
                  ExpressiveCard(
                    color: scheme.surfaceContainer,
                    corner: 10,
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                padding: EdgeInsets.zero,
                                color: scheme.primary,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                context.tr('Connecting to {0}…', [sshHostLabelFromMultiHop(ctrl.connectingRemoteHop ?? '')]),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurface,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: ctrl.cancelRemoteConnect,
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                              ),
                              child: Text(context.tr('Cancel')),
                            ),
                          ],
                        ),
                        if (prompt != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            prompt.message,
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: _promptCtrl,
                                  focusNode: _promptFocus,
                                  autofocus: true,
                                  obscureText: prompt.isSecret,
                                  enabled: !_submittingPrompt,
                                  onSubmitted: (_) => unawaited(_submitPrompt()),
                                  decoration: agyFieldDecoration(
                                    context,
                                    hintText: prompt.isSecret
                                        ? context.tr('Enter password or passphrase…')
                                        : context.tr('Enter response (e.g. yes)…'),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              FilledButton.tonal(
                                onPressed: _submittingPrompt
                                    ? null
                                    : () => unawaited(_submitPrompt()),
                                child: Text(context.tr('Submit')),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (error != null && error.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      error,
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onErrorContainer,
                      ),
                    ),
                  ),
                ],
                if (connected.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  Text(
                    context.tr('Connected'),
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final entry in connected.entries)
                    _hostTile(
                      context,
                      title: entry.value.displayName,
                      subtitle: entry.value.hostTarget,
                      connected: true,
                      active: ctrl.activeRemoteId == entry.key,
                      disabled: connecting,
                      onTap: () async {
                        await ctrl.selectRemoteHost(entry.key);
                        if (context.mounted) {
                          Navigator.of(context).pop(entry.key);
                        }
                      },
                      onDisconnect: () =>
                          unawaited(ctrl.disconnectRemote(entry.key)),
                    ),
                ],
                const SizedBox(height: 14),
                Text(
                  context.tr('SSH Config & Saved Hosts'),
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                if (ctrl.loadingRemotes && available.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          padding: EdgeInsets.zero,
                        ),
                      ),
                    ),
                  )
                else if (available.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      query.isEmpty
                          ? context.tr('No hosts found in ~/.ssh/config. Type user@host above to connect.')
                          : context.tr('No matching hosts.'),
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: available.length,
                      itemBuilder: (context, idx) {
                        final desc = available[idx];
                        final rid = ctrl.connectedRemoteIdForHop(
                          desc.remoteMultiHop,
                        );
                        final subtitleParts = <String>[
                          desc.hostTarget,
                          if (desc.identityFileName.isNotEmpty)
                            context.tr('Key: {0}', [desc.identityFileName]),
                          if (desc.description.isNotEmpty) desc.description,
                        ];
                        return _hostTile(
                          context,
                          title: desc.displayName,
                          subtitle: subtitleParts.join(' · '),
                          connected: rid != null,
                          active: rid != null && ctrl.activeRemoteId == rid,
                          disabled: connecting,
                          onTap: () => unawaited(
                            _connectTarget(
                              desc.remoteMultiHop,
                              name: desc.displayName,
                              identityFile: desc.identityFile,
                            ),
                          ),
                          onDisconnect: rid == null
                              ? null
                              : () => unawaited(ctrl.disconnectRemote(rid)),
                        );
                      },
                    ),
                  ),
                if (ctrl.isSshRemoteActive) ...[
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: connecting
                          ? null
                          : () async {
                              await ctrl.selectRemoteHost(null);
                              if (context.mounted) {
                                Navigator.of(context).pop(null);
                              }
                            },
                      icon: const Icon(Symbols.desktop_windows_rounded, size: 16),
                      label: Text(context.tr('Switch to This Computer')),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
        return PopScope<String?>(
          onPopInvokedWithResult: (didPop, _) {
            if (didPop && ctrl.isConnectingRemote) ctrl.cancelRemoteConnect();
          },
          child: dialog,
        );
      },
    );
  }

  Widget _hostTile(
    BuildContext context, {
    required String title,
    required String subtitle,
    required bool connected,
    required bool active,
    required bool disabled,
    required VoidCallback onTap,
    VoidCallback? onDisconnect,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: active ? scheme.secondaryContainer : scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: disabled ? null : onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Symbols.terminal_rounded,
                  size: 16,
                  color: active
                      ? scheme.onSecondaryContainer
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                if (connected) ...[
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: AgyStatusColors.positive(context),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: active
                              ? scheme.onSecondaryContainer
                              : scheme.onSurface,
                        ),
                      ),
                      if (subtitle != title && subtitle.isNotEmpty)
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: active
                                ? scheme.onSecondaryContainer.withValues(
                                    alpha: 0.8,
                                  )
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                if (active)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Icon(
                      Symbols.check_rounded,
                      size: 16,
                      color: scheme.onSecondaryContainer,
                    ),
                  ),
                if (onDisconnect != null)
                  IconButton(
                    tooltip: context.tr('Disconnect SSH host'),
                    visualDensity: VisualDensity.compact,
                    onPressed: disabled ? null : onDisconnect,
                    icon: Icon(
                      Symbols.link_off_rounded,
                      size: 15,
                      color: active
                          ? scheme.onSecondaryContainer
                          : scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
