import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/services/github_contributors.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeHttpHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _FakeHttpResponse(this.statusCode, this._body);

  @override
  final int statusCode;
  final String _body;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(utf8.encode(_body)).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpRequest implements HttpClientRequest {
  _FakeHttpRequest(this._response);

  final HttpClientResponse _response;

  @override
  final HttpHeaders headers = _FakeHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _response;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler);

  final HttpClientResponse Function(Uri uri) _handler;
  final requestedUris = <Uri>[];

  @override
  set connectionTimeout(Duration? value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requestedUris.add(url);
    return _FakeHttpRequest(_handler(url));
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('GitHubContributorsService', () {
    test('pins exactly the 3 core contributors by permanent numeric IDs', () {
      expect(kRepultionCoreContributors, hasLength(3));
      expect(
        kRepultionCoreContributors.map((c) => c.id).toList(),
        [346005209, 168861277, 175658670],
      );
    });

    test('resolves renamed handles by numeric GitHub user ID and caches within TTL', () async {
      var calls = 0;
      var now = DateTime(2026, 5, 20, 12, 0);

      final service = GitHubContributorsService(
        now: () => now,
        httpClientFactory: () => _FakeHttpClient((uri) {
          calls++;
          return switch (uri.path) {
            '/user/346005209' => _FakeHttpResponse(
              HttpStatus.ok,
              jsonEncode({
                'id': 346005209,
                'login': 'kuro_renamed',
                'name': 'Kuro New',
                'html_url': 'https://github.com/kuro_renamed',
                'avatar_url': 'https://avatars.githubusercontent.com/u/346005209?v=4',
              }),
            ),
            '/user/168861277' => _FakeHttpResponse(
              HttpStatus.ok,
              jsonEncode({
                'id': 168861277,
                'login': 'CybertveuNew',
                'name': 'Tveu',
                'html_url': 'https://github.com/CybertveuNew',
              }),
            ),
            '/user/175658670' => _FakeHttpResponse(
              HttpStatus.ok,
              jsonEncode({
                'id': 175658670,
                'login': 'staaoposten',
                'name': null,
                'html_url': 'https://github.com/staaoposten',
              }),
            ),
            _ => _FakeHttpResponse(HttpStatus.notFound, '{}'),
          };
        }),
      );

      final first = await service.fetchCoreContributors();
      expect(calls, 3);
      expect(first, hasLength(3));
      expect(first[0].login, 'kuro_renamed');
      expect(first[0].displayName, 'Kuro New');
      expect(first[0].profileUrl, 'https://github.com/kuro_renamed');
      expect(first[1].login, 'CybertveuNew');
      expect(first[2].displayName, 'staaoposten');

      // Second call within TTL hits memory cache (zero extra HTTP requests).
      now = now.add(const Duration(minutes: 10));
      final second = await service.fetchCoreContributors();
      expect(calls, 3);
      expect(second[0].login, 'kuro_renamed');
    });

    test('falls back cleanly to pinned defaults on rate limit or network error', () async {
      final service = GitHubContributorsService(
        httpClientFactory: () => _FakeHttpClient(
          (_) => _FakeHttpResponse(HttpStatus.forbidden, '{"message":"rate limit"}'),
        ),
      );

      final list = await service.fetchCoreContributors();
      expect(list, hasLength(3));
      expect(list.map((c) => c.login).toList(), [
        'kuroleesov',
        'Cybertveu',
        'staaoposten',
      ]);
    });

    test('resolves organization profile by permanent numeric ID', () async {
      final service = GitHubContributorsService(
        httpClientFactory: () => _FakeHttpClient((uri) {
          if (uri.path == '/user/369405578') {
            return _FakeHttpResponse(
              HttpStatus.ok,
              jsonEncode({
                'id': 369405578,
                'login': 'Gazyava-Technologies-LTD',
                'name': 'Gazyava Technologies LTD.',
                'html_url': 'https://github.com/Gazyava-Technologies-LTD',
                'avatar_url':
                    'https://avatars.githubusercontent.com/u/369405578?v=4',
              }),
            );
          }
          return _FakeHttpResponse(HttpStatus.notFound, '{}');
        }),
      );

      final org = await service.fetchOrganization();
      expect(org.id, 369405578);
      expect(org.displayName, 'Gazyava Technologies LTD.');
      expect(org.login, 'Gazyava-Technologies-LTD');
      expect(org.profileUrl, 'https://github.com/Gazyava-Technologies-LTD');
    });

    test('resolves special thanks (Lemonochka) by permanent numeric ID', () async {
      expect(kRepultionSpecialThanks, hasLength(1));
      expect(kRepultionSpecialThanks.single.id, 219522771);
      expect(kRepultionSpecialThanks.single.login, 'Lemonochka');

      final service = GitHubContributorsService(
        httpClientFactory: () => _FakeHttpClient((uri) {
          if (uri.path == '/user/219522771') {
            return _FakeHttpResponse(
              HttpStatus.ok,
              jsonEncode({
                'id': 219522771,
                'login': 'Lemonochka',
                'name': 'Alice',
                'html_url': 'https://github.com/Lemonochka',
                'avatar_url':
                    'https://avatars.githubusercontent.com/u/219522771?v=4',
              }),
            );
          }
          return _FakeHttpResponse(HttpStatus.notFound, '{}');
        }),
      );

      final list = await service.fetchSpecialThanks();
      expect(list, hasLength(1));
      expect(list.single.id, 219522771);
      expect(list.single.displayName, 'Alice');
      expect(list.single.login, 'Lemonochka');
      expect(list.single.profileUrl, 'https://github.com/Lemonochka');
    });
  });
}
