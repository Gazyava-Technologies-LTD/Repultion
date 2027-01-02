import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ParityBackend extends FakeNativeBackend {
  _ParityBackend() : super(serverState: 'running', supportsEventWakeup: true);

  final List<(String method, Map<String, dynamic> body)> rpcCalls = [];
  final List<(String streamId, String method, Map<String, dynamic> body)>
  streamCalls = [];
  final Map<String, Map<String, dynamic>> rpcDataByMethod = {};
  final Map<String, String> rpcErrorByMethod = {};

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    streamCalls.add((streamId, method, Map<String, dynamic>.from(body)));
    super.startStream(streamId, service, method, body);
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method, Map<String, dynamic>.from(body)));
    final err = rpcErrorByMethod[method];
    final data = rpcDataByMethod[method] ?? const <String, dynamic>{};
    scheduleMicrotask(() {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'requestId': requestId,
            'ok': err == null,
            if (err == null) 'data': data,
            'error': ?err,
          },
        ),
      );
    });
  }
}

void main() {
  test('GetRevertPreview returns parsed file previews and handles errors cleanly', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetRevertPreview'] = {
        'codeEditPreviews': [
          {
            'fileUri': 'file:///workspace/lib/main.dart',
            'actionType': 'CODE_REVERT_ACTION_TYPE_MODIFY',
          },
          {
            'fileUri': 'file:///workspace/lib/new_file.dart',
            'actionType': 'CODE_REVERT_ACTION_TYPE_DELETE',
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-1');

    backend.rpcCalls.clear();
    final previews = await ctrl.getRevertPreview(4);
    expect(previews, hasLength(2));
    expect(previews.first.displayName, 'main.dart');
    expect(previews.last.actionType, 'CODE_REVERT_ACTION_TYPE_DELETE');
    final call = backend.rpcCalls.firstWhere((c) => c.$1 == 'GetRevertPreview');
    expect(call.$2['cascadeId'], 'conv-1');
    expect(call.$2['stepIndex'], 4);
  });

  test('ForceStopCascadeTree stops subagent tree and falls back on unimplemented', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['ForceStopCascadeTree'] = {
        'stoppedConversationIds': ['conv-1', 'sub-1', 'sub-2'],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-1');

    backend.rpcCalls.clear();
    final stopped = await ctrl.forceStopCascadeTree();
    expect(stopped, ['conv-1', 'sub-1', 'sub-2']);
    final treeCall =
        backend.rpcCalls.firstWhere((c) => c.$1 == 'ForceStopCascadeTree');
    expect(treeCall.$2['conversationId'], 'conv-1');

    // Fallback to CancelCascadeInvocation when server returns unimplemented.
    backend.rpcErrorByMethod['ForceStopCascadeTree'] = 'unimplemented';
    backend.rpcCalls.clear();
    final fallbackStopped = await ctrl.forceStopCascadeTree();
    expect(fallbackStopped, ['conv-1']);
    expect(
      backend.rpcCalls.any((c) => c.$1 == 'CancelCascadeInvocation'),
      isTrue,
    );
  });

  test('Heartbeat sends localFocus with cascadeIds and windowFocused on conversation and focus changes', () async {
    final backend = _ParityBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    await ctrl.selectConversation('conv-a');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final hb1 = backend.rpcCalls.where((c) => c.$1 == 'Heartbeat').toList();
    expect(hb1, isNotEmpty);
    final focus1 = hb1.last.$2['localFocus'] as Map<String, dynamic>;
    expect(focus1['cascadeIds'], ['conv-a']);
    expect(focus1['windowFocused'], isTrue);
    expect((focus1['clientId'] as String).isNotEmpty, isTrue);

    backend.rpcCalls.clear();
    ctrl.setWindowFocused(false);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final hb2 = backend.rpcCalls.where((c) => c.$1 == 'Heartbeat').toList();
    expect(hb2, isNotEmpty);
    final focus2 = hb2.last.$2['localFocus'] as Map<String, dynamic>;
    expect(focus2['cascadeIds'], ['conv-a']);
    expect(focus2['windowFocused'], isFalse);
  });

  test('StreamAgentStateUpdates sends initialStepsPageBounds and loadOlderTrajectorySteps calls RequestAgentStatePageUpdate', () async {
    final backend = _ParityBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.streamCalls.clear();
    await ctrl.selectConversation('conv-paged');

    final stateStream = backend.streamCalls.firstWhere(
      (s) => s.$2 == 'StreamAgentStateUpdates',
    );
    expect(
      stateStream.$3['initialStepsPageBounds'],
      equals({'startIndex': -50}),
    );
    expect(
      stateStream.$3['trajectoryVerbosity'],
      'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
    );

    // Emit a paged stream frame starting at step index 120 out of 170 total.
    backend.enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state',
          'payload': {
            'update': {
              'conversationId': 'conv-paged',
              'mainTrajectoryUpdate': {
                'stepsUpdate': {
                  'indices': [120, 121],
                  'steps': [
                    {
                      'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                      'userInput': {
                        'items': [
                          {'text': 'older message'},
                        ],
                      },
                    },
                    {
                      'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                      'plannerResponse': {'response': 'older reply'},
                    },
                  ],
                  'totalLength': 170,
                },
              },
            },
          },
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ctrl.hasOlderSteps, isTrue);
    expect(ctrl.activeEarliestLoadedStepIndex, 120);
    expect(ctrl.activeTotalStepCount, 170);

    backend.rpcCalls.clear();
    final ok = await ctrl.loadOlderTrajectorySteps(pageSize: 50);
    expect(ok, isTrue);
    final pageCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'RequestAgentStatePageUpdate',
    );
    expect(pageCall.$2['conversationId'], 'conv-paged');
    expect(pageCall.$2['subscriberId'], 'agy_client_flutter');
    expect(
      pageCall.$2['stepPageBounds'],
      equals({'startIndex': 70, 'endIndexExclusive': 120}),
    );
  });

  test('GetTurnDiff parses map fileDiffs and DiscardFileChanges sends workspaceUri and uris', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetTurnDiff'] = {
        'fileDiffs': {
          'file:///workspace/lib/app.dart': {
            'originalContent': 'old\n',
            'modifiedContent': 'new\n',
            'isNewFile': false,
          },
        },
        'totalAdditions': 1,
        'totalDeletions': 1,
        'turnStartIndex': 2,
        'turnEndIndexExclusive': 6,
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-diff');

    backend.rpcCalls.clear();
    final turnDiff = await ctrl.getTurnDiff(5);
    expect(turnDiff, isNotNull);
    expect(turnDiff!.fileDiffs, hasLength(1));
    expect(turnDiff.fileDiffs.first.uri, 'file:///workspace/lib/app.dart');
    expect(turnDiff.totalAdditions, 1);
    expect(turnDiff.totalDeletions, 1);
    final tdCall = backend.rpcCalls.firstWhere((c) => c.$1 == 'GetTurnDiff');
    expect(tdCall.$2['conversationId'], 'conv-diff');
    expect(tdCall.$2['stepIndex'], 5);

    backend.rpcCalls.clear();
    final discarded = await ctrl.discardFileChanges(
      ['file:///workspace/lib/app.dart'],
      workspaceUri: 'file:///workspace',
    );
    expect(discarded, isTrue);
    final discCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'DiscardFileChanges',
    );
    expect(discCall.$2['workspaceUri'], 'file:///workspace');
    expect(discCall.$2['uris'], ['file:///workspace/lib/app.dart']);
  });

  test('Battle Mode RPCs EndBattleMode, EliminateBattleModeArm, and GetBattleWorktreeDiff work end-to-end', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['EliminateBattleModeArm'] = {
        'battleModeInfo': {
          'battleId': 'battle-1',
          'childrenConversationIds': ['arm-2'],
          'endType': 'BATTLE_END_TYPE_UNSPECIFIED',
        },
      }
      ..rpcDataByMethod['GetBattleWorktreeDiff'] = {
        'fileChanges': [
          {
            'uri': 'file:///worktree/lib/main.dart',
            'path': 'lib/main.dart',
            'status': 'M',
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final summary = ConversationSummary.fromMapEntry('parent-1', {
      'summary': 'Battle parent',
      'battleModeInfo': {
        'battleId': 'battle-1',
        'childrenConversationIds': ['arm-1', 'arm-2'],
        'endType': 'BATTLE_END_TYPE_UNSPECIFIED',
      },
    });
    expect(summary.battleModeInfo?.isActive, isTrue);
    expect(summary.battleModeInfo?.childrenConversationIds, ['arm-1', 'arm-2']);

    final diff = await ctrl.getBattleWorktreeDiff(
      armWorkspaceUri: 'file:///worktree',
      parentWorkspaceUri: 'file:///workspace',
    );
    expect(diff, hasLength(1));
    expect(diff.first.path, 'lib/main.dart');

    final remaining = await ctrl.eliminateBattleModeArm(
      sourceConversationId: 'parent-1',
      eliminatedConversationId: 'arm-1',
    );
    expect(remaining?.childrenConversationIds, ['arm-2']);

    final ended = await ctrl.endBattleMode(
      sourceConversationId: 'parent-1',
      winnerConversationId: 'arm-2',
    );
    expect(ended, isTrue);
    final endCall = backend.rpcCalls.firstWhere((c) => c.$1 == 'EndBattleMode');
    expect(endCall.$2['sourceConversationId'], 'parent-1');
    expect(endCall.$2['winnerConversationId'], 'arm-2');
    expect(endCall.$2['endType'], 'BATTLE_END_TYPE_WINNER');
    expect(endCall.$2['mergeStrategy'], 'MERGE_STRATEGY_SAFE_MERGE');
  });

  test('Remote Control pairing secret, sessions stream, and unpair device work cleanly', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['MintRemoteControlPairingSecret'] = {
        'pairingRequired': true,
        'qrSecret': 'sec-abc',
        'pairingCode': '482-910',
        'expiresAtUnix': 1893456000,
        'instanceId': 'inst-1',
        'companionOrigin': 'https://antigravity.google',
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    expect(
      backend.streamCalls.any(
        (s) => s.$2 == 'SubscribeRemoteControlSessions',
      ),
      isTrue,
    );

    final secret = await ctrl.mintRemoteControlPairingSecret();
    expect(secret, isNotNull);
    expect(secret!.pairingCode, '482-910');
    expect(
      secret.pairingLink,
      'https://antigravity.google/?instance=inst-1&secret=sec-abc',
    );

    backend.enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'remote_control_sessions',
          'payload': {
            'sessions': [
              {
                'sessionId': 'sess-1',
                'clientInstanceId': 'phone-1',
                'deviceLabel': 'Pixel 10 Pro',
              },
            ],
          },
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.remoteControlSessions, hasLength(1));
    expect(ctrl.remoteControlSessions.first.displayLabel, 'Pixel 10 Pro');

    backend.rpcCalls.clear();
    final unpaired = await ctrl.unpairRemoteControlDevice('phone-1');
    expect(unpaired, isTrue);
    expect(ctrl.remoteControlSessions, isEmpty);
    final unpairCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'UnpairRemoteControlDevice',
    );
    expect(unpairCall.$2['clientInstanceId'], 'phone-1');
  });

  test('Custom marketplaces, customization states, DeleteSkill, and MCP resources/prompts RPCs work cleanly', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['ListCustomMarketplaces'] = {
        'marketplaces': [
          {
            'name': 'team-plugins',
            'source': 'https://github.com/org/plugins.git',
            'gitRef': 'main',
            'autoSync': true,
          },
        ],
      }
      ..rpcDataByMethod['GetCustomizationStates'] = {
        'states': [
          {
            'path': '/workspace/.agent/rules/style.md',
            'name': 'style',
            'kind': 'rule',
            'enabled': true,
          },
        ],
      }
      ..rpcDataByMethod['ListMcpResources'] = {
        'resources': [
          {
            'serverName': 'docs',
            'uri': 'docs://guide/intro',
            'name': 'Intro Guide',
            'mimeType': 'text/markdown',
          },
        ],
      }
      ..rpcDataByMethod['GetMcpPrompt'] = {
        'description': 'Summarize docs',
        'messages': [
          {
            'role': 'user',
            'content': {'type': 'text', 'text': 'Please summarize the guide.'},
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final markets = await ctrl.refreshCustomMarketplaces();
    expect(markets, hasLength(1));
    expect(markets.first.name, 'team-plugins');

    expect(
      await ctrl.addCustomMarketplace(
        source: 'https://github.com/org/extra.git',
        gitRef: 'v1',
      ),
      isTrue,
    );
    expect(await ctrl.syncCustomMarketplace('team-plugins'), isTrue);
    expect(await ctrl.removeCustomMarketplace('team-plugins'), isTrue);
    expect(ctrl.customMarketplaces, isEmpty);

    final states = await ctrl.refreshCustomizationStates(
      workspaceUris: const ['file:///workspace'],
    );
    expect(states, hasLength(1));
    expect(states.first.name, 'style');

    expect(
      await ctrl.updateCustomization(
        path: '/workspace/.agent/rules/style.md',
        operation: 'UPDATE',
      ),
      isTrue,
    );
    expect(await ctrl.deleteSkill('custom-skill'), isTrue);

    final resources = await ctrl.listMcpResources(serverName: 'docs');
    expect(resources, hasLength(1));
    expect(resources.first.displayLabel, 'Intro Guide');

    final prompt = await ctrl.getMcpPrompt(
      serverName: 'docs',
      name: 'summarize',
    );
    expect(prompt, isNotNull);
    expect(prompt!.previewText, contains('Summarize docs'));
    expect(prompt.previewText, contains('Please summarize the guide.'));
  });

  test('GetCommitDetails, GetGitHubPullRequests, and ImportProjectFromUrl work end-to-end', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetCommitDetails'] = {
        'changedFiles': [
          {
            'uri': 'file:///workspace/lib/main.dart',
            'operation': 'MODIFY',
            'stats': {'additions': 12, 'deletions': 3},
          },
        ],
        'parentCommitIds': ['abc000'],
        'stats': {'additions': 12, 'deletions': 3},
      }
      ..rpcDataByMethod['GetGitHubPullRequests'] = {
        'statuses': [
          {
            'ref': {
              'host': 'github.com',
              'owner': 'Gazyava-Technologies-LTD',
              'repo': 'Repultion',
              'number': 42,
            },
            'url': 'https://github.com/Gazyava-Technologies-LTD/Repultion/pull/42',
            'title': 'Parity PR',
            'state': 'OPEN',
            'reviewState': 'APPROVED',
          },
        ],
      }
      ..rpcDataByMethod['ImportProjectFromUrl'] = {
        'projectName': 'imported-app',
        'projectRootUri': 'file:///imported-app',
        'shouldDownloadFirebaseSkill': true,
        'latestConversationId': 'conv-imported',
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final details = await ctrl.getCommitDetails(
      'def123',
      workspaceUri: 'file:///workspace',
    );
    expect(details, isNotNull);
    expect(details!.changedFiles, hasLength(1));
    expect(details.additions, 12);
    expect(details.deletions, 3);

    final prRef = GitHubPullRequestRef.fromUrl(
      'https://github.com/Gazyava-Technologies-LTD/Repultion/pull/42',
    );
    expect(prRef, isNotNull);
    final statuses = await ctrl.getGitHubPullRequests([prRef!]);
    expect(statuses, hasLength(1));
    expect(statuses.first.title, 'Parity PR');
    expect(statuses.first.reviewState, 'APPROVED');

    final imported = await ctrl.importProjectFromUrl(
      blobId: 'blob-1',
      signature: 'sig-1',
      gcpGroupName: 'grp-1',
    );
    expect(imported, isNotNull);
    expect(imported!.projectName, 'imported-app');
    expect(imported.latestConversationId, 'conv-imported');
  });

  test('CreateDebugBundle, trajectory share/load, external migrations, and Context Providers work end-to-end', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['CreateDebugBundle'] = {
        'bundleUri': 'file:///tmp/debug-bundle.zip',
      }
      ..rpcDataByMethod['CreateTrajectoryShare'] = {
        'url': 'https://antigravity.google/share/abc123',
      }
      ..rpcDataByMethod['LoadSharedTrajectory'] = {
        'cascadeId': 'shared-conv-1',
      }
      ..rpcDataByMethod['DetectExternalAgentMigrations'] = {
        'items': [
          {
            'id': 'claude-rules',
            'title': 'Claude Rules',
            'source': 'Claude Code',
          },
        ],
        'sessions': [
          {
            'id': 'sess-99',
            'title': 'Previous session',
            'source': 'Claude Code',
          },
        ],
      }
      ..rpcDataByMethod['ListContextProviders'] = {
        'providers': [
          {
            'id': 'jira',
            'label': 'Jira Issues',
            'description': 'Search Jira tickets',
          },
        ],
      }
      ..rpcDataByMethod['SearchContext'] = {
        'items': [
          {
            'uri': 'jira://PROJ-123',
            'label': 'PROJ-123 Fix crash',
            'description': 'High priority bug',
          },
        ],
        'cacheTtlSeconds': 60,
        'nextPageToken': 'next-2',
      }
      ..rpcDataByMethod['ResolveContextUri'] = {
        'item': {
          'uri': 'jira://PROJ-123',
          'label': 'PROJ-123 Fix crash',
        },
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final bundleUri = await ctrl.createDebugBundle(includeVoice: false);
    expect(bundleUri, 'file:///tmp/debug-bundle.zip');

    final shareUrl = await ctrl.createTrajectoryShare('conv-1');
    expect(shareUrl, 'https://antigravity.google/share/abc123');

    final loadedId = await ctrl.loadSharedTrajectory(
      'https://antigravity.google/share/abc123',
      openAfterLoad: false,
    );
    expect(loadedId, 'shared-conv-1');

    final detected = await ctrl.detectExternalAgentMigrations();
    expect(detected, isNotNull);
    expect(detected!.items, hasLength(1));
    expect(detected.sessions, hasLength(1));
    expect(
      await ctrl.importExternalAgentMigrations(
        selectedItemIds: const ['claude-rules'],
        selectedSessionIds: const ['sess-99'],
      ),
      isTrue,
    );

    final providers = await ctrl.refreshContextProviders();
    expect(providers, hasLength(1));
    expect(providers.first.displayLabel, 'Jira Issues');

    final search = await ctrl.searchContext(
      providerId: 'jira',
      query: 'crash',
    );
    expect(search, isNotNull);
    expect(search!.items, hasLength(1));
    expect(search.items.first.uri, 'jira://PROJ-123');
    expect(search.nextPageToken, 'next-2');

    final resolved = await ctrl.resolveContextUri(
      providerId: 'jira',
      uri: 'jira://PROJ-123',
    );
    expect(resolved, isNotNull);
    expect(resolved!.displayLabel, 'PROJ-123 Fix crash');
  });

  test('BYOK Gemini API Key status, update, and ListAvailableModels work end-to-end', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetGeminiApiKeyStatus'] = {
        'hasSavedKey': true,
        'supported': true,
        'active': true,
        'savedKeyLength': 39,
        'savedKeySuffix': '9xYz',
      }
      ..rpcDataByMethod['ListAvailableModels'] = {
        'models': [
          {
            'modelId': 'gemini-2.5-pro',
            'displayName': 'Gemini 2.5 Pro',
            'provider': 'google',
            'recommended': true,
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final status = await ctrl.refreshGeminiApiKeyStatus();
    expect(status, isNotNull);
    expect(status!.hasSavedKey, isTrue);
    expect(status.active, isTrue);
    expect(status.maskedPreview, '••••9xYz');

    final setRes = await ctrl.setGeminiApiKey('AIzaTestKey9xYz');
    expect(setRes.ok, isTrue);
    final setCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'SetGeminiApiKey',
    );
    expect(setCall.$2['apiKey'], 'AIzaTestKey9xYz');

    final avail = await ctrl.listAvailableModels(executionIdentity: 'id-1');
    expect(avail, hasLength(1));
    expect(avail.first.id, 'gemini-2.5-pro');
    expect(avail.first.label, 'Gemini 2.5 Pro');
    final listCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'ListAvailableModels',
    );
    expect(listCall.$2['backend'], 2);
    expect(listCall.$2['executionIdentity'], 'id-1');
  });

  test('Editor LSP GetDefinition, GetReferences, and GetHover parse responses cleanly', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetDefinition'] = {
        'locations': [
          {
            'uri': 'file:///workspace/lib/foo.dart',
            'range': {
              'startPosition': {'row': 11, 'col': 4},
              'endPosition': {'row': 11, 'col': 10},
            },
            'linePreview': 'class FooBar {}',
          },
        ],
      }
      ..rpcDataByMethod['GetReferences'] = {
        'locations': [
          {
            'uri': 'file:///workspace/lib/main.dart',
            'range': {
              'startPosition': {'row': 2, 'col': 8},
              'endPosition': {'row': 2, 'col': 14},
            },
            'linePreview': 'final x = FooBar();',
          },
        ],
        'truncated': true,
      }
      ..rpcDataByMethod['GetHover'] = {
        'contents': '```dart\nclass FooBar\n```',
        'range': {
          'startPosition': {'row': 2, 'col': 8},
          'endPosition': {'row': 2, 'col': 14},
        },
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final defs = await ctrl.lspGetDefinition(
      fileUri: 'file:///workspace/lib/main.dart',
      line: 2,
      column: 9,
    );
    expect(defs, hasLength(1));
    expect(defs.first.lineNumber, 12);
    expect(defs.first.linePreview, 'class FooBar {}');

    final refs = await ctrl.lspGetReferences(
      fileUri: 'file:///workspace/lib/main.dart',
      line: 2,
      column: 9,
    );
    expect(refs.locations, hasLength(1));
    expect(refs.truncated, isTrue);

    final hover = await ctrl.lspGetHover(
      fileUri: 'file:///workspace/lib/main.dart',
      line: 2,
      column: 9,
    );
    expect(hover, isNotNull);
    expect(hover!.contents, contains('class FooBar'));
  });

  test('GetSuggestedUserInput, GetInputCompletion, and SendInputCompletionFeedback work cleanly', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetSuggestedUserInput'] = {
        'suggestedUserInput': 'Run the unit tests now',
        'stepIndex': 6,
      }
      ..rpcDataByMethod['GetInputCompletion'] = {
        'completionId': 'cmp-42',
        'startOffset': 12,
        'endOffset': 12,
        'replacement': ' and fix any regressions',
        'outputTextId': 'out-7',
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-suggest');
    backend.rpcCalls.clear();

    final suggested = await ctrl.getSuggestedUserInput();
    expect(suggested, isNotNull);
    expect(suggested!.text, 'Run the unit tests now');
    expect(suggested.stepIndex, 6);

    final comp = await ctrl.getInputCompletion(
      content: 'Run all test',
      cursor: 12,
      completionId: 'cmp-42',
    );
    expect(comp, isNotNull);
    expect(comp!.replacement, ' and fix any regressions');
    expect(comp.outputTextId, 'out-7');

    await ctrl.sendInputCompletionFeedback(
      completionId: 'cmp-42',
      feedback: 1,
      durationMs: 320,
      outputTextId: 'out-7',
    );
    final fbCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'SendInputCompletionFeedback',
    );
    expect(fbCall.$2['completionId'], 'cmp-42');
    expect(fbCall.$2['feedback'], 1);
    expect(fbCall.$2['durationMs'], 320);
    expect(fbCall.$2['outputTextId'], 'out-7');
  });

  test('GetChapterTitles and GetTrajectoryTurns parse chapters and turn summaries cleanly', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetChapterTitles'] = {
        'chapters': [
          {
            'startStepIndex': 0,
            'endStepIndexExclusive': 5,
            'title': 'Setup workspace',
          },
          {
            'startStepIndex': 5,
            'endStepIndexExclusive': 12,
            'title': 'Fix build errors',
          },
        ],
      }
      ..rpcDataByMethod['GetTrajectoryTurns'] = {
        'turns': [
          {
            'stepIndex': 0,
            'turnNumber': 1,
            'title': 'Setup workspace',
            'userPrompt': 'Init project',
            'assistantSummary': 'Initialized cleanly',
            'stepCount': 5,
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-chapters');
    backend.rpcCalls.clear();

    final chapters = await ctrl.getChapterTitles(const [
      (startStepIndex: 0, endStepIndexExclusive: 5),
      (startStepIndex: 5, endStepIndexExclusive: 12),
    ]);
    expect(chapters, hasLength(2));
    expect(chapters.first.title, 'Setup workspace');
    expect(chapters.last.containsStep(7), isTrue);
    expect(ctrl.activeChapters, hasLength(2));

    final turns = await ctrl.getTrajectoryTurns(stepIndices: const [0, 5]);
    expect(turns, hasLength(1));
    expect(turns.first.title, 'Setup workspace');
    expect(turns.first.stepCount, 5);
    final turnsCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'GetTrajectoryTurns',
    );
    expect(
      turnsCall.$2['trajectoryVerbosity'],
      'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
    );
  });

  test('SendAgentMessage, CancelAgentTurn, and DeleteAgentMessage send expected payloads', () async {
    final backend = _ParityBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-coord');
    backend.rpcCalls.clear();

    expect(
      await ctrl.sendAgentMessage(
        recipient: 'worker-conv-1',
        content: 'Please check tests',
        displayTitle: 'worker-1',
      ),
      isTrue,
    );
    final sendCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'SendAgentMessage',
    );
    expect(sendCall.$2['recipient'], 'worker-conv-1');
    expect(sendCall.$2['senderId'], 'conv-coord');
    expect(sendCall.$2['content'], 'Please check tests');

    expect(
      await ctrl.cancelAgentTurn(
        agentId: 'agent-1',
        sessionId: 'sess-1',
        threadId: 'thr-1',
      ),
      isTrue,
    );
    final cancelCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'CancelAgentTurn',
    );
    expect(cancelCall.$2['agentId'], 'agent-1');
    expect(cancelCall.$2['target'], equals({'sessionId': 'sess-1'}));
    expect(cancelCall.$2['backend'], 2);

    expect(
      await ctrl.deleteAgentMessage(
        conversationId: 'conv-coord',
        messageId: 'msg-9',
      ),
      isTrue,
    );
    final delCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'DeleteAgentMessage',
    );
    expect(delCall.$2['conversationId'], 'conv-coord');
    expect(delCall.$2['messageId'], 'msg-9');
  });

  test('Multi-conversation layout supports 3+ concurrent panes with promote and auto-promote', () async {
    final backend = _ParityBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-1');
    await ctrl.openSplitConversation('conv-2');
    await ctrl.pinConversationToMultiPane('conv-3');
    await ctrl.pinConversationToMultiPane('conv-4');

    expect(ctrl.activeCascadeId, 'conv-1');
    expect(ctrl.splitCascadeId, 'conv-2');
    expect(ctrl.extraPaneCascadeIds, ['conv-3', 'conv-4']);
    expect(ctrl.openConversationPaneCount, 4);

    // Promote conv-3 into split; conv-2 stays pinned in extra panes.
    await ctrl.promoteExtraPaneToSplit('conv-3');
    expect(ctrl.splitCascadeId, 'conv-3');
    expect(ctrl.extraPaneCascadeIds, ['conv-4', 'conv-2']);

    // Closing split auto-promotes the next pinned conversation.
    ctrl.closeSplitConversation();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.splitCascadeId, 'conv-4');
    expect(ctrl.extraPaneCascadeIds, ['conv-2']);

    ctrl.unpinConversationFromMultiPane('conv-2');
    expect(ctrl.extraPaneCascadeIds, isEmpty);
  });

  test('DeleteWorktree, CheckoutCommit, GetRepoInfos, and GetCodeActionDiff work end-to-end', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['DeleteWorktree'] = {'success': true}
      ..rpcDataByMethod['GetRepoInfos'] = {
        'repos': [
          {
            'repoUri': 'file:///workspace',
            'currentBranch': 'feat/x',
            'branches': [
              {'name': 'main'},
              {'name': 'feat/x'},
            ],
          },
        ],
      }
      ..rpcDataByMethod['GetCodeActionDiff'] = {
        'diff': {
          'uri': 'file:///workspace/lib/a.dart',
          'originalContent': 'a\n',
          'modifiedContent': 'b\n',
        },
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-git');
    backend.rpcCalls.clear();

    final del = await ctrl.deleteWorktree(
      worktreeDirUri: 'file:///workspace-wt',
      repoUri: 'file:///workspace',
    );
    expect(del.ok, isTrue);

    final co = await ctrl.checkoutCommit(
      'abc1234',
      workspaceUri: 'file:///workspace',
    );
    expect(co.ok, isTrue);

    final repos = await ctrl.getRepoInfos(const ['file:///workspace']);
    expect(repos, hasLength(1));
    expect(repos.first.defaultBranch, 'main');
    expect(repos.first.branches, contains('feat/x'));

    final diff = await ctrl.getCodeActionDiff(3);
    expect(diff, isNotNull);
    expect(diff!.uri, 'file:///workspace/lib/a.dart');
    expect(diff.modifiedContent, 'b\n');
  });

  test('SetWorkspaceTrust updates trust state and sends expected payload', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['SetWorkspaceTrust'] = {
        'status': {
          'trusted': true,
          'state': 'WORKSPACE_TRUST_TRUSTED',
          'paths': ['/workspace/demo'],
        },
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final status = await ctrl.setWorkspaceTrust(
      paths: const ['/workspace/demo'],
      trusted: true,
      projectId: 'proj-1',
    );
    expect(status, isNotNull);
    expect(status!.trusted, isTrue);
    expect(ctrl.workspaceTrustFor('/workspace/demo')?.trusted, isTrue);
    final call = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'SetWorkspaceTrust',
    );
    expect(call.$2['paths'], ['/workspace/demo']);
    expect(call.$2['trusted'], isTrue);
    expect(call.$2['projectId'], 'proj-1');
  });

  test('ListBackgroundTasks hydrates active running background tasks', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['ListBackgroundTasks'] = {
        'tasks': [
          {
            'taskSnapshot': {
              'taskId': 'bg-1',
              'status': 'BACKGROUND_TASK_STATUS_RUNNING',
              'command': 'flutter run',
            },
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-bg');
    backend.rpcCalls.clear();

    final tasks = await ctrl.refreshBackgroundTasks();
    expect(tasks, hasLength(1));
    expect(tasks.first.id, 'bg-1');
    expect(tasks.first.isRunning, isTrue);
    expect(ctrl.activeRunningBackgroundTasks, hasLength(1));
  });

  test('ListNativeMemories returns parsed native memory items', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['ListNativeMemories'] = {
        'available': true,
        'memories': [
          {
            'id': 'mem-1',
            'title': 'Coding style',
            'scope': 'user',
            'content': 'Prefer concise commits in Russian.',
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final res = await ctrl.refreshNativeMemories(includeContent: true);
    expect(res, isNotNull);
    expect(res!.available, isTrue);
    expect(res.memories, hasLength(1));
    expect(res.memories.first.displayTitle, 'Coding style');
    expect(res.memories.first.content, contains('concise commits'));
  });

  test('CompleteMcpOAuth and DisconnectMcpOAuth call expected RPCs', () async {
    final backend = _ParityBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    expect(await ctrl.completeMcpOAuth('github', 'auth-code-99'), isTrue);
    final completeCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'CompleteMcpOAuth',
    );
    expect(completeCall.$2['serverName'], 'github');
    expect(completeCall.$2['authorizationCode'], 'auth-code-99');

    expect(
      await ctrl.disconnectMcpOAuth('github', account: 'work'),
      isTrue,
    );
    final disconnectCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'DisconnectMcpOAuth',
    );
    expect(disconnectCall.$2['serverName'], 'github');
    expect(disconnectCall.$2['account'], 'work');
  });

  test('Customization paths, Cascade plugins, Command plugin resolution, and Build with Google plugins work end-to-end', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['ListCustomizationPathsByFile'] = {
        'pathsFiles': [
          {
            'key': '/home/user/.gemini/rules.json',
            'value': {
              'paths': ['/home/user/shared-rules'],
            },
          },
        ],
      }
      ..rpcDataByMethod['GetAvailableCascadePlugins'] = {
        'plugins': [
          {'id': 'pl-1', 'name': 'android-cli', 'displayName': 'Android CLI'},
        ],
      }
      ..rpcDataByMethod['ResolveCommandPlugin'] = {
        'pluginId': 'pl-1',
        'pluginName': 'android-cli',
        'command': 'android devices',
      }
      ..rpcDataByMethod['GetBuildWithGooglePlugins'] = {
        'plugins': [
          {
            'pluginId': 'gemini-api',
            'displayName': 'Gemini API',
            'installed': false,
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final pathsFiles = await ctrl.listCustomizationPathsByFile();
    expect(pathsFiles, hasLength(1));
    expect(pathsFiles.first.paths, ['/home/user/shared-rules']);

    expect(
      await ctrl.updateCustomizationPathsFile(
        filePath: '/home/user/.gemini/rules.json',
        paths: const ['/home/user/shared-rules', '/extra'],
      ),
      isTrue,
    );

    final cascadePlugins = await ctrl.getAvailableCascadePlugins(
      cascadeId: 'c1',
    );
    expect(cascadePlugins, hasLength(1));
    expect(cascadePlugins.first.name, 'android-cli');

    final resolved = await ctrl.resolveCommandPlugin(
      commandLine: 'android devices',
    );
    expect(resolved, isNotNull);
    expect(resolved!.pluginId, 'pl-1');

    expect(
      await ctrl.includeBundleMember(bundleId: 'b-1', memberId: 'm-1'),
      isTrue,
    );

    final bwg = await ctrl.getBuildWithGooglePlugins();
    expect(bwg, hasLength(1));
    expect(bwg.first.id, 'gemini-api');
    expect(await ctrl.downloadBuildWithGooglePlugin('gemini-api'), isTrue);
  });

  test('GetOnboardingPersonas parses personas and suggestions', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetOnboardingPersonas'] = {
        'personas': [
          {
            'id': 'fullstack',
            'displayName': 'Full-Stack Developer',
            'description': 'Web & backend workflows',
            'skin': 'default',
            'suggestions': ['Build a REST API', 'Audit tests'],
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final res = await ctrl.refreshOnboardingPersonas();
    expect(res, isNotNull);
    expect(res!.personas, hasLength(1));
    expect(res.personas.first.displayName, 'Full-Stack Developer');
    expect(res.personas.first.suggestions, ['Build a REST API', 'Audit tests']);
    expect(ctrl.onboardingPersonas?.personas, hasLength(1));
  });

  test('SaveMediaAsArtifact and DeleteMediaArtifact call expected RPCs', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['SaveMediaAsArtifact'] = {
        'uri': 'file:///artifacts/shot.png',
      }
      ..rpcDataByMethod['DeleteMediaArtifact'] = {'success': true};
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    backend.rpcCalls.clear();

    final savedUri = await ctrl.saveMediaAsArtifact(
      mimeType: 'image/png',
      inlineDataBase64: 'iVBORw0KGgo=',
      description: 'screenshot',
    );
    expect(savedUri, 'file:///artifacts/shot.png');
    final saveCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'SaveMediaAsArtifact',
    );
    expect((saveCall.$2['media'] as Map)['mimeType'], 'image/png');

    expect(await ctrl.deleteMediaArtifact('file:///artifacts/shot.png'), isTrue);
    final delCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'DeleteMediaArtifact',
    );
    expect(delCall.$2['uri'], 'file:///artifacts/shot.png');
  });

  test('Narration stream (StartNarration, SendNarrationTurn, EndNarration) and GetVoiceCallDebug work end-to-end', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetVoiceCallDebug'] = {
        'sessions': [
          {
            'sessionId': 'vc-1',
            'status': 'COMPLETED',
            'summary': '2 turns, 14s',
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-voice');
    backend.rpcCalls.clear();
    backend.streamCalls.clear();

    expect(ctrl.startNarration(userText: 'Explain the diff'), isTrue);
    expect(ctrl.narrationState.active, isTrue);
    final streamCall = backend.streamCalls.firstWhere(
      (s) => s.$2 == 'StartNarration',
    );
    expect(streamCall.$3['userText'], 'Explain the diff');

    backend.enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'narration',
          'payload': {
            'ready': {'sessionId': 'nar-42'},
          },
        },
      ),
    );
    backend.enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'narration',
          'payload': {
            'audio': {'data': 'AAECAw=='},
          },
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.narrationState.ready, isTrue);
    expect(ctrl.narrationState.sessionId, 'nar-42');
    expect(ctrl.narrationState.audioChunksReceived, 1);

    expect(
      await ctrl.sendNarrationTurn(text: 'Continue with tests'),
      isTrue,
    );
    final turnCall = backend.rpcCalls.firstWhere(
      (c) => c.$1 == 'SendNarrationTurn',
    );
    expect(turnCall.$2['sessionId'], 'nar-42');
    expect(turnCall.$2['text'], 'Continue with tests');

    expect(await ctrl.endNarration(), isTrue);
    expect(ctrl.narrationState.active, isFalse);
    final endCall = backend.rpcCalls.firstWhere((c) => c.$1 == 'EndNarration');
    expect(endCall.$2['sessionId'], 'nar-42');

    final debugSessions = await ctrl.getVoiceCallDebug();
    expect(debugSessions, hasLength(1));
    expect(debugSessions.first.sessionId, 'vc-1');
    expect(debugSessions.first.status, 'COMPLETED');
  });

  test('selectConversation syncs activeWorkspaceUri to selected local conversation workspace', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetAllCascadeTrajectories'] = {
        'trajectorySummaries': {
          'conv-agy': {
            'summary': 'AgyClient chat',
            'trajectoryId': 'traj-agy',
            'workspaces': [
              {'workspaceFolderAbsoluteUri': 'file:///workspace/AgyClient'},
            ],
          },
        },
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.refreshConversations();
    await ctrl.openWorkspace('file:///workspace/old-proj');
    expect(ctrl.settings.activeWorkspaceUri, contains('old-proj'));

    await ctrl.selectConversation('conv-agy');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.settings.activeWorkspaceUri, contains('AgyClient'));
  });
}
