import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../utils/jellyfin_auth.dart';
import 'jellyfin_api.dart';

/// Settings of the Jellyser server plugin (`GET /Jellyser/Config`).
class JellyserConfig {
  /// Public address of Jellyseerr, without a trailing slash.
  final String url;
  final String label;
  final bool autoLogin;
  final bool showHomeCard;
  final bool showDetailButton;

  const JellyserConfig({
    required this.url,
    this.label = 'Jellyser',
    this.autoLogin = true,
    this.showHomeCard = true,
    this.showDetailButton = true,
  });

  /// Null when the administrator has not entered the address yet.
  static JellyserConfig? fromJson(Map<String, dynamic> json) {
    final url = (json['Url'] as String? ?? '').replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'https' && uri.scheme != 'http') return null;
    final label = (json['Label'] as String? ?? '').trim();
    return JellyserConfig(
      url: url,
      label: label.isEmpty ? 'Jellyser' : label,
      autoLogin: json['AutoLogin'] != false,
      showHomeCard: json['ShowHomeCard'] != false,
      showDetailButton: json['ShowDetailButton'] != false,
    );
  }
}

enum JellyserAvailability {
  none,
  requested,
  processing,
  partial,
  available,
  blocked,
}

// MediaStatus of Jellyseerr; 1 is "unknown" and 7 is "deleted".
JellyserAvailability _availability(Object? status) => switch (status) {
  2 => JellyserAvailability.requested,
  3 => JellyserAvailability.processing,
  4 => JellyserAvailability.partial,
  5 => JellyserAvailability.available,
  6 => JellyserAvailability.blocked,
  _ => JellyserAvailability.none,
};

int? _year(Object? date) => date is String && date.length >= 4
    ? int.tryParse(date.substring(0, 4))
    : null;

String? _image(Object? path, String size) {
  if (path is! String || path.isEmpty) return null;
  // Series may come from TVDB, which gives complete addresses.
  if (path.startsWith('http')) return path;
  return 'https://image.tmdb.org/t/p/$size$path';
}

Iterable<Map<String, dynamic>> _maps(Object? list) => list is List
    ? list.whereType<Map<dynamic, dynamic>>().map(Map<String, dynamic>.from)
    : const [];

/// A movie or a series from search results and trending lists.
class JellyserItem {
  final int tmdbId;
  final bool isMovie;
  final String title;
  final int? year;
  final String? posterUrl;
  final JellyserAvailability availability;

  const JellyserItem({
    required this.tmdbId,
    required this.isMovie,
    required this.title,
    this.year,
    this.posterUrl,
    this.availability = JellyserAvailability.none,
  });

  /// Null for people and collections, which cannot be requested.
  static JellyserItem? fromJson(Map<String, dynamic> json) {
    final type = json['mediaType'];
    final id = json['id'];
    if (id is! int || (type != 'movie' && type != 'tv')) return null;
    final media = json['mediaInfo'];
    return JellyserItem(
      tmdbId: id,
      isMovie: type == 'movie',
      title: (json['title'] ?? json['name'] ?? '').toString(),
      year: _year(json['releaseDate'] ?? json['firstAirDate']),
      posterUrl: _image(json['posterPath'], 'w342'),
      availability: _availability(media is Map ? media['status'] : null),
    );
  }
}

class JellyserSeason {
  final int number;
  final String name;
  final int episodeCount;
  final JellyserAvailability availability;

  const JellyserSeason({
    required this.number,
    required this.name,
    required this.episodeCount,
    this.availability = JellyserAvailability.none,
  });

  bool get canRequest =>
      availability == JellyserAvailability.none && episodeCount > 0;
}

/// Full data of a movie or a series, with everything needed to request it.
class JellyserDetails {
  final JellyserItem item;
  final String overview;
  final String? backdropUrl;
  final double? rating;
  final List<String> genres;
  final List<JellyserSeason> seasons;

  /// Item in the Jellyfin library, when it is already there.
  final String? jellyfinId;

  const JellyserDetails({
    required this.item,
    this.overview = '',
    this.backdropUrl,
    this.rating,
    this.genres = const [],
    this.seasons = const [],
    this.jellyfinId,
  });

  bool get canRequest =>
      item.availability != JellyserAvailability.blocked &&
      (item.isMovie
          ? item.availability == JellyserAvailability.none
          : seasons.any((s) => s.canRequest));

