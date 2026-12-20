import 'package:file_picker/file_picker.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration;
import 'agy_animated_size.dart';

class CreateProjectDialogOutcome {
  const CreateProjectDialogOutcome._({this.project, this.skipped = false});

  const CreateProjectDialogOutcome.created(ProjectItem project)
      : this._(project: project);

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

class _CreateProjectDialogState extends State<_CreateProjectDialog> {
  late bool _isRemote = widget.initialRemote;
  final List<String> _folders = [];
  final TextEditingController _nameCtrl = TextEditingController();
  bool _nameEdited = false;
  bool _picking = false;
  bool _submitting = false;
  String? _error;
  ProjectItem? _createdProject;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of<Object?>(context);
    final project = _createdProject;
    if (project != null && (route?.isCurrent ?? false)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _popCreatedProject(route, project);
      });
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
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
          dialogTitle: 'Select Project Folder',
        );
        picked = dir?.toString();
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Failed to open folder picker: $e');
      }
    } finally {
      if (mounted) setState(() => _picking = false);
    }
    if (!mounted || picked == null || picked.trim().isEmpty) return;

    final fsPath = fileUriToPath(picked.trim());
    final alreadyAdded = _folders.any(
      (existing) => p.equals(fileUriToPath(existing), fsPath),
    );
    if (alreadyAdded) return;

    setState(() {
      _folders.add(fsPath);
      if (!_nameEdited && _nameCtrl.text.trim().isEmpty) {
        _nameCtrl.text = _folderLabel(fsPath);
      }
      _error = null;
    });
  }

  void _removeFolder(int index) {
    if (_submitting || index < 0 || index >= _folders.length) return;
    final removedLabel = _folderLabel(_folders[index]);
    setState(() {
      _folders.removeAt(index);
      if (!_nameEdited && _nameCtrl.text.trim() == removedLabel) {
        _nameCtrl.text =
            _folders.isNotEmpty ? _folderLabel(_folders.first) : '';
      }
    });
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final trimmedName = _nameCtrl.text.trim();
    if (_isRemote && trimmedName.isEmpty) {
      setState(() => _error = 'Enter a project name for the remote project.');
      return;
    }
    if (!_isRemote && _folders.isEmpty) return;

    setState(() {
      _submitting = true;
      _error = null;
    });

    final route = ModalRoute.of<Object?>(context);
    final result = await widget.controller.createProject(
      folderPathsOrUris: _isRemote ? const [] : List<String>.of(_folders),
      name: trimmedName.isEmpty ? null : trimmedName,
      isRemote: _isRemote,
    );
    if (!mounted) return;
    final project = result.project;
    if (result.ok && project != null) {
      _createdProject = project;
      _popCreatedProject(route, project);
      return;
    }
    setState(() {
      _submitting = false;
      _error = result.error ?? 'Failed to create project.';
    });
  }

  void _popCreatedProject(ModalRoute<Object?>? route, ProjectItem project) {
    if (mounted && (route?.isCurrent ?? false)) {
      Navigator.of(context).pop(CreateProjectDialogOutcome.created(project));
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_submitting,
    child: _buildDialog(context),
  );

  Widget _buildDialog(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final canCreate = _isRemote
        ? _nameCtrl.text.trim().isNotEmpty
        : _folders.isNotEmpty;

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
                    'Create Project',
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
                  tooltip: 'Close',
                  visualDensity: VisualDensity.compact,
                  iconSize: 18,
                  icon: Icon(
                    Icons.close_rounded,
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
              child: _isRemote
                  ? _buildRemoteBody(context, scheme, textTheme)
                  : _buildLocalBody(context, scheme, textTheme),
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
                      Icons.error_outline_rounded,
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
                  child: const Text('Skip'),
                ),
                if (canCreate || _isRemote)
                  FilledButton(
                    onPressed: (!_submitting && canCreate) ? _submit : null,
                    child: _submitting
                        ? SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: scheme.onPrimary,
                            ),
                          )
                        : const Text('Create Project'),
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
              selected: !_isRemote,
              icon: Icons.desktop_windows_outlined,
              label: 'This Computer',
              onTap: () => setState(() {
                _isRemote = false;
                _error = null;
              }),
            ),
            segment(
              selected: _isRemote,
              icon: Icons.cloud_outlined,
              label: 'Remote',
              onTap: () => setState(() {
                _isRemote = true;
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
          'Select Folder(s)',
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
                        Icons.folder_outlined,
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
                        tooltip: 'Remove folder',
                        visualDensity: VisualDensity.compact,
                        iconSize: 16,
                        icon: Icon(
                          Icons.close_rounded,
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
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    else
                      Icon(
                        Icons.add_rounded,
                        size: 18,
                        color: scheme.onSurface,
                      ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'Add Folder',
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
            'Project Name',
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

  Widget _buildRemoteBody(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final envs = widget.controller.cloudEnvironments;
    final defaultEnv = envs.isNotEmpty
        ? envs.firstWhere((e) => e.isDefault, orElse: () => envs.first)
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Project Name',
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
            hintText: 'Enter remote project name…',
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Icon(
              Icons.cloud_done_outlined,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                defaultEnv != null && defaultEnv.capsuleId.isNotEmpty
                    ? 'Environment: ${defaultEnv.capsuleId}'
                    : 'Creates a remote project in your Antigravity cloud workspace.',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
