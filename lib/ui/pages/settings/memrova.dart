import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/memrova.dart';
import '../../../core/models.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import '../../theme.dart';
import 'controls.dart';

/// Settings category for self-hosted Memrova project memory integration:
/// connection, device pairing, project binding, auto-sync / Swarm handoffs,
/// and Antigravity stdio MCP + SKILL.md registration.
class MemrovaSettings extends StatefulWidget {
  const MemrovaSettings(this.controller, {super.key});

  final AgyController controller;

  @override
  State<MemrovaSettings> createState() => _MemrovaSettingsState();
}

class _MemrovaSettingsState extends State<MemrovaSettings> {
  late final TextEditingController _urlCtrl;
  late final TextEditingController _pairingCodeCtrl;
  late final TextEditingController _deviceNameCtrl;
  late final TextEditingController _manualTokenCtrl;
  late final TextEditingController _projectIdCtrl;
  late final TextEditingController _cliPathCtrl;
  late final TextEditingController _homePathCtrl;

  bool _showManualToken = false;
  String? _urlValidationError;

  AgyController get _ctrl => widget.controller;
  MemrovaController get _memrova => _ctrl.memrova;

  @override
  void initState() {
    super.initState();
    final s = _ctrl.settings;
    _urlCtrl = TextEditingController(text: s.memrovaUrl);
    _pairingCodeCtrl = TextEditingController();
    _deviceNameCtrl = TextEditingController(text: 'Repultion');
    _manualTokenCtrl = TextEditingController();
    _projectIdCtrl = TextEditingController(
      text: _memrova.activeProjectId.isNotEmpty
          ? _memrova.activeProjectId
          : _suggestedWorkspaceProjectId(),
    );
    _cliPathCtrl = TextEditingController(text: s.memrovaCliPath);
    _homePathCtrl = TextEditingController(text: s.memrovaHomePath);
    unawaited(_memrova.refreshRegistrationStatus());
  }

