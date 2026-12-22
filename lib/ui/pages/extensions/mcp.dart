import 'dart:async';

import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../theme.dart';
import '../../widgets/plugin_chat_widgets.dart';

import 'controls.dart';

Widget buildMcpList(
  BuildContext context,
  AgyController ctrl, {
  required Set<String> expandedServers,
  required StateSetter update,
  required ValueChanged<String> openPlugin,
}) {
  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  if (ctrl.mcpServers.isEmpty) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Text(
          'No MCP servers reported by language_server.',
          textAlign: TextAlign.center,
          style: textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }

  return ListView(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
    children: [
      const ExtensionsSectionHeader('MCP Servers', icon: Icons.hub_outlined),
      ExpressiveGroup(
        outerCorner: 8,
        children: [
          for (final srv in ctrl.mcpServers)
            Builder(
              builder: (context) {
                final owner = ctrl.findPluginForMcpServer(srv.name);
                final expanded = expandedServers.contains(srv.name);
                return ExpressiveGroupTile(
                  color: scheme.surfaceContainerLow,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.hub_outlined,
                            size: 18,
                            color: srv.error.isEmpty
                                ? scheme.onSurfaceVariant
                                : scheme.error,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: InkWell(
                              onTap: srv.tools.isEmpty
                                  ? null
                                  : () => update(() {
                                      if (expanded) {
                                        expandedServers.remove(srv.name);
                                      } else {
                                        expandedServers.add(srv.name);
                                      }
                                    }),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        srv.name,
                                        style: textTheme.titleMedium?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      if (owner != null)
                                        InlineCustomizationPill(
                                          label: owner.effectiveDisplayName,
                                          dirName: owner.effectiveDirName,
                                          controller: ctrl,
                                          onTap: () {
                                            openPlugin(owner.effectiveDirName);
                                          },
                                        ),
                                    ],
                                  ),
                                  Text(
                                    '${srv.tools.length} tools · ${srv.status}',
                                    style: textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                  if (srv.error.isNotEmpty)
                                    Text(
                                      srv.error,
                                      style: textTheme.bodySmall?.copyWith(
                                        color: scheme.error,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (srv.needsAuth) ...[
                            FilledButton.tonal(
                              onPressed: () =>
                                  unawaited(ctrl.startMcpOAuthSignIn(srv)),
                              child: const Text('Sign in'),
                            ),
                            const SizedBox(width: 8),
                          ],
                          Switch(
                            value: !srv.disabled,
                            onChanged: (v) => ctrl.toggleMcpServer(srv.name, v),
                          ),
                        ],
                      ),
                      if (expanded && srv.tools.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final tool in srv.tools)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerHigh,
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  tool,
                                  style: textTheme.labelSmall?.copyWith(
                                    fontFamily: kCodeFontFamily,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
        ],
      ),
    ],
  );
}
