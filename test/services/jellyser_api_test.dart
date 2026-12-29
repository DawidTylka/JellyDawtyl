import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jellydawtyl/services/jellyser_api.dart';

/// Jellyfin with the plugin and Jellyseerr in one local server.
class _FakeServer {
  final HttpServer _server;
  int signIns = 0;
  String validCookie = '';
  int createStatus = 201;
  Map<String, dynamic> createBody = {'id': 1};
  final List<Map<String, dynamic>> created = [];
  final List<Uri> seen = [];
  bool configured = true;
  bool installed = true;

  _FakeServer(this._server) {
    _server.listen(_handle);
  }

  static Future<_FakeServer> start() async =>
      _FakeServer(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  String get url => 'http://127.0.0.1:${_server.port}';
  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final path = request.uri.path;
    seen.add(request.requestedUri);
    void answer(int status, Object? json) {
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(json));
      request.response.close();
    }

    if (path == '/Jellyser/Config') {
      if (!installed) return answer(404, {});
      return answer(200, {
        'Url': configured ? '$url/' : '',
        'Label': 'Prośby',
        'AutoLogin': true,
        'ShowHomeCard': false,
      });
    }
    if (path == '/QuickConnect/Authorize') {
      final ok = request.headers.value('authorization') != null;
      return answer(ok && request.uri.query == 'code=123456' ? 200 : 401, ok);
    }
    if (path.endsWith('/quickconnect/initiate')) {
      return answer(200, {'code': '123456', 'secret': 'abcdef0123'});
    }
    if (path.endsWith('/quickconnect/authenticate')) {
      expect(jsonDecode(body), {'secret': 'abcdef0123'});
      signIns++;
      validCookie = 's%3Asession$signIns.x%2By';
      request.response.headers.add(
        'set-cookie',
        'connect.sid=$validCookie; Path=/; HttpOnly',
      );
      return answer(200, {'id': 7});
    }
    // The raw value must come back unchanged, still percent-encoded.
    if (request.headers.value('cookie') != 'connect.sid=$validCookie') {
      return answer(403, {'status': 403, 'error': 'No permission'});
    }
    if (path == '/api/v1/request' && request.method == 'POST') {
      created.add(jsonDecode(body) as Map<String, dynamic>);
      return answer(createStatus, createBody);
    }
    if (path == '/api/v1/request') {
      return answer(200, {
        'pageInfo': {'results': 21},
        'results': [
          {
            'id': 3,
            'type': 'tv',
            'status': 1,
            'media': {'tmdbId': 9, 'status': 2},
            'seasons': [
              {'seasonNumber': 2},
              {'seasonNumber': 1},
            ],
          },
        ],
      });
    }
    return answer(200, {
      'page': 1,
      'totalPages': 2,
      'results': [
        {
          'id': 5,
          'mediaType': 'movie',
          'title': 'Film',
          'releaseDate': '2024-05-01',
          'posterPath': '/p.jpg',
          'mediaInfo': {'status': 5},
        },
        {'id': 6, 'mediaType': 'person', 'name': 'Ktoś'},
        {'id': 7, 'mediaType': 'tv', 'name': 'Serial', 'firstAirDate': ''},
      ],
    });
  }
}

Matcher _fails(JellyserError error) =>
    throwsA(isA<JellyserException>().having((e) => e.error, 'error', error));