  factory JellyserDetails.fromJson(
    Map<String, dynamic> json, {
    required bool isMovie,
  }) {
    final media = json['mediaInfo'] is Map
        ? Map<String, dynamic>.from(json['mediaInfo'] as Map)
        : const <String, dynamic>{};
    // Declined (3) and completed (5) requests do not block a new one.
    final active = _maps(media['requests'])
        .where((r) => r['is4k'] != true && r['status'] != 3 && r['status'] != 5)
        .toList();
    final requestedSeasons = {
      for (final r in active)
        for (final s in _maps(r['seasons'])) s['seasonNumber'],
    };
    final seasonStatus = {
      for (final s in _maps(media['seasons'])) s['seasonNumber']: s['status'],
    };

    JellyserAvailability orRequested(Object? status, bool requested) {
      final value = _availability(status);
      return value == JellyserAvailability.none && requested
          ? JellyserAvailability.requested
          : value;
    }

    final rating = json['voteAverage'];
    final jellyfinId = media['jellyfinMediaId'];
    return JellyserDetails(
      item: JellyserItem(
        tmdbId: json['id'] as int,
        isMovie: isMovie,
        title: (json['title'] ?? json['name'] ?? '').toString(),
        year: _year(json['releaseDate'] ?? json['firstAirDate']),
        posterUrl: _image(json['posterPath'], 'w342'),
        availability: orRequested(media['status'], active.isNotEmpty),
      ),
      overview: json['overview'] as String? ?? '',
      backdropUrl: _image(json['backdropPath'], 'w780'),
      rating: rating is num && rating > 0 ? rating.toDouble() : null,
      genres: [
        for (final g in _maps(json['genres']))
          if (g['name'] is String) g['name'] as String,
      ],
      // Specials (season 0) are off by default in Jellyseerr.
      seasons: [
        for (final s in _maps(json['seasons']))
          if (s['seasonNumber'] is int && s['seasonNumber'] != 0)
            JellyserSeason(
              number: s['seasonNumber'] as int,
              name: s['name'] as String? ?? '',
              episodeCount: s['episodeCount'] as int? ?? 0,
              availability: orRequested(
                seasonStatus[s['seasonNumber']],
                requestedSeasons.contains(s['seasonNumber']),
              ),
            ),
      ],
      jellyfinId: jellyfinId is String && jellyfinId.isNotEmpty
          ? jellyfinId
          : null,
    );
  }
}

enum JellyserRequestStatus { pending, approved, declined, failed, completed }

class JellyserRequest {
  final int id;
  final int tmdbId;
  final bool isMovie;
  final JellyserRequestStatus status;
  final JellyserAvailability mediaAvailability;
  final List<int> seasons;

  const JellyserRequest({
    required this.id,
    required this.tmdbId,
    required this.isMovie,
    required this.status,
    this.mediaAvailability = JellyserAvailability.none,
    this.seasons = const [],
  });

  static JellyserRequest? fromJson(Map<String, dynamic> json) {
    final media = json['media'];
    final id = json['id'];
    final status = json['status'];
    if (id is! int || media is! Map || media['tmdbId'] is! int) return null;
    if (status is! int || status < 1 || status > 5) return null;
    return JellyserRequest(
      id: id,
      tmdbId: media['tmdbId'] as int,
      isMovie: json['type'] == 'movie',
      status: JellyserRequestStatus.values[status - 1],
      mediaAvailability: _availability(media['status']),
      seasons: [
        for (final s in _maps(json['seasons']))
          if (s['seasonNumber'] is int) s['seasonNumber'] as int,
      ]..sort(),
    );
  }
}

class JellyserPage<T> {
  final List<T> items;
  final bool hasMore;
  const JellyserPage(this.items, {required this.hasMore});
}

enum JellyserError {
  /// Jellyseerr did not answer.
  unreachable,

  /// Automatic sign-in is turned off in the plugin.
  autoLoginOff,

  /// Quick Connect is turned off in Jellyfin.
  quickConnectOff,

  /// Jellyseerr does not let this user in.
  accessDenied,

  /// The user may not request this kind of media.
  notAllowed,
  quotaExceeded,
  alreadyRequested,
  other,
}

class JellyserException implements Exception {
  final JellyserError error;
  const JellyserException(this.error);
  @override
  String toString() => 'JellyserException(${error.name})';
}

class _Session {
  final String cookie;
  final int userId;
  const _Session(this.cookie, this.userId);
}

