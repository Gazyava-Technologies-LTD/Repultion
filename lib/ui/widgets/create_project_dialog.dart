import 'dart:async';

import 'package:file_picker/file_picker.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration;
import 'agy_animated_size.dart';
import 'ssh_host_dialog.dart';

class CreateProjectDialogOutcome {
  const CreateProjectDialogOutcome._({this.project, this.skipped = false});

  const CreateProjectDialogOutcome.created(ProjectItem project)
      : this._(project: project);

  const CreateProjectDialogOutcome.createdPending() : this._();

  const CreateProjectDialogOutcome.skipped() : this._(skipped: true);

  final ProjectItem? project;
  final bool skipped;
}

typedef ProjectFolderPicker = Future<String?> Function();

Future<CreateProjectDialogOutcome?> showCreateProjectDialog({
  required BuildContext context,
  required AgyController controller,
  bool initialRemote = false,
  ProjectFolderPicker? pickFolder,
}) {
  final reduceMotion = MediaQuery.disableAnimationsOf(context);
  return showGeneralDialog<CreateProjectDialogOutcome>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.56),
    transitionDuration: reduceMotion
        ? Duration.zero
        : ExpressiveMotion.durationFast,
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      if (reduceMotion) return child;
      Widget transition(Animation<double> progress, Widget? child) {
        return FadeTransition(
          opacity: progress,
          child: ScaleTransition(
            scale: progress.drive(Tween<double>(begin: 0.96, end: 1.0)),
            child: child,
          ),
        );
      }

      return DualTransitionBuilder(
        animation: animation,
        forwardBuilder: (context, animation, child) => transition(
          animation.drive(
            CurveTween(curve: ExpressiveMotion.emphasizedDecelerate),
          ),
          child,
        ),
        reverseBuilder: (context, animation, child) => transition(
          ReverseAnimation(
            animation.drive(
              CurveTween(curve: ExpressiveMotion.emphasizedAccelerate),
            ),
          ),
          child,
        ),
        child: child,
      );
    },
    pageBuilder: (context, animation, secondaryAnimation) => SafeArea(
      child: _CreateProjectDialog(
        controller: controller,
        initialRemote: initialRemote,
        pickFolder: pickFolder,
      ),
    ),
  );
}

class _CreateProjectDialog extends StatefulWidget {
  const _CreateProjectDialog({
    required this.controller,
    required this.initialRemote,
    this.pickFolder,
  });

  final AgyController controller;
  final bool initialRemote;
  final ProjectFolderPicker? pickFolder;

  @override
  State<_CreateProjectDialog> createState() => _CreateProjectDialogState();
}

enum _CreateProjectTarget { local, ssh, remote }

final RegExp _kControlCharRe = RegExp(r'[\x00-\x1f\x7f]');

bool _isValidAbsolutePosixPath(String path) =>
    path.startsWith('/') &&
    !path.startsWith('//') &&
    !_kControlCharRe.hasMatch(path);

class _CreateProjectDialogState extends State<_CreateProjectDialog> {
  late _CreateProjectTarget _target = widget.initialRemote
      ? _CreateProjectTarget.remote
      : (widget.controller.isSshRemoteActive
            ? _CreateProjectTarget.ssh
            : _CreateProjectTarget.local);
  final List<String> _folders = [];
  final Map<_CreateProjectTarget, TextEditingController> _nameCtrls = {
    for (final t in _CreateProjectTarget.values) t: TextEditingController(),
  };
  final Map<_CreateProjectTarget, bool> _nameEditedByTarget = {
    for (final t in _CreateProjectTarget.values) t: false,
  };
  final TextEditingController _sshPathCtrl = TextEditingController();
  bool _picking = false;
  bool _submitting = false;
  String? _error;
  ProjectItem? _createdProject;
  bool _createdPendingRefresh = false;

  TextEditingController get _nameCtrl => _nameCtrls[_target]!;
  bool get _nameEdited => _nameEditedByTarget[_target]!;
  set _nameEdited(bool value) => _nameEditedByTarget[_target] = value;

