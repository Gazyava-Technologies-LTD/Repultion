import '../../../core/agy_controller.dart';

class GitScope {
  GitScope(this.controller)
    : generation = controller.workspaceGeneration,
      workspace = controller.settings.activeWorkspaceUri;

  final AgyController controller;
  final int generation;
  final String? workspace;

  bool matches(AgyController ctrl) =>
      identical(controller, ctrl) &&
      generation == ctrl.workspaceGeneration &&
      workspace == ctrl.settings.activeWorkspaceUri;
}
