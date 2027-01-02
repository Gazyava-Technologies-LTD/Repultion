import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../agy_ffi.dart';
import '../models.dart';
import '../services/desktop.dart';
import '../services/notifications.dart';
import '../session.dart';
import 'queue.dart';
import 'state.dart';

typedef TrajectoryHistoryPage = ({List<dynamic> steps, int stepOffset});

class ConversationHistory {
  ConversationHistory({
    required this._session,
    required this._state,
    required this._rpc,
    required this._queue,
    required this._reportCaught,
    required this._readActiveConversationSummary,
    required this._notify,
    this._desktop,
  });

  final ServerSession _session;
  final ConversationState _state;
  final RpcCall _rpc;
  final MessageQueue _queue;
  final ReportCaught _reportCaught;
  final ConversationSummary? Function() _readActiveConversationSummary;
  final NotifyChanges _notify;
  final DesktopService? _desktop;

  ({int request, Set<String> deleted, Set<String> updated})? _activeRefresh;
  static const int _maxConcurrentPrefetches = 2;
  static const int isolateStepParseThreshold = 40;

  /// Conversations whose known step count exceeds this threshold fetch only the
  /// trailing [initialHistoryPageSize] steps on open and paginate older pages
  /// on demand (saving parse time and RAM on multi-thousand-step chats).
  static const int initialHistoryPaginationThreshold = 250;
  static const int initialHistoryPageSize = 200;

  final Map<(int, String), Future<TrajectoryHistoryPage?>> _inFlightPrefetches =
      {};

  static Map<int, ChatStep> _parseRawStepsSync(
    List<dynamic> rawSteps, {
    int stepOffset = 0,
  }) {
    final parsed = <int, ChatStep>{};
    for (var i = 0; i < rawSteps.length; i++) {
      final item = rawSteps[i];
      if (item is Map<String, dynamic>) {
        final idx = stepOffset + i;
        parsed[idx] = ChatStep.fromJson(idx, item);
      }
    }
    return parsed;
  }

  /// Parses raw trajectory JSON steps off the UI isolate when the conversation
  /// exceeds [isolateStepParseThreshold], preventing hover-prefetch and cold
  /// conversation switches from dropping frames.
  ///
  /// Inside `flutter test` (`FakeAsync`), spawning a real OS isolate would
  /// deadlock synchronous `testWidgets` callers that do not wrap
  /// `selectConversation` in `tester.runAsync`, so tests default to inline
  /// parsing unless [useIsolate] is explicitly passed as `true`.
  static Future<Map<int, ChatStep>> parseTrajectoryStepsAsync(
    List<dynamic> rawSteps, {
    int stepOffset = 0,
    bool? useIsolate,
  }) {
    final allowIsolate =
        useIsolate ?? (Platform.environment['FLUTTER_TEST'] != 'true');
    if (!allowIsolate || rawSteps.length < isolateStepParseThreshold) {
      return Future.value(_parseRawStepsSync(rawSteps, stepOffset: stepOffset));
    }
    return Isolate.run(
      () => _parseRawStepsSync(rawSteps, stepOffset: stepOffset),
    );
  }

  void clearPrefetches() => _inFlightPrefetches.clear();

  /// Silently pre-warms a sidebar conversation on hover by fetching its steps
  /// (and triggering `LoadTrajectory` on cold server-side trajectories) and
  /// storing the parsed snapshot in the LRU cache. If the user clicks the
  /// conversation while this fetch is in flight, [readTrajectoryHistory] joins
  /// the same request instead of issuing a duplicate RPC.
  Future<void> prefetchConversation(String cascadeId) async {
    if (_session.disposed ||
        _session.switchingProfile ||
        !_session.serverStatus.isRunning ||
        cascadeId.isEmpty) {
      return;
    }
    final context = _session.serverContext;
    if (_state.activeCascadeId == cascadeId ||
        _state.splitCascadeId == cascadeId ||
        _state.failedHistoryLoads.contains(cascadeId) ||
        _state.conversationCache.hasValid(cascadeId, serverContext: context)) {
      return;
    }
    final key = (context, cascadeId);
    if (_inFlightPrefetches.containsKey(key) ||
        _inFlightPrefetches.length >= _maxConcurrentPrefetches) {
      return;
    }
    bool isStillValid() =>
        !_session.disposed &&
        !_session.switchingProfile &&
        _session.serverStatus.isRunning &&
        _session.serverContext == context;

    Future<TrajectoryHistoryPage?> run() async {
      try {
        final page = await _fetchTrajectoryStepsPage(
          cascadeId,
          isCurrent: isStillValid,
        );
        if (!isStillValid() || page.steps.isEmpty) return page;
        // Skip caching if the user already opened this conversation while we
        // were fetching (selectConversation will handle it directly).
        if (_state.activeCascadeId != cascadeId) {
          final parsed = await parseTrajectoryStepsAsync(
            page.steps,
            stepOffset: page.stepOffset,
          );
          if (!isStillValid() || _state.activeCascadeId == cascadeId) {
            return page;
          }
          if (parsed.isNotEmpty) {
            _state.conversationCache.putStepsOnly(
              cascadeId,
              serverContext: context,
              steps: parsed,
            );
          }
        }
        return page;
      } catch (e) {
        _reportCaught('PREFETCH_CONVERSATION', e, null, 'DEBUG');
        return null;
      } finally {
        _inFlightPrefetches.remove(key);
      }
    }

    final future = run();
    _inFlightPrefetches[key] = future;
    await future;
  }