/// Client for Jellyseerr, found through the Jellyser server plugin. When the
/// plugin is missing or not configured the app hides these features.
///
/// Signing in works like in the plugin: Jellyseerr starts Quick Connect and
/// the code is approved with the user's own Jellyfin token. It is done here
/// and not through `/Jellyser/Session`, because that endpoint needs both
/// addresses in one domain and so refuses e.g. a LAN address.
class JellyserApi {
  static final JellyserApi _instance = JellyserApi._();
  factory JellyserApi() => _instance;
  JellyserApi._();

  static const _cookieName = 'connect.sid';

  final Dio _jellyfin = Dio(jellyfinDioOptions);
  // Redirects are not followed, so the session never leaves the server.
  final Dio _seerr = Dio(
    jellyfinDioOptions.copyWith(
      followRedirects: false,
      validateStatus: (_) => true,
    ),
  );
  final Map<String, Future<JellyserConfig?>> _configs = {};
  final Map<String, Future<_Session>> _sessions = {};

  /// Bumped after a request is made or withdrawn.
  final ValueNotifier<int> changes = ValueNotifier(0);

  /// Null when the server has no (configured) plugin. A network error is not
  /// remembered, so the next screen asks again.
  Future<JellyserConfig?> config(String baseUrl, String token) {
    final key = '$baseUrl|$token';
    return _configs[key] ??= () async {
      try {
        final response = await _jellyfin.get<dynamic>(
          '$baseUrl/Jellyser/Config',
          options: Options(headers: jellyfinAuthHeaders(token)),
        );
        final data = response.data;
        return data is Map ? JellyserConfig.fromJson(Map.from(data)) : null;
      } catch (e) {
        final code = e is DioException ? e.response?.statusCode : null;
        if (code != 404 && code != 405) _configs.remove(key);
        return null;
      }
    }();
  }

  Future<JellyserConfig> _requireConfig(String baseUrl, String token) async {
    final value = await config(baseUrl, token);
    if (value == null) throw const JellyserException(JellyserError.unreachable);
    if (!value.autoLogin) {
      throw const JellyserException(JellyserError.autoLoginOff);
    }
    return value;
  }

  Future<Response<dynamic>> _call(
    String method,
    String url, {
    Object? body,
    String? cookie,
  }) async {
    try {
      return await _seerr.request<dynamic>(
        url,
        data: body,
        options: Options(
          method: method,
          headers: {if (cookie != null) 'Cookie': '$_cookieName=$cookie'},
        ),
      );
    } on DioException {
      throw const JellyserException(JellyserError.unreachable);
    }
  }

  Future<_Session> _signIn(
    JellyserConfig config,
    String baseUrl,
    String token,
  ) async {
    final auth = '${config.url}/api/v1/auth/jellyfin/quickconnect';
    final init = await _call('POST', '$auth/initiate', body: const {});
    final data = init.data;
    if (init.statusCode != 200 || data is! Map) {
      throw const JellyserException(JellyserError.quickConnectOff);
    }
    try {
      final approved = await _jellyfin.post<dynamic>(
        '$baseUrl/QuickConnect/Authorize',
        queryParameters: {'code': data['code']},
        options: Options(headers: jellyfinAuthHeaders(token)),
      );
      if (approved.data.toString() != 'true') {
        throw const JellyserException(JellyserError.quickConnectOff);
      }
    } on DioException {
      throw const JellyserException(JellyserError.quickConnectOff);
    }
    final login = await _call(
      'POST',
      '$auth/authenticate',
      body: {'secret': data['secret']},
    );
    final user = login.data;
    if (login.statusCode == 403) {
      throw const JellyserException(JellyserError.accessDenied);
    }
    final cookie = parseSessionCookie(login.headers['set-cookie']);
    if (login.statusCode != 200 ||
        cookie == null ||
        user is! Map ||
        user['id'] is! int) {
      throw const JellyserException(JellyserError.other);
    }
    return _Session(cookie, user['id'] as int);
  }

  @visibleForTesting
  static String? parseSessionCookie(List<String>? headers) {
    for (final header in headers ?? const <String>[]) {
      final pair = header.split(';').first;
      final eq = pair.indexOf('=');
      if (eq > 0 && pair.substring(0, eq).trim() == _cookieName) {
        final value = pair.substring(eq + 1).trim();
        if (value.isNotEmpty) return value;
      }
    }
    return null;
  }

  Future<_Session> _session(
    JellyserConfig config,
    String baseUrl,
    String token,
  ) {
    final key = '$baseUrl|$token';
    return _sessions[key] ??= () async {
      try {
        return await _signIn(config, baseUrl, token);
      } catch (_) {
        _sessions.remove(key);
        rethrow;
      }
    }();
  }

