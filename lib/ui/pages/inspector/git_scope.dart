import '../../../core/agy_controller.dart';

class GitScope {
  GitScope(this.controller)
    : generation = controller.workspaceGeneration,
      workspace = controller.activeVcsWorkspaceUri,
      cloudConversationId = controller.activeIsCloud
          ? controller.activeCascadeId
          : null;

  final AgyController controller;
  final int generation;
  final String? workspace;
  final String? cloudConversationId;

  bool matches(AgyController ctrl) =>
      identical(controller, ctrl) &&
      generation == ctrl.workspaceGeneration &&
      workspace == ctrl.activeVcsWorkspaceUri &&
      cloudConversationId == (ctrl.activeIsCloud ? ctrl.activeCascadeId : null);
}