  String _suggestedWorkspaceProjectId() {
    final ws = _ctrl.settings.activeWorkspaceUri?.trim() ?? '';
    if (ws.isEmpty) return '';
    final path = fileUriToPath(ws);
    final parts = path
        .split(RegExp(r'[/\\]+'))
        .where((e) => e.isNotEmpty)
        .toList();
    return parts.isEmpty ? '' : suggestMemrovaProjectId(parts.last);
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _pairingCodeCtrl.dispose();
    _deviceNameCtrl.dispose();
    _manualTokenCtrl.dispose();
    _projectIdCtrl.dispose();
    _cliPathCtrl.dispose();
    _homePathCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveEndpointAndCheck({bool check = true}) async {
    try {
      final normalized = normalizeMemrovaEndpoint(_urlCtrl.text);
      setState(() => _urlValidationError = null);
      if (_urlCtrl.text != normalized) {
        _urlCtrl.text = normalized;
      }
      _ctrl.updateClientSettings(
        _ctrl.settings.copyWith(memrovaUrl: normalized),
      );
      if (check) {
        await _memrova.checkConnection(overrideUrl: normalized);
      }
    } on FormatException catch (e) {
      if (mounted) {
        setState(() => _urlValidationError = e.message);
      }
    }
  }

  Future<void> _pairDevice() async {
    await _saveEndpointAndCheck(check: false);
    if (_urlValidationError != null) return;
    final ok = await _memrova.claimPairingCode(
      _pairingCodeCtrl.text,
      deviceName: _deviceNameCtrl.text,
      overrideUrl: _urlCtrl.text,
    );
    if (ok && mounted) {
      _pairingCodeCtrl.clear();
    }
  }

  Future<void> _saveManualToken() async {
    final tok = _manualTokenCtrl.text.trim();
    if (tok.isEmpty) return;
    await _saveEndpointAndCheck(check: false);
    if (_urlValidationError != null) return;
    _ctrl.updateClientSettings(
      _ctrl.settings.copyWith(
        memrovaEnabled: true,
        memrovaToken: tok,
      ),
    );
    _manualTokenCtrl.clear();
    if (mounted) {
      setState(() => _showManualToken = false);
    }
    await _memrova.checkConnection();
  }

  Future<void> _pickCliFile() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: context.tr('Select Memrova CLI entry point'),
    );
    final path = files.isNotEmpty ? files.first.path : null;
    if (path != null && path.isNotEmpty && mounted) {
      setState(() => _cliPathCtrl.text = path);
    }
  }

  Future<void> _pickHomeDir() async {
    // ignore: deprecated_member_use
    final path = await FilePicker.getDirectoryPath(
      dialogTitle: context.tr('Select Memrova home directory'),
    );
    if (path != null && path.isNotEmpty && mounted) {
      setState(() => _homePathCtrl.text = path);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_ctrl.settingsChanges, _memrova]),
      builder: (context, _) => _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final positiveColor = AgyStatusColors.positive(context);
    final warningColor = AgyStatusColors.warning(context);
    final s = _ctrl.settings;
    final m = _memrova;
    final reg = m.registrationStatus;

    final statusColor = switch ((m.healthy, m.hasToken)) {
      (true, true) => positiveColor,
      (true, false) => warningColor,
      (false, _) => scheme.error,
      _ => scheme.onSurfaceVariant,
    };
    final statusLabel = switch ((m.healthy, m.hasToken)) {
      (true, true) =>
        m.capabilities != null
            ? context.tr('Connected · protocol v{0} · {1}', [
                m.capabilities!.protocol,
                m.capabilities!.supportsHybrid
                    ? 'Hybrid'
                    : (m.capabilities!.fts5 ? 'FTS5' : 'Basic'),
              ])
            : context.tr('Connected'),
      (true, false) => context.tr('Server reachable · not paired'),
      (false, _) => context.tr('Unreachable'),
      _ =>
        m.hasToken
            ? context.tr('Paired · not checked yet')
            : context.tr('Not connected'),
    };

    return pageShell(
      context,
      page: SettingsPageId.memrova,
      title: 'Memrova',
      subtitle: context.tr(
        'Self-hosted shared project memory, handoffs, and cross-agent sync.',
      ),
      children: [
        if (m.lastError != null && m.lastError!.isNotEmpty) ...[
          _statusBanner(
            context,
            icon: Symbols.error_outline_rounded,
            color: scheme.error,
            container: scheme.errorContainer,
            onContainer: scheme.onErrorContainer,
            text: m.lastError!,
          ),
          const SizedBox(height: 12),
        ] else if (m.lastStatusNotice != null &&
            m.lastStatusNotice!.isNotEmpty) ...[
          _statusBanner(
            context,
            icon: Symbols.check_circle_outline_rounded,
            color: positiveColor,
            container: scheme.surfaceContainerHigh,
            onContainer: scheme.onSurface,
            text: m.lastStatusNotice!,
          ),
          const SizedBox(height: 12),
        ],

        SettingsGroup(
          children: [
            switchTile(
              context,
              title: context.tr('Enable Memrova integration'),
              subtitle: context.tr(
                'Show the Memrova inspector tab and enable context, handoff, and sync tools.',
              ),
              value: s.memrovaEnabled,
              onChanged: (v) => _ctrl.updateClientSettings(
                s.copyWith(memrovaEnabled: v),
              ),
            ),
            SettingsTile(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  settingsActionRow(
                    label: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          context.tr('Server URL'),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          context.tr(
                            'HTTPS or loopback HTTP (127.0.0.1 / [::1]).',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    action: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: statusColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 240),
                          child: Text(
                            statusLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: statusColor,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(
                          minWidth: 220,
                          maxWidth: 420,
                        ),
                        child: TextField(
                          key: const ValueKey('memrova_url_field'),
                          controller: _urlCtrl,
                          decoration: InputDecoration(
                            hintText: 'http://127.0.0.1:4190',
                            errorText: _urlValidationError,
                            isDense: true,
                          ),
                          onSubmitted: (_) => unawaited(_saveEndpointAndCheck()),
                        ),
                      ),
                      FilledButton.tonalIcon(
                        key: const ValueKey('memrova_test_btn'),
                        onPressed: m.checkingConnection
                            ? null
                            : () => unawaited(_saveEndpointAndCheck()),
                        icon: m.checkingConnection
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  padding: EdgeInsets.zero,
                                ),
                              )
                            : const Icon(Symbols.wifi_tethering_rounded, size: 16),
                        label: Text(context.tr('Test connection')),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),

        SettingsHeading(
          context.tr('Device Pairing'),
          subtitle: context.tr(
            'Claim a one-time pairing code generated by your Memrova server.',
          ),
        ),
        SettingsGroup(
          children: [
            if (m.hasToken)
              SettingsTile(
                child: settingsActionRow(
                  label: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.tr('Device paired'),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        s.memrovaDeviceId.isNotEmpty
                            ? 'ID: ${s.memrovaDeviceId}'
                            : context.tr('Bearer token stored locally'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: kCodeFontFamily,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  action: OutlinedButton.icon(
                    key: const ValueKey('memrova_disconnect_btn'),
                    onPressed: () => unawaited(m.disconnect()),
                    icon: const Icon(Symbols.link_off_rounded, size: 16),
                    label: Text(context.tr('Disconnect')),
                  ),
                ),
              )
            else
              SettingsTile(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 220,
                            maxWidth: 320,
                          ),
                          child: TextField(
                            key: const ValueKey('memrova_pairing_code_field'),
                            controller: _pairingCodeCtrl,
                            decoration: InputDecoration(
                              labelText: context.tr('Pairing code'),
                              hintText: '0123456789abcdef.xxxxxxxx...',
                              isDense: true,
                            ),
                            onSubmitted: (_) => unawaited(_pairDevice()),
                          ),
                        ),
                        ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 140,
                            maxWidth: 200,
                          ),
                          child: TextField(
                            key: const ValueKey('memrova_device_name_field'),
                            controller: _deviceNameCtrl,
                            decoration: InputDecoration(
                              labelText: context.tr('Device name'),
                              hintText: 'Repultion',
                              isDense: true,
                            ),
                          ),
                        ),
                        FilledButton(
                          key: const ValueKey('memrova_pair_btn'),
                          onPressed: m.pairing
                              ? null
                              : () => unawaited(_pairDevice()),
                          child: m.pairing
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    padding: EdgeInsets.zero,
                                  ),
                                )
                              : Text(context.tr('Pair device')),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: () => setState(
                          () => _showManualToken = !_showManualToken,
                        ),
                        child: Text(
                          _showManualToken
                              ? context.tr('Hide manual token')
                              : context.tr('Use existing Bearer token'),
                        ),
                      ),
                    ),
                    if (_showManualToken) ...[
                      const SizedBox(height: 6),
                      Row(
                        spacing: 8,
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _manualTokenCtrl,
                              obscureText: true,
                              decoration: InputDecoration(
                                labelText: context.tr('Bearer token'),
                                isDense: true,
                              ),
                              onSubmitted: (_) => unawaited(_saveManualToken()),
                            ),
                          ),
                          FilledButton.tonal(
                            onPressed: () => unawaited(_saveManualToken()),
                            child: Text(context.tr('Save token')),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),

        SettingsHeading(
          context.tr('Project Binding'),
          subtitle: context.tr(
            'Bind the current workspace to a Memrova project stream.',
          ),
        ),
        SettingsGroup(
          children: [
            SettingsTile(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  settingsActionRow(
                    label: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          context.tr('Active stream'),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          m.activeStream,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: kCodeFontFamily,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    action: IconButton(
                      tooltip: context.tr('Refresh projects'),
                      onPressed: m.isConfigured
                          ? () => unawaited(m.refreshProjects())
                          : null,
                      icon: const Icon(Symbols.refresh_rounded, size: 18),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    spacing: 8,
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('memrova_project_id_field'),
                          controller: _projectIdCtrl,
                          decoration: InputDecoration(
                            labelText: context.tr('Memrova project ID'),
                            hintText: 'repultion',
                            isDense: true,
                          ),
                        ),
                      ),
                      FilledButton.tonal(
                        key: const ValueKey('memrova_bind_btn'),
                        onPressed: m.isConfigured
                            ? () => unawaited(
                                m.bindCurrentWorkspace(_projectIdCtrl.text),
                              )
                            : null,
                        child: Text(context.tr('Bind project')),
                      ),
                    ],
                  ),
                  if (m.projects.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final pid in m.projects)
                          ChoiceChip(
                            label: Text(pid),
                            selected: m.activeProjectId == pid,
                            onSelected: m.isConfigured
                                ? (_) {
                                    _projectIdCtrl.text = pid;
                                    unawaited(
                                      m.bindCurrentWorkspace(
                                        pid,
                                        createIfMissing: false,
                                      ),
                                    );
                                  }
                                : null,
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),

        SettingsHeading(
          context.tr('Sync & Swarm Automation'),
          subtitle: context.tr(
            'Automatically push normalized messages and Swarm handoffs to Memrova.',
          ),
        ),
        SettingsGroup(
          children: [
            switchTile(
              context,
              title: context.tr('Auto-sync completed turns'),
              subtitle: context.tr(
                'Push redacted user and assistant messages to /v1/sync/push when a turn finishes.',
              ),
              value: s.memrovaAutoSync,
              onChanged: (v) => _ctrl.updateClientSettings(
                s.copyWith(memrovaAutoSync: v),
              ),
            ),
            switchTile(
              context,
              title: context.tr('Auto-save Swarm handoffs'),
              subtitle: context.tr(
                'Record a structured handoff checkpoint after each Swarm cluster run.',
              ),
              value: s.memrovaSwarmAutoHandoff,
              onChanged: (v) => _ctrl.updateClientSettings(
                s.copyWith(memrovaSwarmAutoHandoff: v),
              ),
            ),
            SettingsTile(
              child: settingsActionRow(
                label: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.tr('Manual sync'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      m.lastSyncedAt != null
                          ? context.tr('Last sync: {0} messages', [
                              m.lastSyncedMessageCount,
                            ])
                          : context.tr('Push active conversation messages now'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                action: FilledButton.tonalIcon(
                  key: const ValueKey('memrova_sync_now_btn'),
                  onPressed: (m.isConfigured && !m.syncing)
                      ? () => unawaited(m.syncActiveConversationNow())
                      : null,
                  icon: m.syncing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            padding: EdgeInsets.zero,
                          ),
                        )
                      : const Icon(Symbols.sync_rounded, size: 16),
                  label: Text(context.tr('Sync now')),
                ),
              ),
            ),
          ],
        ),

        SettingsHeading(
          context.tr('Agent MCP & Skill'),
          subtitle: context.tr(
            'Register the local Memrova stdio MCP server in mcp_config.json and install SKILL.md.',
          ),
        ),
        SettingsGroup(
          children: [
            SettingsTile(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    spacing: 8,
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('memrova_cli_path_field'),
                          controller: _cliPathCtrl,
                          decoration: InputDecoration(
                            labelText: context.tr('Memrova CLI path'),
                            hintText: 'apps/cli/dist/index.js',
                            isDense: true,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: context.tr('Browse'),
                        onPressed: () => unawaited(_pickCliFile()),
                        icon: const Icon(Symbols.folder_open_rounded, size: 18),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    spacing: 8,
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('memrova_home_path_field'),
                          controller: _homePathCtrl,
                          decoration: InputDecoration(
                            labelText: context.tr('Memrova home directory (optional)'),
                            hintText: '~/.memrova',
                            isDense: true,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: context.tr('Browse'),
                        onPressed: () => unawaited(_pickHomeDir()),
                        icon: const Icon(Symbols.folder_open_rounded, size: 18),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  settingsActionRow(
                    label: Text(
                      reg == null
                          ? context.tr('Checking local MCP & skill status…')
                          : (reg.mcpRegistered && reg.skillInstalled)
                          ? context.tr('MCP server and SKILL.md registered')
                          : reg.mcpRegistered
                          ? context.tr('MCP server registered · SKILL.md missing')
                          : context.tr('Not registered in mcp_config.json'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: (reg?.mcpRegistered == true &&
                                reg?.skillInstalled == true)
                            ? positiveColor
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                    action: Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        if (reg?.mcpRegistered == true ||
                            reg?.skillInstalled == true)
                          OutlinedButton(
                            onPressed: m.updatingMcp
                                ? null
                                : () => unawaited(m.removeMcpAndSkill()),
                            child: Text(context.tr('Remove')),
                          ),
                        FilledButton.tonalIcon(
                          key: const ValueKey('memrova_register_mcp_btn'),
                          onPressed: m.updatingMcp
                              ? null
                              : () => unawaited(
                                  m.registerMcpAndSkill(
                                    cliPath: _cliPathCtrl.text,
                                    memrovaHomePath: _homePathCtrl.text,
                                  ),
                                ),
                          icon: m.updatingMcp
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    padding: EdgeInsets.zero,
                                  ),
                                )
                              : const Icon(Symbols.extension_rounded, size: 16),
                          label: Text(context.tr('Register MCP & Skill')),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _statusBanner(
    BuildContext context, {
    required IconData icon,
    required Color color,
    required Color container,
    required Color onContainer,
    required String text,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: container,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Icon(icon, size: 18, color: color),
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: onContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
