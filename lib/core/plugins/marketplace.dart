import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import '../agy_ffi.dart';
import '../models.dart';
import '../services/desktop.dart';
import '../session.dart';
import '../updates/transfer.dart' show createUpdateHttpClient;
import 'responses.dart';

class PluginMarketplace {
  static const Duration installTimeout = Duration(minutes: 3);
  static const int maxMarketplaceResponseBytes = 4 * 1024 * 1024;

  PluginMarketplace({
    required this._session,
    required this._rpc,
    required this._notify,
    required this._reportCaught,
    required this._desktop,
    required this._extensionRpc,
    required this._callInstalledPluginForCatalogId,
    required this._refreshPluginDependents,
  });

  final ServerSession _session;
  final RpcCall _rpc;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final DesktopService _desktop;
  final ExtensionRpc _extensionRpc;
  final PluginItem? Function(String) _callInstalledPluginForCatalogId;
  final Future<void> Function({bool includeUpdates}) _refreshPluginDependents;

  List<MarketplaceFeaturedCard> _marketplaceFeaturedCards = const [];
  List<MarketplaceItem> _marketplaceItems = const [];
  List<MarketplaceShelfGroup> _marketplaceShelves = const [];
  List<MarketplaceBundleInfo> _marketplaceBundles = const [];
  List<CustomMarketplaceItem> _customMarketplaces = const [];
  bool _customMarketplacesLoading = false;
  bool _marketplaceLoading = false;
  String? _marketplaceError;
  int _marketplaceRequestSeq = 0;

  ({String query, String groupId, String sort})? _marketplaceRequest;

  int _pluginUpdatesRequestSeq = 0;
  List<MarketplacePluginUpdateInfo> _pluginUpdates = const [];
  final Set<String> _installingCatalogIds = {};
  bool _batchUpdating = false;
  bool _pendingBatchRefresh = false;

  final LinkedHashMap<
    String,
    ({MarketplaceItem? item, PluginItem? previewPlugin})
  >
  _marketplaceItemCache = LinkedHashMap();

  List<MarketplaceFeaturedCard> get marketplaceFeaturedCards =>
      _marketplaceFeaturedCards;

  List<MarketplaceItem> get marketplaceItems => _marketplaceItems;
  List<MarketplaceShelfGroup> get marketplaceShelves => _marketplaceShelves;
  List<MarketplaceBundleInfo> get marketplaceBundles => _marketplaceBundles;
  List<CustomMarketplaceItem> get customMarketplaces => _customMarketplaces;
  bool get customMarketplacesLoading => _customMarketplacesLoading;