void main() {
  final api = JellyserApi();
  late _FakeServer server;

  setUp(() async => server = await _FakeServer.start());
  tearDown(() => server.stop());

  test('without the plugin or its address the features stay hidden', () async {
    server.installed = false;
    expect(await api.config(server.url, 't'), isNull);
    server
      ..installed = true
      ..configured = false;
    expect(await api.config(server.url, 't2'), isNull);
  });

  test('signs in once and searches', () async {
    final config = await api.config(server.url, 't');
    expect(config?.url, server.url);
    expect(config?.label, 'Prośby');
    expect(config?.showHomeCard, isFalse);

    final results = await Future.wait([
      api.search(server.url, 't', 'zażółć gęś & co', language: 'pl'),
      api.trending(server.url, 't', language: 'pl'),
    ]);
    expect(server.signIns, 1);
    expect(results.first.hasMore, isTrue);
    expect(results.first.items.map((i) => i.title), ['Film', 'Serial']);
    expect(
      results.first.items.first.availability,
      JellyserAvailability.available,
    );
    expect(results.first.items.first.year, 2024);
    expect(results.first.items.last.year, isNull);
    final search = server.seen.firstWhere((u) => u.path.endsWith('/search'));
    expect(search.query, isNot(contains('+')));
    expect(search.queryParameters['query'], 'zażółć gęś & co');
  });

  test('an expired session is renewed and the call repeated', () async {
    await api.trending(server.url, 't', language: 'pl');
    server.validCookie = 'gone';
    final page = await api.trending(server.url, 't', language: 'pl');
    expect(page.items, hasLength(2));
    expect(server.signIns, 2);
  });

  test('sends the request and explains refusals', () async {
    await api.request(server.url, 't', tmdbId: 5, isMovie: true);
    await api.request(
      server.url,
      't',
      tmdbId: 7,
      isMovie: false,
      seasons: [1, 3],
    );
    expect(server.created, [
      {'mediaType': 'movie', 'mediaId': 5},
      {
        'mediaType': 'tv',
        'mediaId': 7,
        'seasons': [1, 3],
      },
    ]);

    Future<void> send() =>
        api.request(server.url, 't', tmdbId: 5, isMovie: true);
    for (final (status, message, error) in [
      (
        409,
        'Request for this media already exists.',
        JellyserError.alreadyRequested,
      ),
      (202, 'No seasons available to request', JellyserError.alreadyRequested),
      (403, 'Movie Quota exceeded.', JellyserError.quotaExceeded),
      (403, 'You do not have permission', JellyserError.notAllowed),
      (500, 'x', JellyserError.other),
    ]) {
      server
        ..createStatus = status
        ..createBody = {'message': message};
      await expectLater(send(), _fails(error));
    }
    // A refusal is not an expired session.
    expect(server.signIns, 1);
  });

  test('lists own requests', () async {
    final page = await api.myRequests(server.url, 't');
    expect(page.hasMore, isTrue);
    expect(page.items.single.seasons, [1, 2]);
    expect(page.items.single.status, JellyserRequestStatus.pending);
    expect(server.seen.last.queryParameters['requestedBy'], '7');
  });

  test('only seasons that are neither there nor requested can be chosen', () {
    final details = JellyserDetails.fromJson({
      'id': 1,
      'name': 'Serial',
      'seasons': [
        for (var i = 0; i <= 5; i++)
          {'seasonNumber': i, 'name': 'S$i', 'episodeCount': i == 5 ? 0 : 8},
      ],
      'mediaInfo': {
        'status': 4,
        'jellyfinMediaId': 'abc',
        'seasons': [
          {'seasonNumber': 1, 'status': 5},
          {'seasonNumber': 2, 'status': 1},
        ],
        'requests': [
          {
            'status': 1,
            'seasons': [
              {'seasonNumber': 2},
            ],
          },
          {
            'status': 3,
            'seasons': [
              {'seasonNumber': 3},
            ],
          },
        ],
      },
    }, isMovie: false);
    // No specials, 1 is available, 2 requested, 3 was declined, 5 is empty.
    expect(details.seasons.map((s) => s.number), [1, 2, 3, 4, 5]);
    expect(details.seasons.where((s) => s.canRequest).map((s) => s.number), [
      3,
      4,
    ]);
    expect(details.canRequest, isTrue);
    expect(details.jellyfinId, 'abc');
  });

  test('a movie already requested cannot be requested again', () {
    JellyserDetails movie(int requestStatus) => JellyserDetails.fromJson({
      'id': 1,
      'title': 'Film',
      'mediaInfo': {
        'status': 1,
        'requests': [
          {'status': requestStatus},
        ],
      },
    }, isMovie: true);
    expect(movie(1).canRequest, isFalse);
    expect(movie(3).canRequest, isTrue);
  });
}