  bool get _isRemote => _target == _CreateProjectTarget.remote;
  bool get _isSsh => _target == _CreateProjectTarget.ssh;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of<Object?>(context);
    final project = _createdProject;
    if ((project != null || _createdPendingRefresh) &&
        (route?.isCurrent ?? false)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _popCreatedProject(route, project);
      });
    }
  }

  @override
  void dispose() {
    for (final ctrl in _nameCtrls.values) {
      ctrl.dispose();
    }
    _sshPathCtrl.dispose();
    super.dispose();
  }

  String _folderLabel(String pathOrUri) {
    final fs = fileUriToPath(pathOrUri).replaceAll('\\', '/');
    return fs.split('/').where((s) => s.isNotEmpty).lastOrNull ?? fs;
  }

  Future<void> _addFolder() async {
    if (_picking || _submitting) return;
    setState(() {
      _picking = true;
      _error = null;
    });
    String? picked;
    try {
      if (widget.pickFolder != null) {
        picked = await widget.pickFolder!();
      } else {
        final dir = await FilePicker.pickDirectory(
          dialogTitle: context.tr('Select Project Folder'),
        );
        picked = dir?.toString();
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = context.tr('Failed to open folder picker: {0}', [e]));
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
    if (!mounted || picked == null || picked.trim().isEmpty) return;

    final fsPath = fileUriToPath(picked.trim());
    if (fsPath.isEmpty) return;
    final alreadyAdded = _folders.any(
      (existing) => p.equals(fileUriToPath(existing), fsPath),
    );
    if (alreadyAdded) return;

    setState(() {
      _folders.add(fsPath);
      final localNameCtrl = _nameCtrls[_CreateProjectTarget.local]!;
      if (!_nameEditedByTarget[_CreateProjectTarget.local]! &&
          localNameCtrl.text.trim().isEmpty) {
        localNameCtrl.text = _folderLabel(fsPath);
      }
      _error = null;
    });
  }

  void _removeFolder(int index) {
    if (_submitting || index < 0 || index >= _folders.length) return;
    final removedLabel = _folderLabel(_folders[index]);
    setState(() {
      _folders.removeAt(index);
      final localNameCtrl = _nameCtrls[_CreateProjectTarget.local]!;
      if (!_nameEditedByTarget[_CreateProjectTarget.local]! &&
          localNameCtrl.text.trim() == removedLabel) {
        localNameCtrl.text =
            _folders.isNotEmpty ? _folderLabel(_folders.first) : '';
      }
    });
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final trimmedName = _nameCtrl.text.trim();
    final trimmedSshPath = _sshPathCtrl.text.trim();
    if (_isRemote && trimmedName.isEmpty) {
      setState(() => _error = context.tr('Enter a project name for the remote project.'));
      return;
    }
    if (_isSsh) {
      if (!widget.controller.isSshRemoteActive) {
        setState(() => _error = context.tr('Connect to an SSH host first.'));
        return;
      }
      if (trimmedSshPath.isEmpty) {
        setState(() => _error = context.tr('Enter a remote folder path on the SSH host.'));
        return;
      }
      if (!_isValidAbsolutePosixPath(trimmedSshPath)) {
        setState(
          () => _error = trimmedSshPath.startsWith('//')
              ? context.tr('Enter a single-slash absolute POSIX path (starting with /).')
              : context.tr('Enter an absolute POSIX path (starting with /).'),
        );
        return;
      }
    }
    if (!_isRemote && !_isSsh && _folders.isEmpty) return;

    setState(() {
      _submitting = true;
      _error = null;
    });

    final route = ModalRoute.of<Object?>(context);
    final foldersToSend = _isRemote
        ? const <String>[]
        : (_isSsh ? [trimmedSshPath] : List<String>.of(_folders));
    final result = await widget.controller.createProject(
      folderPathsOrUris: foldersToSend,
      name: trimmedName.isEmpty ? null : trimmedName,
      isRemote: _isRemote,
      reportError: false,
    );
    if (!mounted) return;
    final project = result.project;
    if (result.ok) {
      if (project != null) {
        _createdProject = project;
        _popCreatedProject(route, project);
      } else {
        _createdPendingRefresh = true;
        unawaited(widget.controller.refreshConversations());
        _popCreatedProject(route, null);
      }
      return;
    }
    setState(() {
      _submitting = false;
      _error = result.error ?? context.tr('Failed to create project.');
    });
  }

  void _popCreatedProject(ModalRoute<Object?>? route, ProjectItem? project) {
    if (mounted && (route?.isCurrent ?? false)) {
      Navigator.of(context).pop(
        project != null
            ? CreateProjectDialogOutcome.created(project)
            : const CreateProjectDialogOutcome.createdPending(),
      );
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_submitting,
    child: ListenableBuilder(
      listenable: Listenable.merge([
        widget.controller.serverChanges,
        widget.controller.workspaceChanges,
      ]),
      builder: (context, _) => _buildDialog(context),
    ),
  );

  Widget _buildDialog(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final canCreate = _isRemote
        ? _nameCtrl.text.trim().isNotEmpty
        : (_isSsh
              ? widget.controller.isSshRemoteActive &&
                    _sshPathCtrl.text.trim().isNotEmpty
              : _folders.isNotEmpty);

    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      constraints: const BoxConstraints(maxWidth: 520),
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
                Expanded(
                  child: Text(
                    context.tr('Create Project'),
                    style: textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: _submitting
                      ? null
                      : () => Navigator.of(context).pop(),
                  tooltip: context.tr('Close'),
                  visualDensity: VisualDensity.compact,
                  iconSize: 18,
                  icon: Icon(
                    Symbols.close_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _buildTargetToggle(context, scheme, textTheme),
            const SizedBox(height: 14),
            AgyAnimatedSize(
              duration: ExpressiveMotion.durationFast,
              curve: ExpressiveMotion.emphasizedDecelerate,
              alignment: Alignment.topCenter,
              child: switch (_target) {
                _CreateProjectTarget.remote =>
                  _buildRemoteBody(context, scheme, textTheme),
                _CreateProjectTarget.ssh =>
                  _buildSshBody(context, scheme, textTheme),
                _CreateProjectTarget.local =>
                  _buildLocalBody(context, scheme, textTheme),
              },
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Symbols.error_rounded,
                      size: 16,
                      color: scheme.onErrorContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _error!,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              overflowAlignment: OverflowBarAlignment.end,
              spacing: 8,
              overflowSpacing: 8,
              children: [
                FilledButton.tonal(
                  onPressed: _submitting
                      ? null
                      : () => Navigator.of(context)
                            .pop(const CreateProjectDialogOutcome.skipped()),
                  child: Text(context.tr('Skip')),
                ),
                if (canCreate || _isRemote || _isSsh)
                  FilledButton(
                    onPressed: (!_submitting && canCreate) ? _submit : null,
                    child: _submitting
                        ? SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              padding: EdgeInsets.zero,
                              color: scheme.onPrimary,
                            ),
                          )
                        : Text(context.tr('Create Project')),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTargetToggle(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final segmentRadius = BorderRadius.circular(6);
    Widget segment({
      required bool selected,
      required IconData icon,
      required String label,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: Material(
          color: Colors.transparent,
          borderRadius: segmentRadius,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: _submitting ? null : onTap,
            borderRadius: segmentRadius,
            child: AnimatedContainer(
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : ExpressiveMotion.durationFast,
              curve: ExpressiveMotion.emphasizedDecelerate,
              constraints: const BoxConstraints(minHeight: 32),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: selected
                    ? scheme.secondaryContainer
                    : Colors.transparent,
                borderRadius: segmentRadius,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    icon,
                    size: 16,
                    color: selected
                        ? scheme.onSecondaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      style: textTheme.labelMedium?.copyWith(
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: selected
                            ? scheme.onSecondaryContainer
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            segment(
              selected: _target == _CreateProjectTarget.local,
              icon: Symbols.desktop_windows_rounded,
              label: context.tr('This Computer'),
              onTap: () => setState(() {
                _target = _CreateProjectTarget.local;
                _error = null;
              }),
            ),
            segment(
              selected: _target == _CreateProjectTarget.ssh,
              icon: Symbols.terminal_rounded,
              label: 'SSH',
              onTap: () => setState(() {
                _target = _CreateProjectTarget.ssh;
                _error = null;
              }),
            ),
            segment(
              selected: _target == _CreateProjectTarget.remote,
              icon: Symbols.cloud_rounded,
              label: context.tr('Remote'),
              onTap: () => setState(() {
                _target = _CreateProjectTarget.remote;
                _error = null;
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLocalBody(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          context.tr('Select Folder(s)'),
          style: textTheme.bodyMedium?.copyWith(
            color: scheme.onSurface,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 10),
        if (_folders.isNotEmpty) ...[
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 168),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: _folders.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (context, index) {
                final folderPath = _folders[index];
                final label = _folderLabel(folderPath);
                return Container(
                  padding: const EdgeInsets.fromLTRB(8, 3, 4, 3),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.55,
                    ),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Symbols.folder_rounded,
                        size: 16,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            Text(
                              folderPath,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        onPressed:
                            _submitting ? null : () => _removeFolder(index),
                        tooltip: context.tr('Remove folder'),
                        visualDensity: VisualDensity.compact,
                        iconSize: 16,
                        icon: Icon(
                          Symbols.close_rounded,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 10),
        ],
        Material(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.85),
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: (_picking || _submitting) ? null : _addFolder,
            child: Container(
              constraints: const BoxConstraints(minHeight: 34),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_picking)
                      SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          padding: EdgeInsets.zero,
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    else
                      Icon(
                        Symbols.add_rounded,
                        size: 18,
                        color: scheme.onSurface,
                      ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        context.tr('Add Folder'),
                        style: textTheme.labelLarge?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_folders.isNotEmpty) ...[
          const SizedBox(height: 14),
          Text(
            context.tr('Project Name'),
            style: textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _nameCtrl,
            enabled: !_submitting,
            textAlignVertical: TextAlignVertical.center,
            onChanged: (_) => setState(() => _nameEdited = true),
            onSubmitted: (_) => _submit(),
            decoration: agyFieldDecoration(
              context,
              hintText: _folderLabel(_folders.first),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSshBody(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final activeRemote = widget.controller.activeRemote;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExpressiveCard(
          color: scheme.surfaceContainer,
          corner: 10,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(
                Symbols.terminal_rounded,
                size: 16,
                color: activeRemote != null
                    ? scheme.primary
                    : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      activeRemote != null
                          ? activeRemote.displayName
                          : context.tr('No SSH host connected'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                    Text(
                      activeRemote != null
                          ? activeRemote.hostTarget
                          : context.tr('Connect to an SSH host to open a remote folder.'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: _submitting
                    ? null
                    : () async {
                        await showSshHostConnectDialog(
                          context,
                          widget.controller,
                        );
                        if (mounted) setState(() => _error = null);
                      },
                child: Text(activeRemote != null ? context.tr('Switch') : context.tr('Connect…')),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text(
          context.tr('Remote Folder Path'),
          style: textTheme.bodyMedium?.copyWith(
            color: scheme.onSurface,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _sshPathCtrl,
          enabled: !_submitting && activeRemote != null,
          onChanged: (v) {
            setState(() {
              if (!_nameEdited) {
                final trimmed = v.trim();
                _nameCtrl.text = trimmed.isEmpty ? '' : _folderLabel(trimmed);
              }
              _error = null;
            });
          },
          onSubmitted: (_) => _submit(),
          decoration: agyFieldDecoration(
            context,
            hintText: '/home/user/my-project',
          ).copyWith(prefixIcon: const Icon(Symbols.folder_rounded, size: 16)),
        ),
        const SizedBox(height: 12),
        Text(
          context.tr('Project Name'),
          style: textTheme.bodyMedium?.copyWith(
            color: scheme.onSurface,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _nameCtrl,
          enabled: !_submitting,
          onChanged: (_) => setState(() {
            _nameEdited = true;
            _error = null;
          }),
          onSubmitted: (_) => _submit(),
          decoration: agyFieldDecoration(
            context,
            hintText: context.tr('Project name (optional)…'),
          ),
        ),
      ],
    );
  }

  Widget _buildRemoteBody(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final envs = widget.controller.cloudEnvironments;
    final defaultEnv = envs.isNotEmpty
        ? envs.firstWhere((e) => e.isDefault, orElse: () => envs.first)
        : null;
    final unavailableReason = widget.controller.cloudUnavailableReason?.trim();
    final isUnavailable =
        unavailableReason != null && unavailableReason.isNotEmpty;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          context.tr('Project Name'),
          style: textTheme.bodyMedium?.copyWith(
            color: scheme.onSurface,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _nameCtrl,
          enabled: !_submitting,
          autofocus: true,
          textAlignVertical: TextAlignVertical.center,
          onChanged: (_) => setState(() {
            _nameEdited = true;
            _error = null;
          }),
          onSubmitted: (_) => _submit(),
          decoration: agyFieldDecoration(
            context,
            hintText: context.tr('Enter remote project name…'),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Icon(
              isUnavailable
                  ? Symbols.cloud_off_rounded
                  : Symbols.cloud_done_rounded,
              size: 15,
              color: isUnavailable ? scheme.error : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                isUnavailable
                    ? unavailableReason
                    : (defaultEnv != null
                          ? context.tr('Environment: {0}', [defaultEnv.displayLabel])
                          : context.tr('Creates a remote project in Antigravity Cloud (ACE on-demand).')),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  color: isUnavailable ? scheme.error : scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