  Future<List<CustomMarketplaceItem>> refreshCustomMarketplaces() async {
    if (_session.disposed || !_session.serverStatus.isRunning) {
      return const [];
    }
    final context = _session.serverContext;
    _customMarketplacesLoading = true;
    _notify({ChangeSlice.extensions});
    try {
      final resp = pluginRpcResponse(
        await _rpc('ListCustomMarketplaces', const {}),
      );
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      _customMarketplaces = rpcItems(
        resp['marketplaces'] ?? resp['customMarketplaces'],
        CustomMarketplaceItem.fromJson,
      );
      return _customMarketplaces;
    } catch (e) {
      _reportCaught('CUSTOM_MARKETPLACES', e, null, 'DEBUG');
      return _customMarketplaces;
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        _customMarketplacesLoading = false;
        _notify({ChangeSlice.extensions});
      }
    }
  }

  Future<bool> addCustomMarketplace({
    required String source,
    String gitRef = '',
    List<String> sparsePaths = const [],
    bool autoSync = false,
    bool validateOnly = false,
  }) async {
    final trimmed = source.trim();
    if (_session.disposed ||
        trimmed.isEmpty ||
        !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('AddCustomMarketplace', {
        'source': trimmed,
        'gitRef': gitRef.trim(),
        'sparsePaths': sparsePaths,
        'autoSync': autoSync,
        'validateOnly': validateOnly,
      });
      if (_session.disposed || context != _session.serverContext) return true;
      checkExtensionResponse(
        pluginRpcResponse(resp),
        'Could not add custom marketplace.',
      );
      if (!validateOnly) {
        await refreshCustomMarketplaces();
      }
      return true;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  Future<bool> syncCustomMarketplace(String name) async {
    final trimmed = name.trim();
    if (_session.disposed ||
        trimmed.isEmpty ||
        !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('SyncCustomMarketplace', {'name': trimmed});
      if (_session.disposed || context != _session.serverContext) return true;
      checkExtensionResponse(
        pluginRpcResponse(resp),
        'Could not sync custom marketplace.',
      );
      await refreshCustomMarketplaces();
      return true;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  Future<bool> removeCustomMarketplace(String name) async {
    final trimmed = name.trim();
    if (_session.disposed ||
        trimmed.isEmpty ||
        !_session.serverStatus.isRunning) {
      return false;
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('RemoveCustomMarketplace', {'name': trimmed});
      if (_session.disposed || context != _session.serverContext) return true;
      checkExtensionResponse(
        pluginRpcResponse(resp),
        'Could not remove custom marketplace.',
      );
      _customMarketplaces = List.unmodifiable(
        _customMarketplaces.where((m) => m.name != trimmed),
      );
      _notify({ChangeSlice.extensions});
      return true;
    } catch (e) {
      if (!_session.disposed && context == _session.serverContext) {
        _session.lastError = e.toString();
        _notify({ChangeSlice.extensions}, shellVisible: true);
      }
      return false;
    }
  }

  bool get marketplaceLoading => _marketplaceLoading;

  String? get marketplaceError => _marketplaceError;
  List<MarketplacePluginUpdateInfo> get pluginUpdates => _pluginUpdates;

  Set<String> get installingCatalogIds =>
      Set.unmodifiable(_installingCatalogIds);

  bool get isUpdatingAllPlugins => _batchUpdating;

  bool isInstallingCatalogId(String catalogId) =>
      _installingCatalogIds.contains(catalogId.trim().toLowerCase());

  Future<void> refreshPluginUpdates() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final request = ++_pluginUpdatesRequestSeq;
    try {
      final resp = pluginRpcResponse(await _rpc('GetMarketplacePluginUpdates'));
      if (_session.disposed ||
          context != _session.serverContext ||
          request != _pluginUpdatesRequestSeq) {
        return;
      }
      _pluginUpdates = rpcItems(
        resp['updates'],
        MarketplacePluginUpdateInfo.fromJson,
      );
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('PLUGIN_UPDATES', e, null, 'DEBUG');
    }
  }

  Future<void> dismissPluginUpdates(List<String> ids) async {
    if (_session.disposed || ids.isEmpty || !_session.serverStatus.isRunning) {
      return;
    }
    final context = _session.serverContext;
    final dismissed = ids.toSet();
    try {
      final resp = await _rpc('DismissMarketplacePluginUpdates', {
        'ids': dismissed.toList(),
      });
      if (_session.disposed || context != _session.serverContext) return;
      checkExtensionResponse(
        pluginRpcResponse(resp),
        'Could not dismiss plugin updates.',
      );
      _pluginUpdatesRequestSeq++;
      _pluginUpdates = List.unmodifiable(
        _pluginUpdates.where(
          (update) =>
              !dismissed.contains(update.pluginId) &&
              !dismissed.contains(update.customization?.id),
        ),
      );
      _notify({ChangeSlice.extensions});
    } catch (e) {
      _reportCaught('PLUGIN_UPDATES', e, null, 'DEBUG');
    }
  }

  void _cacheMarketplaceItem(
    String key,
    ({MarketplaceItem? item, PluginItem? previewPlugin}) entry,
  ) {
    if (key.isEmpty || (entry.item == null && entry.previewPlugin == null)) {
      return;
    }
    final previous = _marketplaceItemCache.remove(key);
    _marketplaceItemCache[key] = (
      item: entry.item ?? previous?.item,
      previewPlugin: entry.previewPlugin ?? previous?.previewPlugin,
    );
    if (_marketplaceItemCache.length > 128) {
      _marketplaceItemCache.remove(_marketplaceItemCache.keys.first);
    }
    assert(_marketplaceItemCache.length <= 128);
  }

  static DateTime? _parseMarketplaceTimestamp(Map<String, dynamic> json) {
    for (final (camel, snake) in const [
      ('updatedAt', 'updated_at'),
      ('createdAt', 'created_at'),
      ('publishedAt', 'published_at'),
      ('updateTime', 'update_time'),
      ('createTime', 'create_time'),
    ]) {
      final raw = json[camel] ?? json[snake];
      if (raw is String && raw.trim().isNotEmpty) {
        final parsed = DateTime.tryParse(raw.trim());
        if (parsed != null) return parsed;
      }
    }
    return null;
  }

  void _adoptMarketplaceResults(
    Map<String, dynamic> response, {
    Map<String, dynamic> featured = const {},
    String filterQuery = '',
    String filterGroupId = '',
    String sort = '',
  }) {
    final shelves = rpcItems(
      response['shelves'] ??
          response['shelfGroups'] ??
          response['groups'] ??
          featured['shelves'] ??
          featured['shelfGroups'],
      MarketplaceShelfGroup.fromJson,
    );
    final items = <String, MarketplaceItem>{};
    final timestamps = <String, DateTime>{};
    for (final source in [
      response['customizations'] ?? response['items'],
      response['plugins'],
      featured['customizations'] ?? featured['items'],
    ]) {
      if (source is! List) continue;
      for (final raw in source) {
        if (raw is! Map) continue;
        final map = raw is Map<String, dynamic>
            ? raw
            : Map<String, dynamic>.from(raw);
        final item = MarketplaceItem.fromJson(map);
        final key = item.id.trim().toLowerCase();
        if (key.isEmpty || items.containsKey(key)) continue;
        items[key] = item;
        final ts = _parseMarketplaceTimestamp(map);
        if (ts != null) timestamps[key] = ts;
      }
    }
    final normalizedGroup = filterGroupId.trim().toLowerCase();
    final shelfMemberIds = <String>{};
    final shelfNames = <String>{};
    if (normalizedGroup.isNotEmpty) {
      shelfNames.add(normalizedGroup);
      for (final shelf in shelves) {
        if (shelf.id.trim().toLowerCase() == normalizedGroup ||
            shelf.displayName.trim().toLowerCase() == normalizedGroup) {
          shelfNames.add(shelf.id.trim().toLowerCase());
          if (shelf.displayName.trim().isNotEmpty) {
            shelfNames.add(shelf.displayName.trim().toLowerCase());
          }
          for (final memberId in shelf.memberIds) {
            final memberKey = memberId.trim().toLowerCase();
            if (memberKey.isNotEmpty) shelfMemberIds.add(memberKey);
          }
        }
      }
    }
    final filtered = items.values.where((item) {
      final matchesQuery =
          filterQuery.isEmpty ||
          [
            item.id,
            item.displayName,
            item.description,
          ].any((text) => text.toLowerCase().contains(filterQuery));
      if (!matchesQuery) return false;
      if (normalizedGroup.isEmpty) return true;
      final itemKey = item.id.trim().toLowerCase();
      final itemShelf = item.shelf.trim().toLowerCase();
      return shelfMemberIds.contains(itemKey) || shelfNames.contains(itemShelf);
    }).toList();
    if (sort.isNotEmpty) {
      filtered.sort((a, b) {
        switch (sort) {
          case 'MARKETPLACE_SORT_NAME':
            final byName = a.displayName.toLowerCase().compareTo(
              b.displayName.toLowerCase(),
            );
            return byName != 0
                ? byName
                : a.id.toLowerCase().compareTo(b.id.toLowerCase());
          case 'MARKETPLACE_SORT_NEWEST':
            final aTs = timestamps[a.id.trim().toLowerCase()];
            final bTs = timestamps[b.id.trim().toLowerCase()];
            if (aTs != null && bTs != null) {
              final byTime = bTs.compareTo(aTs);
              if (byTime != 0) return byTime;
            } else if (aTs != null) {
              return -1;
            } else if (bTs != null) {
              return 1;
            }
            final byName = a.displayName.toLowerCase().compareTo(
              b.displayName.toLowerCase(),
            );
            return byName != 0
                ? byName
                : a.id.toLowerCase().compareTo(b.id.toLowerCase());
          case 'MARKETPLACE_SORT_MOST_INSTALLED':
          default:
            final byInstalls = b.installCount.compareTo(a.installCount);
            if (byInstalls != 0) return byInstalls;
            final byUsers = b.userCount.compareTo(a.userCount);
            if (byUsers != 0) return byUsers;
            return a.displayName.toLowerCase().compareTo(
              b.displayName.toLowerCase(),
            );
        }
      });
    }
    _marketplaceItems = List.unmodifiable(filtered);
    _marketplaceShelves = shelves;
    _marketplaceBundles = rpcItems(
      response['bundles'] ?? featured['bundles'],
      MarketplaceBundleInfo.fromJson,
    );
    _marketplaceFeaturedCards = rpcItems(
      featured['featuredCards'] ??
          featured['cards'] ??
          response['featuredCards'],
      MarketplaceFeaturedCard.fromJson,
    );
    for (final item in items.entries) {
      _cacheMarketplaceItem(item.key, (item: item.value, previewPlugin: null));
    }
  }

  Future<void> loadMarketplace({
    String query = '',
    String groupId = '',
    String sort = 'MARKETPLACE_SORT_MOST_INSTALLED',
    bool force = false,
  }) async {
    final request = (query: query, groupId: groupId, sort: sort);
    if (_session.disposed ||
        (!force && _marketplaceLoading && _marketplaceRequest == request)) {
      return;
    }
    final context = _session.serverContext;
    final requestSeq = ++_marketplaceRequestSeq;
    bool isCurrent() =>
        !_session.disposed &&
        context == _session.serverContext &&
        requestSeq == _marketplaceRequestSeq;
    if (_marketplaceRequest != request) {
      _marketplaceItems = const [];
      if (_marketplaceRequest?.query != query ||
          _marketplaceRequest?.groupId != groupId) {
        _marketplaceShelves = const [];
        _marketplaceFeaturedCards = const [];
      }
    }
    _marketplaceRequest = request;
    _marketplaceLoading = true;
    _marketplaceError = null;
    _notify({ChangeSlice.extensions});
    HttpClient? client;
    try {
      if (!isCurrent()) return;
      if (_session.serverStatus.isRunning) {
        try {
          final response = pluginRpcResponse(
            await _rpc('SearchMarketplace', {
              'query': query,
              'groupId': groupId,
              'sort': sort,
            }),
          );
          if (!isCurrent()) return;
          checkExtensionResponse(response, 'Marketplace search failed.');
          var featured = const <String, dynamic>{};
          if (query.trim().isEmpty && groupId.trim().isEmpty) {
            try {
              featured = pluginRpcResponse(
                await _rpc('GetMarketplaceFeatured'),
              );
            } catch (e) {
              _reportCaught('MARKETPLACE_FEATURED', e, null, 'DEBUG');
            }
            if (!isCurrent()) return;
          }
          _adoptMarketplaceResults(response, featured: featured);
          return;
        } catch (e) {
          _reportCaught('MARKETPLACE', e, null, 'DEBUG');
          if (!isCurrent()) return;
        }
      }
      const timeout = Duration(seconds: 12);
      final uri = Uri.parse('https://antigravity.google/api/marketplace');
      client = createUpdateHttpClient()..connectionTimeout = timeout;
      final req = await client.getUrl(uri).timeout(timeout);
      if (!isCurrent()) return;
      req.headers.set(HttpHeaders.userAgentHeader, 'AgyClient');
      final resp = await req.close().timeout(timeout);
      if (!isCurrent()) return;
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${resp.statusCode}', uri: uri);
      }
      final body = await _readResponseBodyCapped(
        resp,
        uri: uri,
        maxBytes: maxMarketplaceResponseBytes,
        timeout: timeout,
        isCurrent: isCurrent,
      );
      if (body == null || !isCurrent()) return;
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Marketplace response must be a JSON object');
      }
      _adoptMarketplaceResults(
        decoded,
        filterQuery: query.trim().toLowerCase(),
        filterGroupId: groupId.trim(),
        sort: sort,
      );
    } catch (e) {
      _reportCaught('MARKETPLACE', e, null, 'DEBUG');
      if (isCurrent()) {
        _marketplaceError = e.toString();
      }
    } finally {
      try {
        client?.close(force: true);
      } catch (e) {
        _reportCaught('MARKETPLACE', e, null, 'DEBUG');
      }
      if (isCurrent()) {
        _marketplaceLoading = false;
        _notify({ChangeSlice.extensions});
      }
    }
  }

  static Future<String?> _readResponseBodyCapped(
    HttpClientResponse response, {
    required Uri uri,
    required int maxBytes,
    required Duration timeout,
    required bool Function() isCurrent,
  }) {
    if (response.contentLength > maxBytes) {
      return Future.error(
        HttpException(
          'Marketplace response exceeds $maxBytes bytes',
          uri: uri,
        ),
      );
    }
    final completer = Completer<String?>();
    final builder = BytesBuilder(copy: false);
    StreamSubscription<List<int>>? sub;
    var done = false;

    void finishValue(String? value) {
      if (done) return;
      done = true;
      sub?.cancel().ignore();
      if (!completer.isCompleted) completer.complete(value);
    }

    void finishError(Object error, [StackTrace? stackTrace]) {
      if (done) return;
      done = true;
      sub?.cancel().ignore();
      if (!completer.isCompleted) completer.completeError(error, stackTrace);
    }

    sub = response.listen(
      (chunk) {
        if (done) return;
        if (!isCurrent()) {
          finishValue(null);
          return;
        }
        if (chunk.length > maxBytes - builder.length) {
          finishError(
            HttpException(
              'Marketplace response exceeds $maxBytes bytes',
              uri: uri,
            ),
          );
          return;
        }
        builder.add(chunk);
      },
      onError: finishError,
      onDone: () {
        if (done) return;
        done = true;
        if (!isCurrent()) {
          completer.complete(null);
          return;
        }
        try {
          completer.complete(utf8.decode(builder.takeBytes()));
        } catch (e, st) {
          completer.completeError(e, st);
        }
      },
      cancelOnError: true,
    );
    if (done) {
      sub.cancel().ignore();
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        done = true;
        sub?.cancel().ignore();
        throw TimeoutException('Marketplace request timed out', timeout);
      },
    );
  }

  Future<({MarketplaceItem? item, PluginItem? previewPlugin})>
  lookupMarketplaceCustomization(
    String catalogId, {
    bool includePreview = false,
  }) async {
    catalogId = catalogId.trim();
    const empty = (item: null, previewPlugin: null);
    if (_session.disposed || catalogId.isEmpty) return empty;
    final key = catalogId.toLowerCase();
    final hit = _marketplaceItemCache.remove(key);
    if (hit != null) {
      _marketplaceItemCache[key] = hit;
      if (!includePreview || hit.previewPlugin != null) return hit;
    }
    final context = _session.serverContext;
    try {
      final resp = await _extensionRpc('GetMarketplaceCustomization', {
        'id': catalogId,
        'includePreview': includePreview,
      });
      if (_session.disposed || context != _session.serverContext) return empty;
      final customization = resp?['customization'];
      final plugin = resp?['plugin'];
      final item = customization is Map && customization.isNotEmpty
          ? MarketplaceItem.fromJson(customization.cast<String, dynamic>())
          : null;
      final preview = plugin is Map && plugin.isNotEmpty
          ? PluginItem.fromJson(plugin.cast<String, dynamic>())
          : null;
      if (item != null || preview != null) {
        _cacheMarketplaceItem(key, (item: item, previewPlugin: preview));
        return _marketplaceItemCache[key]!;
      }
    } catch (e) {
      _reportCaught('MARKETPLACE', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) return empty;
    return (
      item:
          hit?.item ??
          _marketplaceItems
              .where((item) => item.id.trim().toLowerCase() == key)
              .firstOrNull,
      previewPlugin: _callInstalledPluginForCatalogId(catalogId),
    );
  }

  Future<bool> installMarketplaceCustomization(
    String catalogId, {
    String? bundleId,
    bool isUpgrade = false,
  }) async {
    catalogId = catalogId.trim();
    final key = catalogId.toLowerCase();
    if (_session.disposed ||
        catalogId.isEmpty ||
        _installingCatalogIds.contains(key)) {
      return false;
    }
    if (!_session.serverStatus.isRunning) {
      _desktop.setInAppNotice('Connect to language_server to install plugins.');
      return false;
    }
    final knownItem =
        _marketplaceItemCache[key]?.item ??
        _marketplaceItems
            .where((item) => item.id.trim().toLowerCase() == key)
            .firstOrNull;
    if (knownItem != null && knownItem.forceDisabled) {
      _desktop.setInAppNotice(
        knownItem.disabledReason.isNotEmpty
            ? knownItem.disabledReason
            : 'This plugin is disabled by policy.',
      );
      return false;
    }
    final context = _session.serverContext;
    _installingCatalogIds.add(key);
    _notify({ChangeSlice.extensions});
    try {
      if (_session.disposed || context != _session.serverContext) return false;
      final bundle = bundleId?.trim() ?? '';
      final resp = pluginRpcResponse(
        await _rpc(
          'InstallCustomization',
          {
            'id': catalogId,
            if (bundle.isNotEmpty) 'bundleId': bundle,
            if (isUpgrade) 'isUpgrade': true,
          },
          kLanguageServerService,
          installTimeout,
        ),
      );
      if (_session.disposed || context != _session.serverContext) return false;
      checkExtensionResponse(resp, 'Could not install plugin.');
      _marketplaceItemCache.remove(key);
      if (_batchUpdating) {
        _pendingBatchRefresh = true;
      } else {
        await _refreshPluginDependents(includeUpdates: true);
        if (_session.disposed || context != _session.serverContext) {
          return false;
        }
        _desktop.setInAppNotice(
          isUpgrade ? 'Updated plugin.' : 'Installed plugin.',
        );
      }
      return true;
    } catch (e) {
      _reportCaught('MARKETPLACE', e);
      if (_session.disposed || context != _session.serverContext) return false;
      _desktop.setInAppNotice('Failed to install plugin: $e');
      return false;
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        _installingCatalogIds.remove(key);
        _notify({ChangeSlice.extensions});
      }
    }
  }

  Future<int> updateAllPlugins(
    List<MarketplacePluginUpdateInfo> updates, {
    bool? serverRunning,
    required Future<bool> Function(String catalogId) installOne,
  }) async {
    if (_session.disposed || _batchUpdating) return 0;
    if (!(serverRunning ?? _session.serverStatus.isRunning)) {
      _desktop.setInAppNotice('Connect to language_server to update plugins.');
      return 0;
    }
    final context = _session.serverContext;
    final snapshot = List<MarketplacePluginUpdateInfo>.of(updates);
    _batchUpdating = true;
    _pendingBatchRefresh = false;
    _notify({ChangeSlice.extensions});
    var updatedCount = 0;
    final skippedDisabled = <String>[];
    try {
      for (final upd in snapshot) {
        if (_session.disposed || context != _session.serverContext) break;
        if (upd.customization?.forceDisabled == true) {
          final label = upd.displayName.trim().isNotEmpty
              ? upd.displayName.trim()
              : upd.pluginId.trim();
          final reason = upd.customization!.disabledReason.trim();
          skippedDisabled.add(
            reason.isNotEmpty ? '$label ($reason)' : label,
          );
          continue;
        }
        final customId = upd.customization?.id.trim() ?? '';
        final cid = customId.isNotEmpty ? customId : upd.pluginId.trim();
        if (cid.isEmpty) continue;
        final ok = await installOne(cid);
        if (ok) updatedCount++;
      }
      if (_pendingBatchRefresh &&
          !_session.disposed &&
          context == _session.serverContext) {
        await _refreshPluginDependents(includeUpdates: true);
      }
      if (!_session.disposed && context == _session.serverContext) {
        if (updatedCount > 0 && skippedDisabled.isNotEmpty) {
          _desktop.setInAppNotice(
            'Updated $updatedCount plugin${updatedCount == 1 ? '' : 's'}. Skipped ${skippedDisabled.length} disabled by policy: ${skippedDisabled.join(', ')}.',
          );
        } else if (skippedDisabled.isNotEmpty) {
          _desktop.setInAppNotice(
            'Skipped ${skippedDisabled.length} update${skippedDisabled.length == 1 ? '' : 's'} disabled by policy: ${skippedDisabled.join(', ')}.',
          );
        } else if (_pendingBatchRefresh && updatedCount > 0) {
          _desktop.setInAppNotice(
            'Updated $updatedCount plugin${updatedCount == 1 ? '' : 's'}.',
          );
        }
      }
      return updatedCount;
    } finally {
      if (context == _session.serverContext) {
        _pendingBatchRefresh = false;
        _batchUpdating = false;
        if (!_session.disposed) {
          _notify({ChangeSlice.extensions});
        }
      }
    }
  }

  MarketplacePluginUpdateInfo? pluginUpdateFor(PluginItem plugin) =>
      _pluginUpdates
          .where(
            (update) =>
                [
                  plugin.effectiveDirName,
                  plugin.id,
                  plugin.name,
                ].any((id) => id.isNotEmpty && id == update.pluginId) ||
                (plugin.catalogId.isNotEmpty &&
                    update.customization?.id == plugin.catalogId),
          )
          .firstOrNull;

  void evict(String catalogId) {
    _marketplaceItemCache.remove(catalogId.trim().toLowerCase());
  }

  void clearCache() => _marketplaceItemCache.clear();

  Future<bool> includeBundleMember({
    required String bundleId,
    required String memberId,
  }) async {
    final bid = bundleId.trim();
    final mid = memberId.trim();
    if (bid.isEmpty || mid.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('IncludeBundleMember', {
        'bundleId': bid,
        'memberId': mid,
      });
      unawaited(_refreshPluginDependents(includeUpdates: true));
      return true;
    } catch (e) {
      _reportCaught('INCLUDE_BUNDLE_MEMBER', e);
      return false;
    }
  }

  Future<List<BuildWithGooglePluginInfo>> getBuildWithGooglePlugins() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return const [];
    try {
      final resp = await _rpc('GetBuildWithGooglePlugins');
      final raw = resp['plugins'] as List<dynamic>? ?? const [];
      return List<BuildWithGooglePluginInfo>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(BuildWithGooglePluginInfo.fromJson)
            .where((p) => p.id.isNotEmpty),
      );
    } catch (e) {
      _reportCaught('BUILD_WITH_GOOGLE_PLUGINS', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<bool> downloadBuildWithGooglePlugin(String pluginId) async {
    final id = pluginId.trim();
    if (id.isEmpty || !_session.serverStatus.isRunning) return false;
    try {
      await _rpc('DownloadBuildWithGooglePlugin', {'pluginId': id});
      unawaited(_refreshPluginDependents(includeUpdates: true));
      return true;
    } catch (e) {
      _reportCaught('DOWNLOAD_BUILD_WITH_GOOGLE_PLUGIN', e);
      return false;
    }
  }

  void clearSession() {
    _marketplaceFeaturedCards = const [];
    _marketplaceItems = const [];
    _marketplaceShelves = const [];
    _marketplaceBundles = const [];
    _customMarketplaces = const [];
    _customMarketplacesLoading = false;
    _marketplaceLoading = false;
    _marketplaceError = null;
    _marketplaceRequest = null;
    _pluginUpdates = const [];
    _installingCatalogIds.clear();
    _batchUpdating = false;
    _pendingBatchRefresh = false;
    clearCache();
  }
}