  Future<dynamic> _api(
    String method,
    String baseUrl,
    String token,
    String Function(_Session session) path, {
    Object? body,
  }) async {
    final config = await _requireConfig(baseUrl, token);
    for (var attempt = 0; ; attempt++) {
      final future = _session(config, baseUrl, token);
      final session = await future;
      final response = await _call(
        method,
        '${config.url}/api/v1${path(session)}',
        body: body,
        cookie: session.cookie,
      );
      final code = response.statusCode ?? 0;
      final data = response.data;
      // 202 means that none of the seasons can be requested any more.
      if (code >= 200 && code < 300 && code != 202) return data;
      // Without a valid session Jellyseerr answers 403 with "error"; refusals
      // for a signed-in user carry "message" instead.
      final expired = code == 403 && data is Map && data['error'] != null;
      if (expired && attempt == 0) {
        final key = '$baseUrl|$token';
        if (identical(_sessions[key], future)) _sessions.remove(key);
        continue;
      }
      debugPrint('Jellyseerr: HTTP $code');
      final message = data is Map ? '${data['message'] ?? ''}' : '';
      throw JellyserException(switch (code) {
        202 || 409 => JellyserError.alreadyRequested,
        403 when message.contains('Quota') => JellyserError.quotaExceeded,
        401 || 403 => JellyserError.notAllowed,
        502 || 503 || 504 => JellyserError.unreachable,
        _ => JellyserError.other,
      });
    }
  }

  static JellyserPage<JellyserItem> _page(dynamic data) {
    if (data is! Map) throw const JellyserException(JellyserError.other);
    final page = data['page'] as int? ?? 1;
    return JellyserPage(
      _maps(
        data['results'],
      ).map(JellyserItem.fromJson).whereType<JellyserItem>().toList(),
      hasMore: page < (data['totalPages'] as int? ?? 1),
    );
  }

  Future<JellyserPage<JellyserItem>> search(
    String baseUrl,
    String token,
    String query, {
    int page = 1,
    required String language,
  }) async => _page(
    await _api(
      'GET',
      baseUrl,
      token,
      // Jellyseerr rejects "+" for a space, so the query is encoded by hand.
      (_) =>
          '/search?query=${Uri.encodeComponent(query)}&page=$page&language=$language',
    ),
  );

  Future<JellyserPage<JellyserItem>> trending(
    String baseUrl,
    String token, {
    int page = 1,
    required String language,
  }) async => _page(
    await _api(
      'GET',
      baseUrl,
      token,
      (_) => '/discover/trending?page=$page&language=$language',
    ),
  );

  Future<JellyserDetails> details(
    String baseUrl,
    String token, {
    required int tmdbId,
    required bool isMovie,
    required String language,
  }) async {
    final data = await _api(
      'GET',
      baseUrl,
      token,
      (_) => '/${isMovie ? 'movie' : 'tv'}/$tmdbId?language=$language',
    );
    if (data is! Map) throw const JellyserException(JellyserError.other);
    return JellyserDetails.fromJson(Map.from(data), isMovie: isMovie);
  }

  /// Requests a movie, or the given [seasons] of a series.
  Future<void> request(
    String baseUrl,
    String token, {
    required int tmdbId,
    required bool isMovie,
    List<int> seasons = const [],
  }) async {
    await _api(
      'POST',
      baseUrl,
      token,
      (_) => '/request',
      body: {
        'mediaType': isMovie ? 'movie' : 'tv',
        'mediaId': tmdbId,
        if (!isMovie) 'seasons': seasons,
      },
    );
    changes.value++;
  }

  static const _requestsPageSize = 20;

  Future<JellyserPage<JellyserRequest>> myRequests(
    String baseUrl,
    String token, {
    int skip = 0,
  }) async {
    final data = await _api(
      'GET',
      baseUrl,
      token,
      (session) =>
          '/request?take=$_requestsPageSize&skip=$skip&sort=added&requestedBy=${session.userId}',
    );
    if (data is! Map) throw const JellyserException(JellyserError.other);
    final info = data['pageInfo'];
    final total = info is Map ? info['results'] as int? ?? 0 : 0;
    return JellyserPage(
      _maps(
        data['results'],
      ).map(JellyserRequest.fromJson).whereType<JellyserRequest>().toList(),
      hasMore: skip + _requestsPageSize < total,
    );
  }

  /// Withdraws a request that is still waiting for approval.
  Future<void> cancelRequest(String baseUrl, String token, int id) async {
    await _api('DELETE', baseUrl, token, (_) => '/request/$id');
    changes.value++;
  }
}