  Future<void> refreshConversations() async {
    if (!_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_state.conversationRefreshRequest;
    final deletedDuringRefresh = <String>{};
    final updatedDuringRefresh = <String>{};
    final activeRefresh = (
      request: request,
      deleted: deletedDuringRefresh,
      updated: updatedDuringRefresh,
    );
    _activeRefresh = activeRefresh;
    bool current() =>
        !_session.disposed &&
        context == _session.serverContext &&
        request == _state.conversationRefreshRequest;
    try {
      final resp = await _rpc('GetAllCascadeTrajectories', {
        'excludeSubtrajectories': true,
      });
      if (!current()) return;

      // Launch the remaining independent discovery RPCs (disk search + local
      // and cloud project listings) concurrently so slow cloud/disk calls
      // overlap instead of stacking sequentially.
      final searchFuture =
          _rpc('SearchConversations', {'query': '', 'limit': 200}).then<
            Map<String, dynamic>?
          >(
            (resp) => resp,
            onError: (Object e) {
              if (current()) _reportCaught('CLOUD_SUMMARIES', e, null, 'DEBUG');
              return null;
            },
          );
      final localProjectsFuture = _rpc('ListProjects').then<
        Map<String, dynamic>?
      >(
        (resp) => resp,
        onError: (Object e) {
          if (current()) _reportCaught('PROJECTS', e);
          return null;
        },
      );
      final cloudProjectsFuture =
          _rpc(
            'ListProjects',
            {'backend': 'BACKEND_TYPE_REMOTE_AICODE'},
            kLanguageServerService,
            const Duration(seconds: 8),
          ).then<Map<String, dynamic>?>(
            (resp) => resp,
            onError: (Object e) {
              if (current()) _reportCaught('CLOUD_PROJECTS', e, null, 'DEBUG');
              return null;
            },
          );

      final summaries = resp['trajectorySummaries'];
      final hiddenIds = <String>{
        ..._state.hiddenConversationIds,
        for (final entry in _state.streamedSummaries.entries)
          if (entry.value.isHiddenFromSidebar) entry.key,
        for (final entry in _state.sideQuestionEntries) entry.cascadeId,
        ...deletedDuringRefresh,
      };
      final byId = <String, ConversationSummary>{
        for (final entry in _state.streamedSummaries.entries)
          if (!entry.value.isHiddenFromSidebar &&
              !deletedDuringRefresh.contains(entry.key))
            entry.key: entry.value,
      };
      final getAllIds = <String>{};
      final summaryUpdates =
          <
            String,
            ({
              ConversationSummary summary,
              ({({String status, bool idle}) state, bool inferredFromNotFullyIdle})?
              detailedState,
              int prevStepCount,
            })
          >{};
      if (summaries is Map<String, dynamic>) {
        summaries.forEach((id, val) {
          if (val is Map<String, dynamic>) {
            if (deletedDuringRefresh.contains(id)) return;
            getAllIds.add(id);
            final earlyUpdated = updatedDuringRefresh.contains(id);
            if (!earlyUpdated || _state.knownTrajectoryIdFor(id) == null) {
              _state.recordTrajectoryId(id, extractTrajectoryId(val));
            }
            final parsed = ConversationSummary.fromMapEntry(id, val);
            if (parsed.parentConversationId.isNotEmpty) {
              _state.sideQuestionParentIds[id] = parsed.parentConversationId;
            }
            if (parsed.isHiddenFromSidebar) {
              if (earlyUpdated) return;
              hiddenIds.add(id);
              _state.hiddenConversationIds.add(id);
              byId.remove(id);
              return;
            }
            if (!earlyUpdated &&
                !_state.sideQuestionEntries.any((e) => e.cascadeId == id) &&
                _explicitlyUnhidesConversation(val, parsed)) {
              hiddenIds.remove(id);
              _state.hiddenConversationIds.remove(id);
            }
            if (parsed.isCloud) _state.sessionCloudConversations.remove(id);
            if (!earlyUpdated && _queue.messageQueues.containsKey(id)) {
              final notIdle = val['notFullyIdle'];
              final detailed = ConversationState.runStateDetailed(
                val.containsKey('status') ? parsed.status : null,
                notIdle is bool ? !notIdle : null,
              );
              summaryUpdates[id] = (
                summary: parsed,
                detailedState: detailed,
                prevStepCount: _state.summaryFor(id)?.stepCount ?? 0,
              );
            }
            final prev = byId[id];
            if (earlyUpdated) {
              if (prev != null) {
                byId[id] = _mergeStreamedSummary(parsed, prev);
              }
              return;
            }
            byId[id] = prev != null && prev.isCloud && !parsed.isCloud
                ? parsed.copyWith(
                    isCloud: true,
                    projectId: parsed.projectId.isNotEmpty
                        ? parsed.projectId
                        : prev.projectId,
                  )
                : parsed;
          }
        });
      }

      final (searchResp, localListResp, cloudListResp) = await (
        searchFuture,
        localProjectsFuture,
        cloudProjectsFuture,
      ).wait;
      if (!current()) return;

      // Merge full conversation index (historical on-disk chats + workspaceName).
      if (searchResp != null) {
        final results = searchResp['results'] as List<dynamic>? ?? const [];
        for (final r in results.whereType<Map<String, dynamic>>()) {
          final item = ConversationSummary.fromSearchResult(r);
          if (item.cascadeId.isEmpty ||
              item.isHiddenFromSidebar ||
              hiddenIds.contains(item.cascadeId) ||
              deletedDuringRefresh.contains(item.cascadeId)) {
            continue;
          }
          final existing = byId[item.cascadeId];
          if (existing == null) {
            byId[item.cascadeId] = item;
          } else if ((!existing.isCloud && item.isCloud) ||
              (existing.workspaceName.isEmpty &&
                  item.workspaceName.isNotEmpty)) {
            byId[item.cascadeId] = existing.copyWith(
              title: existing.title != 'New Conversation'
                  ? existing.title
                  : item.title,
              snippet: item.snippet.isNotEmpty
                  ? item.snippet
                  : existing.snippet,
              workspaceName: existing.workspaceName.isNotEmpty
                  ? existing.workspaceName
                  : item.workspaceName,
              lastModifiedTime:
                  existing.lastModifiedTime ?? item.lastModifiedTime,
              isCloud: existing.isCloud || item.isCloud,
              projectId: existing.projectId.isNotEmpty
                  ? existing.projectId
                  : item.projectId,
            );
          }
        }
      }

      // Also load projects from Antigravity 2.0 Hub (both local and Cloud)
      // and link conversations by project ID or exact workspace.
      try {
        final localIds = <String>{};
        final cloudIds = <String>{};
        final localListed = localListResp != null;
        final cloudListed = cloudListResp != null;
        if (localListResp != null) {
          for (final e
              in (localListResp['projectIds'] as List<dynamic>? ?? const [])) {
            final s = e.toString();
            if (s.isNotEmpty) localIds.add(s);
          }
        }
        if (cloudListResp != null) {
          for (final e
              in (cloudListResp['projectIds'] as List<dynamic>? ?? const [])) {
            final s = e.toString();
            if (s.isNotEmpty) cloudIds.add(s);
          }
        }

        final ids = {...localIds, ...cloudIds}.toList();
        if (!current()) return;
        if (localListed || cloudListed) {
          final readResp = ids.isEmpty
              ? const <String, dynamic>{}
              : await _rpc('ReadProjects', {'ids': ids});
          if (!current()) return;
          final rawProjects =
              readResp['projects'] as List<dynamic>? ?? const [];
          final projectsById = <String, ProjectItem>{};
          final conversationIdsByProject = <String, Set<String>>{};
          for (final raw in rawProjects.whereType<Map<String, dynamic>>()) {
            final project = ProjectItem.fromJson(raw);
            if (!ids.contains(project.id)) continue;
            // Keep the first project's metadata and every conversation link.
            projectsById.putIfAbsent(project.id, () => project);
            (conversationIdsByProject[project.id] ??= <String>{})
                .addAll(project.conversationIds);
          }
          final fetched = projectsById.values;
          final parsedProjects = [
            for (final project in _state.projects)
              if (!ids.contains(project.id) &&
                  (project.isCloud ? !cloudListed : !localListed))
                project,
          ];
          bool isCloud(ProjectItem project) =>
              project.isCloud ||
              (cloudIds.contains(project.id) && !localIds.contains(project.id));
          final projectNames = <String, Set<String>>{};
          for (final project in [...fetched, ...parsedProjects]) {
            if (isCloud(project) || project.archived) continue;
            final keys = {
              project.name.toLowerCase(),
              for (final uri in project.workspaceUris)
                p.basename(p.normalize(fileUriToPath(uri))).toLowerCase(),
            };
            for (final key in keys) {
              if (key.isNotEmpty) (projectNames[key] ??= {}).add(project.id);
            }
          }
          for (final proj in fetched) {
            final conversationIds = conversationIdsByProject[proj.id]!;
            final isCloudProj = isCloud(proj);
            if (isCloudProj) {
              for (final cid in conversationIds) {
                if (cid.isEmpty ||
                    hiddenIds.contains(cid) ||
                    deletedDuringRefresh.contains(cid)) {
                  continue;
                }
                final ex = byId[cid];
                if (ex == null) {
                  byId[cid] = ConversationSummary(
                    cascadeId: cid,
                    trajectoryId: cid,
                    title: 'Cloud Conversation',
                    lastModifiedTime: proj.updatedAt,
                    isCloud: true,
                    projectId: proj.id,
                  );
                } else if (!ex.isCloud || ex.projectId.isEmpty) {
                  byId[cid] = ex.copyWith(
                    isCloud: true,
                    projectId: ex.projectId.isNotEmpty ? ex.projectId : proj.id,
                  );
                }
              }
            }
            if (proj.archived) continue;
            final matchedIds = [
              for (final cid in conversationIds)
                if (!hiddenIds.contains(cid) &&
                    !deletedDuringRefresh.contains(cid))
                  cid,
            ];
            for (final conv in byId.values) {
              final matchesByProject =
                  conv.projectId.isNotEmpty && conv.projectId == proj.id;
              final matchesByWorkspace =
                  conv.projectId.isEmpty &&
                  !isCloudProj &&
                  (conv.workspaceUris.any(
                        (uri) => proj.workspaceUris.any(
                          (workspace) => _state.sameWorkspace(uri, workspace),
                        ),
                      ) ||
                      (conv.workspaceUris.isEmpty &&
                          projectNames[conv.workspaceName.toLowerCase()]
                                  ?.singleOrNull ==
                              proj.id));
              if ((matchesByProject || matchesByWorkspace) &&
                  !matchedIds.contains(conv.cascadeId)) {
                matchedIds.add(conv.cascadeId);
              }
            }
            // Sort conversations within each project by recency.
            matchedIds.sort((a, b) {
              final ta = byId[a]?.lastModifiedTime ?? DateTime(1970);
              final tb = byId[b]?.lastModifiedTime ?? DateTime(1970);
              return tb.compareTo(ta);
            });
            parsedProjects.add(
              ProjectItem(
                id: proj.id,
                name: proj.name,
                conversationIds: matchedIds,
                workspaceUris: proj.workspaceUris,
                archived: proj.archived,
                isCloud: isCloudProj,
                updatedAt: matchedIds.isNotEmpty
                    ? (byId[matchedIds.first]?.lastModifiedTime ??
                          proj.updatedAt)
                    : proj.updatedAt,
              ),
            );
          }
          final projectOrder = {
            for (final (index, project) in parsedProjects.indexed)
              project.id: index,
          };
          parsedProjects.sort((a, b) {
            final ta = a.updatedAt ?? DateTime(1970);
            final tb = b.updatedAt ?? DateTime(1970);
            final recency = tb.compareTo(ta);
            return recency != 0
                ? recency
                : projectOrder[a.id]!.compareTo(projectOrder[b.id]!);
          });
          _state.projects = parsedProjects;
        }
      } catch (e) {
        _reportCaught('PROJECTS', e);
      }
      if (!current()) return;

      // Keep cloud conversations created in this session visible with the cloud badge
      // even if the remote backend has not indexed them yet or ended in an error.
      _state.sessionCloudConversations.removeWhere(
        (id, _) => byId[id]?.isCloud == true,
      );
      for (final entry in _state.sessionCloudConversations.entries) {
        final existing = byId[entry.key];
        if (existing == null) {
          byId[entry.key] = entry.value;
        } else if (!existing.isCloud) {
          byId[entry.key] = ConversationSummary(
            cascadeId: existing.cascadeId,
            trajectoryId: existing.trajectoryId,
            title: existing.title != 'New Conversation'
                ? existing.title
                : entry.value.title,
            snippet: existing.snippet,
            workspaceName: existing.workspaceName,
            stepCount: existing.stepCount,
            status: existing.status,
            lastModifiedTime:
                existing.lastModifiedTime ?? entry.value.lastModifiedTime,
            createdTime: existing.createdTime ?? entry.value.createdTime,
            workspaceUris: existing.workspaceUris,
            notFullyIdle: existing.notFullyIdle,
            waitingStepCount: existing.waitingStepCount,
            backgroundTaskCount: existing.backgroundTaskCount,
            hasRunningSubagents: existing.hasRunningSubagents,
            pinned: existing.pinned,
            starred: existing.starred,
            archived: existing.archived,
            isCloud: true,
          );
        }
      }

      for (final id in deletedDuringRefresh) {
        byId.remove(id);
        summaryUpdates.remove(id);
      }
      for (final id in updatedDuringRefresh) {
        summaryUpdates.remove(id);
        final next = _state.streamedSummaries[id];
        if (next == null || next.isHiddenFromSidebar) {
          byId.remove(id);
          continue;
        }
        byId[id] = _mergeStreamedSummary(byId[id], next);
      }
      if (deletedDuringRefresh.isNotEmpty || updatedDuringRefresh.isNotEmpty) {
        _relinkProjects(byId, removedIds: deletedDuringRefresh);
      }

      for (final id in getAllIds) {
        if (deletedDuringRefresh.contains(id) ||
            updatedDuringRefresh.contains(id)) {
          continue;
        }
        final refreshed = byId[id];
        if (refreshed != null && _state.streamedSummaries.containsKey(id)) {
          _state.streamedSummaries[id] = refreshed;
        }
      }

      final parsed = byId.values.toList()
        ..sort((a, b) {
          final ta = a.lastModifiedTime ?? a.createdTime ?? DateTime(1970);
          final tb = b.lastModifiedTime ?? b.createdTime ?? DateTime(1970);
          return tb.compareTo(ta);
        });
      final previousActive = _readActiveConversationSummary();
      final previousListedActive = _state.listedSummary(_state.activeCascadeId);
      final previousSplit = _state.splitSummaryState;
      _state.conversations = parsed;
      for (final entry in summaryUpdates.entries) {
        final id = entry.key;
        if (deletedDuringRefresh.contains(id) ||
            id == _state.activeCascadeId ||
            id == _state.splitCascadeId) {
          continue;
        }
        final queue = _queue.messageQueues[id];
        if (queue == null) continue;
        final info = entry.value;
        final streamedStepCount = _state.streamedSummaries[id]?.stepCount ?? 0;
        final knownStepCount = _queue.knownSteps[id]?.stepCount ?? 0;
        final minFreshStepCount = streamedStepCount > knownStepCount
            ? streamedStepCount
            : knownStepCount;
        if (info.summary.stepCount < minFreshStepCount) continue;
        final detailed = info.detailedState;
        final state = detailed?.state;
        final previousRun = _state.stateFor(id);
        if (detailed != null && state != null) {
          _queue.bumpAgentStateEpoch(id);
          _state.setRunState(
            id,
            detailed.state,
            inferredFromNotFullyIdle: detailed.inferredFromNotFullyIdle,
          );
        }
        final hasPending = queue.pendingTurns.isNotEmpty;
        final newStep = hasPending
            ? _queue.hasObservedSummaryStepCount(id, info.summary.stepCount)
            : info.summary.stepCount > info.prevStepCount;
        if (state != null || newStep) {
          final upperStatus = state?.status.toUpperCase() ?? '';
          final isRunningOrWaiting =
              upperStatus.contains('RUNNING') ||
              upperStatus.contains('WAITING');
          _queue.updateQueueReadiness(
            id,
            ready: state?.idle == true,
            observedSummaryStepCount:
                hasPending &&
                    (newStep ||
                        (state != null && state.status != previousRun.status))
                ? info.summary.stepCount
                : null,
            runningBeforeEpoch:
                isRunningOrWaiting && previousRun.idle && !newStep
                ? _queue.agentStateEpochFor(id)
                : null,
          );
        }
      }
      _notify({
        ChangeSlice.sidebar,
        ChangeSlice.conversation,
        ..._state.summaryPaneChanges(
          previousActive,
          previousListedActive,
          previousSplit,
        ),
      });
    } catch (e) {
      if (!current()) return;
      _session.lastError = e.toString();
      _notify({});
    } finally {
      if (identical(_activeRefresh, activeRefresh)) _activeRefresh = null;
    }
  }

  /// A summary's step count is only a hint, not proof that the backend
  /// honored stepOffset. Verify a nonzero-offset reply with a short request
  /// from its last distinct terminal step. A matching overlap and the exact
  /// expected suffix length establish the offset; otherwise use a zero-offset
  /// snapshot instead of assigning guessed absolute indices.
  ///
  /// The terminal anchor avoids a full fetch when the running tail changes
  /// between the two reads. Retain the refreshed suffix at its verified index.
  static Future<TrajectoryHistoryPage?> verifyTrajectoryPageOffset({
    required List<dynamic> steps,
    required int requestedOffset,
    required Future<Map<String, dynamic>> Function(int offset) fetch,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) return null;
    if (requestedOffset <= 0) return (steps: steps, stepOffset: 0);
    var anchor = steps.length - 1;
    while (anchor > 0) {
      final item = steps[anchor];
      final status = item is Map ? item['status']?.toString() ?? '' : '';
      if (ChatStep.isTerminalStepStatus(status) &&
          !jsonEquals(item, steps.first)) {
        break;
      }
      anchor--;
    }
    if (anchor > 0) {
      try {
        final probe = await fetch(requestedOffset + anchor);
        if (!isCurrent()) return null;
        final probeSteps = probe['steps'];
        if (probeSteps is List<dynamic> &&
            probeSteps.isNotEmpty &&
            probeSteps.length == steps.length - anchor &&
            jsonEquals(probeSteps.first, steps[anchor])) {
          return (
            steps: [...steps.take(anchor), ...probeSteps],
            stepOffset: requestedOffset,
          );
        }
      } catch (_) {
        // Some servers reject the probe offset. The zero-offset read below
        // is the safe compatibility fallback.
        if (!isCurrent()) return null;
      }
    }
    final full = await fetch(0);
    if (!isCurrent()) return null;
    final raw = full['steps'];
    if (raw != null && raw is! List<dynamic>) {
      throw StateError('Invalid full trajectory response.');
    }
    return (steps: raw as List<dynamic>? ?? const [], stepOffset: 0);
  }

  Future<TrajectoryHistoryPage> _fetchTrajectoryStepsPage(
    String cascadeId, {
    required bool Function() isCurrent,
    int? stepOffsetOverride,
  }) async {
    final knownCount = _state.summaryFor(cascadeId)?.stepCount ?? 0;
    final requestedOffset =
        stepOffsetOverride ??
        (knownCount > initialHistoryPaginationThreshold
            ? knownCount - initialHistoryPageSize
            : 0);
    final baseParams = <String, dynamic>{'cascadeId': cascadeId};
    Future<Map<String, dynamic>> fetch(int offset) => _rpc(
      'GetCascadeTrajectorySteps',
      offset > 0
          ? <String, dynamic>{
              'cascadeId': cascadeId,
              'stepOffset': offset,
              'trajectoryVerbosity': 'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
            }
          : baseParams,
    );
    var response = await fetch(requestedOffset);
    if (!isCurrent()) return (steps: const [], stepOffset: 0);
    _state.recordTrajectoryId(cascadeId, extractTrajectoryId(response));
    var steps = response['steps'] as List<dynamic>? ?? const [];
    var effectiveOffset = requestedOffset;
    if (steps.isEmpty && isCurrent()) {
      await _rpc('LoadTrajectory', baseParams);
      if (!isCurrent()) return (steps: const [], stepOffset: 0);
      response = await fetch(requestedOffset);
      if (!isCurrent()) return (steps: const [], stepOffset: 0);
      _state.recordTrajectoryId(cascadeId, extractTrajectoryId(response));
      steps = response['steps'] as List<dynamic>? ?? const [];
      // If summary.stepCount was stale/higher than actual length, retry from 0.
      if (steps.isEmpty && requestedOffset > 0 && isCurrent()) {
        response = await _rpc('GetCascadeTrajectorySteps', baseParams);
        if (!isCurrent()) return (steps: const [], stepOffset: 0);
        _state.recordTrajectoryId(cascadeId, extractTrajectoryId(response));
        steps = response['steps'] as List<dynamic>? ?? const [];
        effectiveOffset = 0;
      }
    }
    final verified = await verifyTrajectoryPageOffset(
      steps: steps,
      requestedOffset: effectiveOffset,
      fetch: fetch,
      isCurrent: isCurrent,
    );
    return verified ?? (steps: const [], stepOffset: 0);
  }

  /// Fetches an explicit `[startIndex, endIndexExclusive)` slice of older steps
  /// via `GetCascadeTrajectorySteps(stepOffset: startIndex)` as a fallback when
  /// `RequestAgentStatePageUpdate` is unavailable.
  Future<TrajectoryHistoryPage> fetchTrajectoryStepSlice(
    String cascadeId, {
    required int startIndex,
    required int endIndexExclusive,
    required bool Function() isCurrent,
  }) async {
    final safeStart = startIndex < 0 ? 0 : startIndex;
    final desiredCount = endIndexExclusive - safeStart;
    if (desiredCount <= 0) return (steps: const [], stepOffset: safeStart);
    Future<Map<String, dynamic>> fetch(int offset) =>
        _rpc('GetCascadeTrajectorySteps', {
          'cascadeId': cascadeId,
          if (offset > 0) 'stepOffset': offset,
          'trajectoryVerbosity': 'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
        });
    final response = await fetch(safeStart);
    if (!isCurrent()) return (steps: const [], stepOffset: safeStart);
    final raw = response['steps'] as List<dynamic>? ?? const [];
    final page = await verifyTrajectoryPageOffset(
      steps: raw,
      requestedOffset: safeStart,
      fetch: fetch,
      isCurrent: isCurrent,
    );
    if (page == null) return (steps: const [], stepOffset: safeStart);
    final start = safeStart - page.stepOffset;
    if (start >= page.steps.length) {
      return (steps: const [], stepOffset: safeStart);
    }
    final sliceEnd = (start + desiredCount).clamp(start, page.steps.length);
    return (steps: page.steps.sublist(start, sliceEnd), stepOffset: safeStart);
  }

  Future<TrajectoryHistoryPage> readTrajectoryHistoryPage(
    String cascadeId, {
    required bool Function() isCurrent,
    bool joinPrefetch = false,
  }) async {
    if (joinPrefetch) {
      final inFlight = _inFlightPrefetches[(_session.serverContext, cascadeId)];
      if (inFlight != null) {
        final prefetched = await inFlight;
        if (!isCurrent()) return (steps: const [], stepOffset: 0);
        if (prefetched != null) return prefetched;
      }
    }
    return _fetchTrajectoryStepsPage(cascadeId, isCurrent: isCurrent);
  }

  Future<List<dynamic>> readTrajectoryHistory(
    String cascadeId, {
    required bool Function() isCurrent,
    bool joinPrefetch = false,
  }) async => (await readTrajectoryHistoryPage(
    cascadeId,
    isCurrent: isCurrent,
    joinPrefetch: joinPrefetch,
  )).steps;

  /// Reconciles server [rawSteps] into [steps] when [steps] was hydrated from
  /// the LRU cache prior to awaiting [readTrajectoryHistory]. Only indices that
  /// were not updated by live stream frames since [preLoad] are touched.
  ({bool changed, bool observedTurn}) reconcileCachedTrajectoryHistory(
    SplayTreeMap<int, ChatStep> steps,
    List<dynamic> rawSteps, {
    required String cascadeId,
    required Map<int, ChatStep> preLoad,
    required bool isCloud,
    required bool allowPruneTrailing,
    int stepOffset = 0,
  }) {
    final split = identical(steps, _state.splitStepsByIndex);
    assert(identical(steps, _state.activeStepsByIndex) || split);
    final matchesPane =
        cascadeId == (split ? _state.splitCascadeId : _state.activeCascadeId);
    var changed = false;
    for (var i = 0; i < rawSteps.length; i++) {
      final item = rawSteps[i];
      if (item is! Map<String, dynamic>) continue;
      final index = stepOffset + i;
      final existing = steps[index];
      final prev = preLoad[index];
      // Do not clobber a step that already received a fresher stream update.
      if (!identical(existing, prev)) continue;
      if (prev != null && prev.matchesRawJson(item)) continue;

      final resolved = _state.resolveIncomingStep(
        cascadeId,
        index,
        item,
        existingStep: prev,
      );
      ChatStep step;
      if (resolved == null) {
        if (prev != null) continue;
        final sanitized = Map<String, dynamic>.of(item)
          ..remove('requestedInteraction')
          ..remove('requested_interaction');
        if ((sanitized['status']?.toString() ?? '')
            .toUpperCase()
            .contains('WAITING')) {
          sanitized['status'] = '';
        }
        step = ChatStep.fromJson(index, sanitized, interactionResumed: true);
      } else {
        step = resolved;
      }
      if (isCloud && prev != null && isCloudStepRegression(prev, step)) {
        continue;
      }
      if (step.kind == ChatStepKind.userInput) {
        _queue.recordObservedUserStep(cascadeId, step);
        if (matchesPane) {
          step = _queue.confirmUserStep(step, split: split);
        }
      }
      steps[index] = step;
      changed = true;
    }

    if (allowPruneTrailing && !isCloud) {
      final endExclusive = stepOffset + rawSteps.length;
      final staleTrailing = [
        for (final idx in steps.keys)
          if (idx >= endExclusive &&
              preLoad.containsKey(idx) &&
              identical(steps[idx], preLoad[idx]))
            idx,
      ];
      if (staleTrailing.isNotEmpty) {
        final staleSet = staleTrailing.toSet();
        for (final idx in staleTrailing) {
          steps.remove(idx);
        }
        if (!split) {
          _state.stepTokenUsage.removeWhere((idx, _) => staleSet.contains(idx));
          _state.genCallUsage.removeWhere(
            (_, rec) => staleSet.contains(rec.maxStep),
          );
        }
        changed = true;
      }
    }

    if (changed) {
      _state.invalidateSteps(split: split);
    }
    _queue.recordKnownSteps(cascadeId, steps);
    return (
      changed: changed,
      observedTurn: _queue.hasObservedPendingTurn(cascadeId, steps.values),
    );
  }

  bool mergeTrajectoryHistory(
    SplayTreeMap<int, ChatStep> steps,
    List<dynamic> rawSteps, {
    String? cascadeId,
    Map<int, ChatStep>? preParsed,
    int stepOffset = 0,
  }) {
    final split = identical(steps, _state.splitStepsByIndex);
    assert(identical(steps, _state.activeStepsByIndex) || split);
    final matchesPane =
        cascadeId != null &&
        cascadeId == (split ? _state.splitCascadeId : _state.activeCascadeId);
    var changed = false;
    for (var i = 0; i < rawSteps.length; i++) {
      final item = rawSteps[i];
      if (item is! Map<String, dynamic>) continue;
      final index = stepOffset + i;
      final existing = steps[index];
      final shouldReplaceEmptyUser =
          existing != null &&
          existing.kind == ChatStepKind.userInput &&
          existing.text.trim().isEmpty &&
          existing.mediaBase64.isEmpty &&
          !existing.matchesRawJson(item);
      if (existing == null || shouldReplaceEmptyUser) {
        final pre = preParsed?[index];
        final canUsePreParsed =
            pre != null &&
            !pre.waitingForInteraction &&
            pre.requestedInteraction == null;
        final resolved = canUsePreParsed
            ? pre
            : (cascadeId == null
                  ? ChatStep.fromJson(index, item)
                  : _state.resolveIncomingStep(
                      cascadeId,
                      index,
                      item,
                      existingStep: existing,
                    ));
        var step = resolved;
        if (step == null) {
          final sanitized = Map<String, dynamic>.of(item)
            ..remove('requestedInteraction')
            ..remove('requested_interaction');
          if ((sanitized['status']?.toString() ?? '')
              .toUpperCase()
              .contains('WAITING')) {
            sanitized['status'] = '';
          }
          step = ChatStep.fromJson(
            index,
            sanitized,
            interactionResumed: true,
          );
        }
        if (step.kind == ChatStepKind.userInput) {
          _queue.recordObservedUserStep(cascadeId, step);
          if (matchesPane) {
            step = _queue.confirmUserStep(step, split: split);
          }
        }
        steps[index] = step;
        changed = true;
      }
    }
    if (changed) {
      _state.invalidateSteps(split: split);
    }
    if (cascadeId == null) return false;
    _queue.recordKnownSteps(cascadeId, steps);
    return _queue.hasObservedPendingTurn(cascadeId, steps.values);
  }

  ConversationSummary _mergeStreamedSummary(
    ConversationSummary? prev,
    ConversationSummary next,
  ) {
    final prevHasRealTid =
        prev != null &&
        prev.trajectoryId.isNotEmpty &&
        prev.trajectoryId != prev.cascadeId;
    final nextHasRealTid =
        next.trajectoryId.isNotEmpty && next.trajectoryId != next.cascadeId;
    if (prev != null &&
        ((prev.workspaceName.isNotEmpty && next.workspaceName.isEmpty) ||
            (prev.workspaceUris.isNotEmpty && next.workspaceUris.isEmpty) ||
            (prevHasRealTid && !nextHasRealTid) ||
            (prev.isCloud && !next.isCloud) ||
            (prev.title != 'New Conversation' &&
                next.title == 'New Conversation') ||
            (prev.projectId.isNotEmpty && next.projectId.isEmpty))) {
      return next.copyWith(
        trajectoryId: nextHasRealTid
            ? next.trajectoryId
            : (prevHasRealTid ? prev.trajectoryId : next.trajectoryId),
        title: next.title != 'New Conversation' ? next.title : prev.title,
        snippet: next.snippet.isNotEmpty ? next.snippet : prev.snippet,
        workspaceName: next.workspaceName.isNotEmpty
            ? next.workspaceName
            : prev.workspaceName,
        lastModifiedTime: next.lastModifiedTime ?? prev.lastModifiedTime,
        createdTime: next.createdTime ?? prev.createdTime,
        workspaceUris: next.workspaceUris.isNotEmpty
            ? next.workspaceUris
            : prev.workspaceUris,
        isCloud: next.isCloud || prev.isCloud,
        projectId: next.projectId.isNotEmpty ? next.projectId : prev.projectId,
        battleModeInfo: next.battleModeInfo ?? prev.battleModeInfo,
      );
    }
    return next;
  }

  void _relinkProjects(
    Map<String, ConversationSummary> byId, {
    Set<String> removedIds = const {},
  }) {
    if (_state.projects.isEmpty) return;
    final updatedProjects = <ProjectItem>[];
    for (final proj in _state.projects) {
      final matched = [
        for (final id in proj.conversationIds)
          if (!removedIds.contains(id)) id,
      ];
      for (final conv in byId.values) {
        if (conv.projectId.isNotEmpty &&
            conv.projectId == proj.id &&
            !matched.contains(conv.cascadeId)) {
          matched.add(conv.cascadeId);
        }
      }
      matched.sort((a, b) {
        final ta = byId[a]?.lastModifiedTime ?? DateTime(1970);
        final tb = byId[b]?.lastModifiedTime ?? DateTime(1970);
        return tb.compareTo(ta);
      });
      updatedProjects.add(
        ProjectItem(
          id: proj.id,
          name: proj.name,
          conversationIds: matched,
          workspaceUris: proj.workspaceUris,
          archived: proj.archived,
          isCloud: proj.isCloud,
          updatedAt: matched.isNotEmpty
              ? (byId[matched.first]?.lastModifiedTime ?? proj.updatedAt)
              : proj.updatedAt,
        ),
      );
    }
    final projectOrder = {
      for (final (index, project) in updatedProjects.indexed) project.id: index,
    };
    updatedProjects.sort((a, b) {
      final ta = a.updatedAt ?? DateTime(1970);
      final tb = b.updatedAt ?? DateTime(1970);
      final recency = tb.compareTo(ta);
      return recency != 0
          ? recency
          : projectOrder[a.id]!.compareTo(projectOrder[b.id]!);
    });
    _state.projects = updatedProjects;
  }

  void _mergeStreamedSummariesIntoState(Set<String> removedIds) {
    final byId = <String, ConversationSummary>{
      for (final c in _state.conversations)
        if (!removedIds.contains(c.cascadeId)) c.cascadeId: c,
    };
    for (final entry in _state.streamedSummaries.entries) {
      byId[entry.key] = _mergeStreamedSummary(byId[entry.key], entry.value);
    }

    // Re-link newly arrived cloud/local conversations into existing projects by projectId.
    _relinkProjects(byId, removedIds: removedIds);

    _state.conversations = byId.values.toList()
      ..sort((a, b) {
        final ta = a.lastModifiedTime ?? a.createdTime ?? DateTime(1970);
        final tb = b.lastModifiedTime ?? b.createdTime ?? DateTime(1970);
        return tb.compareTo(ta);
      });
  }

  void applySummaries(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId == 'summaries_local' || streamId == 'summaries_cloud') {
      final isCloudStream = streamId == 'summaries_cloud';
      final updates = payload['updates'];
      final deletes = payload['deletes'] as List<dynamic>? ?? const [];
      final previousActive = _readActiveConversationSummary();
      final previousListedActive = _state.listedSummary(_state.activeCascadeId);
      final previousSplit = _state.splitSummaryState;
      final removedIds = <String>{};
      var changed = false;

      final isInitialSeed = _state.seededSummaryStreamIds.add(streamId);
      if (updates is Map<String, dynamic>) {
        updates.forEach((id, val) {
          if (val is Map<String, dynamic>) {
            final parsed = ConversationSummary.fromMapEntry(id, val);
            if (isCloudStream || parsed.isCloud) {
              if (_state.sessionCloudConversations.remove(id) != null &&
                  id == _state.activeCascadeId) {
                slices.add(ChangeSlice.mainConversation);
              }
            }
            if (id != _state.activeCascadeId && id != _state.splitCascadeId) {
              final previousRun = _state.stateFor(id);
              final notIdle = val['notFullyIdle'];
              final detailed = ConversationState.runStateDetailed(
                val.containsKey('status') ? parsed.status : null,
                notIdle is bool ? !notIdle : null,
              );
              final state = detailed?.state;
              if (detailed != null && state != null) {
                _queue.bumpAgentStateEpoch(id);
                _state.setRunState(
                  id,
                  detailed.state,
                  inferredFromNotFullyIdle: detailed.inferredFromNotFullyIdle,
                );
              }
              final queue = _queue.messageQueues[id];
              final hasPending = queue != null && queue.pendingTurns.isNotEmpty;
              final newStep = hasPending
                  ? _queue.hasObservedSummaryStepCount(id, parsed.stepCount)
                  : parsed.stepCount > (_state.summaryFor(id)?.stepCount ?? 0);
              if (state != null || newStep) {
                final upperStatus = state?.status.toUpperCase() ?? '';
                final isRunningOrWaiting =
                    upperStatus.contains('RUNNING') ||
                    upperStatus.contains('WAITING');
                _queue.updateQueueReadiness(
                  id,
                  ready: state?.idle == true,
                  observedSummaryStepCount:
                      hasPending &&
                          (newStep ||
                              (state != null &&
                                  state.status != previousRun.status))
                      ? parsed.stepCount
                      : null,
                  runningBeforeEpoch:
                      isRunningOrWaiting && previousRun.idle && !newStep
                      ? _queue.agentStateEpochFor(id)
                      : null,
                );
                if (hasPending &&
                    _queue.messageQueues[id]?.pendingTurns.isNotEmpty != true) {
                  slices.add(ChangeSlice.sidebar);
                }
              }
            }
            // Mirror Antigravity Cgb: notify background completion only on a
            // true notFullyIdle/running -> fully idle transition (skipping
            // initial stream seed, hidden/subagent/side-question items,
            // cancellations, and conversations still running background tasks).
            final isSideQuestion =
                _state.sideQuestionEntries.any((e) => e.cascadeId == id) ||
                _state.sideQuestionParentIds.containsKey(id);
            final eligibleForCompletionNotify =
                !parsed.isHiddenFromSidebar &&
                !parsed.isSubagent &&
                !isSideQuestion;
            if (eligibleForCompletionNotify) {
              final busyNow =
                  parsed.notFullyIdle ||
                  parsed.isRunning ||
                  parsed.isWaitingForUser ||
                  parsed.backgroundTaskCount > 0 ||
                  parsed.hasRunningSubagents;
              if (busyNow) {
                final wasAlreadyTrackedBusy = _state
                    .activeTrackedNotFullyIdleIds
                    .contains(id);
                _state.activeTrackedNotFullyIdleIds.add(id);
                if (!wasAlreadyTrackedBusy &&
                    parsed.isRunning &&
                    !parsed.status.toUpperCase().contains('CANCEL')) {
                  _state.userCancelledCascadeIds.remove(id);
                }
              } else if (_state.activeTrackedNotFullyIdleIds.remove(id) &&
                  !isInitialSeed) {
                final userCancelled = _state.userCancelledCascadeIds.contains(
                  id,
                );
                final termUpper =
                    parsed.latestExecutorTerminationReason.toUpperCase();
                final cancelledByReason =
                    termUpper.contains('USER_CANCELED') ||
                    termUpper.contains('USER_CANCELLED');
                final lastNotified =
                    _state.lastNotifiedCompletionStepCount[id];
                final isDuplicate =
                    lastNotified != null && parsed.stepCount <= lastNotified;
                if (!userCancelled && !cancelledByReason && !isDuplicate) {
                  _state.lastNotifiedCompletionStepCount[id] = parsed.stepCount;
                  final isActive = id == _state.activeCascadeId;
                  final copy = formatAgentFinishedNotification(parsed.title);
                  _desktop?.triggerNotification(
                    isPermission: false,
                    title: copy.title,
                    titleArgs: copy.titleArgs,
                    message: copy.body,
                    messageArgs: copy.bodyArgs,
                    isConversationInView: isActive,
                  );
                }
              }
              final rawWaiting = val['waitingSteps'];
              if (rawWaiting is List && rawWaiting.isNotEmpty) {
                final isActive = id == _state.activeCascadeId;
                final isSplit = id == _state.splitCascadeId;
                for (final entry in rawWaiting) {
                  if (entry is! Map<String, dynamic>) continue;
                  final stepIdx = (entry['stepIndex'] as num?)?.toInt() ?? 0;
                  final stepRaw = entry['step'];
                  final stepMap = stepRaw is Map<String, dynamic>
                      ? stepRaw
                      : entry;
                  final dedupeKey = waitingStepNotificationKey(
                    id,
                    stepIdx,
                    stepMap,
                  );
                  if (isInitialSeed) {
                    _state.markInitialWaitingStep(dedupeKey);
                    continue;
                  }
                  if (isActive || isSplit) continue;
                  if (!_state.claimWaitingStepNotification(dedupeKey)) continue;
                  final copy = formatWaitingStepNotification(stepMap);
                  _desktop?.triggerNotification(
                    isPermission: true,
                    title: copy.title,
                    titleArgs: copy.titleArgs,
                    message: copy.body,
                    messageArgs: copy.bodyArgs,
                    isConversationInView: false,
                  );
                }
              }
            }
            if (parsed.parentConversationId.isNotEmpty) {
              _state.sideQuestionParentIds[id] = parsed.parentConversationId;
            }
            if (parsed.isHiddenFromSidebar) {
              _state.recordTrajectoryId(id, extractTrajectoryId(val));
              _state.hiddenConversationIds.add(id);
              _activeRefresh?.updated.remove(id);
              _activeRefresh?.deleted.add(id);
              if (_state.streamedSummaries.remove(id) != null ||
                  _state.listedSummary(id) != null) {
                removedIds.add(id);
              }
              return;
            }
            _state.recordTrajectoryId(id, extractTrajectoryId(val));
            if (!_state.sideQuestionEntries.any((e) => e.cascadeId == id) &&
                _explicitlyUnhidesConversation(val, parsed)) {
              _state.hiddenConversationIds.remove(id);
            }
            _activeRefresh?.deleted.remove(id);
            _activeRefresh?.updated.add(id);
            final next = isCloudStream && !parsed.isCloud
                ? parsed.copyWith(isCloud: true)
                : parsed;
            if (!sameSummary(_state.streamedSummaries[id], next)) {
              _state.streamedSummaries[id] = next;
              changed = true;
            }
          }
        });
      }

      for (final d in deletes) {
        final id = d.toString();
        _state.conversationCache.remove(id);
        _state.trajectoryIdsByCascadeId.remove(id);
        _state.unresolvedTrajectoryIds.remove(id);
        _state.hiddenConversationIds.remove(id);
        _state.sideQuestionParentIds.remove(id);
        _state.sideQuestionForkStepCounts.remove(id);
        _state.inferredNotFullyIdleRunIds.remove(id);
        _queue.clearConversationTracking(id);
        _activeRefresh?.updated.remove(id);
        _activeRefresh?.deleted.add(id);
        if (_state.streamedSummaries.remove(id) != null ||
            _state.listedSummary(id) != null) {
          removedIds.add(id);
        }
        if (_state.sessionCloudConversations.remove(id) != null &&
            id == _state.activeCascadeId) {
          slices.add(ChangeSlice.mainConversation);
        }
      }

      if (changed || removedIds.isNotEmpty) {
        final previousConversations = _state.conversations;
        final previousProjects = _state.projects;
        _mergeStreamedSummariesIntoState(removedIds);
        final sidebarChanged =
            previousConversations.length != _state.conversations.length ||
            Iterable<int>.generate(_state.conversations.length).any(
              (i) => !sameSidebarSummary(
                previousConversations[i],
                _state.conversations[i],
              ),
            ) ||
            Iterable<int>.generate(_state.projects.length).any(
              (i) =>
                  previousProjects[i].updatedAt !=
                      _state.projects[i].updatedAt ||
                  !listEquals(
                    previousProjects[i].conversationIds,
                    _state.projects[i].conversationIds,
                  ),
            );
        if (sidebarChanged) slices.add(ChangeSlice.sidebar);
        slices.add(ChangeSlice.conversation);
        slices.addAll(
          _state.summaryPaneChanges(
            previousActive,
            previousListedActive,
            previousSplit,
          ),
        );
      }
      return;
    }
  }
}

bool _explicitlyUnhidesConversation(
  Map<String, dynamic> val,
  ConversationSummary parsed,
) {
  final ann = val['annotations'];
  if (ann is Map && ann['archived'] == false) return true;
  final t = parsed.trajectoryType.toUpperCase();
  return t.isNotEmpty &&
      !t.contains('UNSPECIFIED') &&
      (t.contains('CASCADE') || t.contains('USER_MAINLINE'));
}
