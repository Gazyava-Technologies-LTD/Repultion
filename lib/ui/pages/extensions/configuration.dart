import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models.dart';
import '../../theme.dart' show agyFieldDecoration;

Widget buildMcpVariablesSection(
  BuildContext context,
  PluginItem plugin,
  List<PluginMcpServerInfo> servers, {
  required bool busyAction,
  bool loadingDetails = false,
  required Set<String> revealedSecrets,
  required StateSetter update,
  required TextEditingController Function(PluginItem, String, String)
  controllerForVar,
  void Function(String serverName, String varName)? onVarChanged,
  required void Function(PluginItem, PluginMcpServerInfo) saveVariables,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final controlsDisabled = busyAction || loadingDetails;
  return ExpressiveGroup(
    outerCorner: 8,
    children: [
      for (final srv in servers)
        ExpressiveGroupTile(
          color: scheme.surfaceContainerLow,
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                srv.effectiveName,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              for (final v in srv.variables) ...[
                Builder(
                  builder: (context) {
                    final key = varKey(srv.effectiveName, v.name);
                    final revealed = revealedSecrets.contains(key);
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: controllerForVar(
                                    plugin,
                                    srv.effectiveName,
                                    v.name,
                                  ),
                                  enabled: !controlsDisabled,
                                  obscureText: v.secret && !revealed,
                                  onChanged: onVarChanged == null
                                      ? null
                                      : (_) => onVarChanged(
                                          srv.effectiveName,
                                          v.name,
                                        ),
                                  decoration: agyFieldDecoration(
                                    context,
                                    labelText: v.effectiveTitle,
                                    hintText: v.name,
                                  ),
                                ),
                              ),
                              if (v.secret)
                                IconButton(
                                  tooltip: revealed
                                      ? context.tr('Hide secret')
                                      : context.tr('Show secret'),
                                  onPressed: controlsDisabled
                                      ? null
                                      : () => update(() {
                                          if (revealed) {
                                            revealedSecrets.remove(key);
                                          } else {
                                            revealedSecrets.add(key);
                                          }
                                        }),
                                  icon: Icon(
                                    revealed
                                        ? Symbols.visibility_off_rounded
                                        : Symbols.visibility_rounded,
                                    size: 18,
                                  ),
                                ),
                            ],
                          ),
                          if (v.description.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              v.description,
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
              ],
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton.tonalIcon(
                  onPressed: controlsDisabled
                      ? null
                      : () => saveVariables(plugin, srv),
                  icon: const Icon(Symbols.save_rounded, size: 15),
                  label: Text(context.tr('Save & Restart MCP')),
                ),
              ),
            ],
          ),
        ),
    ],
  );
}

String varKey(String serverName, String varName) => '$serverName::$varName';
