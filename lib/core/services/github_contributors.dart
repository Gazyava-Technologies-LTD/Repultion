import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../diag_reporter.dart';

/// Immutable GitHub contributor identity keyed by permanent numeric [id].
///
/// Using the numeric GitHub user ID ensures display names, `@login` handles,
/// profile links, and avatars stay accurate even if a contributor renames
/// their GitHub handle.
class RepultionContributor {
  const RepultionContributor({
    required this.id,
    required this.login,
    required this.displayName,
    this.customProfileUrl,
    this.customAvatarUrl,
  });

  final int id;
  final String login;
  final String displayName;
  final String? customProfileUrl;
  final String? customAvatarUrl;

  String get profileUrl => customProfileUrl ?? 'https://github.com/$login';

  String get avatarUrl =>
      customAvatarUrl ?? 'https://avatars.githubusercontent.com/u/$id?v=4&s=128';

  bool get hasDistinctDisplayName =>
      displayName.trim().isNotEmpty &&
      displayName.trim().toLowerCase() != login.trim().toLowerCase();

  RepultionContributor copyWith({
    String? login,
    String? displayName,
    String? profileUrl,
    String? avatarUrl,
  }) => RepultionContributor(
    id: id,
    login: login ?? this.login,
    displayName: displayName ?? this.displayName,
    customProfileUrl: profileUrl ?? customProfileUrl,
    customAvatarUrl: avatarUrl ?? customAvatarUrl,
  );
}

/// The three core Repultion contributors pinned by their permanent GitHub IDs.
const List<RepultionContributor> kRepultionCoreContributors = [
  RepultionContributor(
    id: 346005209,
    login: 'kuroleesov',
    displayName: 'Kuro',
  ),
  RepultionContributor(
    id: 168861277,
    login: 'Cybertveu',
    displayName: 'Tveu',
  ),
  RepultionContributor(
    id: 175658670,
    login: 'staaoposten',
    displayName: 'staaoposten',
  ),
];

/// GitHub organization behind Repultion pinned by its permanent numeric ID.
const RepultionContributor kRepultionOrganization = RepultionContributor(
  id: 369405578,
  login: 'Gazyava-Technologies-LTD',
  displayName: 'Gazyava Technologies LTD.',
);

/// Special thanks acknowledgements pinned by permanent numeric GitHub IDs.
const List<RepultionContributor> kRepultionSpecialThanks = [
  RepultionContributor(
    id: 219522771,
    login: 'Lemonochka',
    displayName: 'Alice',
  ),
];

const String kRepultionRepoUrl =
    'https://github.com/Gazyava-Technologies-LTD/Repultion';

/// Resolves fresh GitHub handles/display names for [kRepultionCoreContributors]
/// by their permanent numeric user IDs (`/user/<id>`), with in-memory TTL
/// caching and silent offline/rate-limit fallback.
class GitHubContributorsService {
  GitHubContributorsService({
    HttpClient Function()? httpClientFactory,
    DateTime Function()? now,
    this.cacheTtl = const Duration(minutes: 30),
    this.requestTimeout = const Duration(seconds: 6),
  }) : _httpClientFactory = httpClientFactory ?? HttpClient.new,
       _now = now ?? DateTime.now;

  static final GitHubContributorsService instance = GitHubContributorsService();

  final HttpClient Function() _httpClientFactory;
  final DateTime Function() _now;
  final Duration cacheTtl;
  final Duration requestTimeout;

  List<RepultionContributor>? _cached;
  DateTime? _cachedAt;
  Future<List<RepultionContributor>>? _inflight;

  RepultionContributor? _cachedOrg;
  DateTime? _cachedOrgAt;
  Future<RepultionContributor>? _inflightOrg;

  List<RepultionContributor>? _cachedSpecialThanks;
  DateTime? _cachedSpecialThanksAt;
  Future<List<RepultionContributor>>? _inflightSpecialThanks;

  List<RepultionContributor> get currentSnapshot =>
      List.unmodifiable(_cached ?? kRepultionCoreContributors);

  RepultionContributor get currentOrganizationSnapshot =>
      _cachedOrg ?? kRepultionOrganization;

  List<RepultionContributor> get currentSpecialThanksSnapshot =>
      List.unmodifiable(_cachedSpecialThanks ?? kRepultionSpecialThanks);

  @visibleForTesting
  void clearCache() {
    _cached = null;
    _cachedAt = null;
    _inflight = null;
    _cachedOrg = null;
    _cachedOrgAt = null;
    _inflightOrg = null;
    _cachedSpecialThanks = null;
    _cachedSpecialThanksAt = null;
    _inflightSpecialThanks = null;
  }

  Future<List<RepultionContributor>> fetchSpecialThanks({
    bool forceRefresh = false,
  }) {
    final now = _now();
    if (!forceRefresh &&
        _cachedSpecialThanks != null &&
        _cachedSpecialThanksAt != null &&
        now.difference(_cachedSpecialThanksAt!) < cacheTtl) {
      return Future.value(List.unmodifiable(_cachedSpecialThanks!));
    }
    if (!forceRefresh && _inflightSpecialThanks != null) {
      return _inflightSpecialThanks!;
    }
    final future = _refreshSpecialThanks();
    _inflightSpecialThanks = future;
    return future.whenComplete(() {
      if (identical(_inflightSpecialThanks, future)) {
        _inflightSpecialThanks = null;
      }
    });
  }

  Future<List<RepultionContributor>> _refreshSpecialThanks() async {
    final baseline = _cachedSpecialThanks ?? kRepultionSpecialThanks;
    final client = _httpClientFactory();
    client.connectionTimeout = requestTimeout;
    var anySucceeded = false;
    try {
      final results = await Future.wait<RepultionContributor>([
        for (final seed in baseline)
          _fetchOne(client, seed).then((updated) {
            if (updated != null) {
              anySucceeded = true;
              return updated;
            }
            return seed;
          }),
      ]);
      if (anySucceeded) {
        _cachedSpecialThanks = results;
        _cachedSpecialThanksAt = _now();
      }
      return List.unmodifiable(results);
    } finally {
      client.close(force: true);
    }
  }

  Future<RepultionContributor> fetchOrganization({
    bool forceRefresh = false,
  }) {
    final now = _now();
    if (!forceRefresh &&
        _cachedOrg != null &&
        _cachedOrgAt != null &&
        now.difference(_cachedOrgAt!) < cacheTtl) {
      return Future.value(_cachedOrg!);
    }
    if (!forceRefresh && _inflightOrg != null) {
      return _inflightOrg!;
    }
    final future = _refreshOrganization();
    _inflightOrg = future;
    return future.whenComplete(() {
      if (identical(_inflightOrg, future)) {
        _inflightOrg = null;
      }
    });
  }

  Future<RepultionContributor> _refreshOrganization() async {
    final baseline = _cachedOrg ?? kRepultionOrganization;
    final client = _httpClientFactory();
    client.connectionTimeout = requestTimeout;
    try {
      final updated = await _fetchOne(client, baseline);
      if (updated != null) {
        _cachedOrg = updated;
        _cachedOrgAt = _now();
        return updated;
      }
      return baseline;
    } finally {
      client.close(force: true);
    }
  }

  Future<List<RepultionContributor>> fetchCoreContributors({
    bool forceRefresh = false,
  }) {
    final now = _now();
    if (!forceRefresh &&
        _cached != null &&
        _cachedAt != null &&
        now.difference(_cachedAt!) < cacheTtl) {
      return Future.value(List.unmodifiable(_cached!));
    }
    if (!forceRefresh && _inflight != null) {
      return _inflight!;
    }
    final future = _refreshAll();
    _inflight = future;
    return future.whenComplete(() {
      if (identical(_inflight, future)) {
        _inflight = null;
      }
    });
  }

  Future<List<RepultionContributor>> _refreshAll() async {
    final baseline = _cached ?? kRepultionCoreContributors;
    final client = _httpClientFactory();
    client.connectionTimeout = requestTimeout;
    var anySucceeded = false;
    try {
      final results = await Future.wait<RepultionContributor>(
        [
          for (final seed in baseline)
            _fetchOne(client, seed).then((updated) {
              if (updated != null) {
                anySucceeded = true;
                return updated;
              }
              return seed;
            }),
        ],
      );
      if (anySucceeded) {
        _cached = results;
        _cachedAt = _now();
      }
      return List.unmodifiable(results);
    } finally {
      client.close(force: true);
    }
  }

  Future<RepultionContributor?> _fetchOne(
    HttpClient client,
    RepultionContributor fallback,
  ) async {
    try {
      final uri = Uri.https('api.github.com', '/user/${fallback.id}');
      final req = await client.getUrl(uri).timeout(requestTimeout);
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      req.headers.set(HttpHeaders.userAgentHeader, 'Repultion');
      final resp = await req.close().timeout(requestTimeout);
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        return null;
      }
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(requestTimeout);
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) return null;

      final fetchedId = (decoded['id'] as num?)?.toInt();
      if (fetchedId != null && fetchedId != fallback.id) return null;

      final login = (decoded['login'] as String?)?.trim() ?? '';
      if (login.isEmpty) return null;

      final rawName = (decoded['name'] as String?)?.trim() ?? '';
      final displayName = rawName.isNotEmpty ? rawName : login;

      final rawUrl = (decoded['html_url'] as String?)?.trim() ?? '';
      final profileUrl = rawUrl.startsWith('https://github.com/')
          ? rawUrl
          : 'https://github.com/$login';

      final rawAvatar = (decoded['avatar_url'] as String?)?.trim() ?? '';
      final avatarUrl = rawAvatar.startsWith('https://')
          ? rawAvatar
          : fallback.avatarUrl;

      return RepultionContributor(
        id: fallback.id,
        login: login,
        displayName: displayName,
        customProfileUrl: profileUrl,
        customAvatarUrl: avatarUrl,
      );
    } catch (e) {
      reportCaughtError('GITHUB_CONTRIBUTOR_FETCH', e, null, 'DEBUG');
      return null;
    }
  }
}
