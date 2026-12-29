import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import 'download_service.dart';
import 'jellyfin_api.dart';
import 'pending_playback_changes.dart';
import 'storage_service.dart';
import '../utils/jellyfin_auth.dart';

/// Syncs offline playback up to Jellyfin and mirrors Jellyfin user data back
/// into metadata sidecars for downloaded videos.
class PlaybackSyncService {
  PlaybackSyncService._();
  static final PlaybackSyncService instance = PlaybackSyncService._();

  static const _storageKey = 'offline_playback_changes_v1';
  static const _itemBatchSize = 50;
  static const _reconcileThrottle = Duration(seconds: 30);

  final StorageService _storage = StorageService();
  final Map<String, Map<String, dynamic>> _pending = {};
  final Map<String, int> _socketRevisions = {};
  final ValueNotifier<int> downloadedMetadataRevision = ValueNotifier(0);

  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  StreamSubscription<dynamic>? _socketSubscription;
  WebSocket? _socket;
  Timer? _socketKeepAliveTimer;
  Timer? _retryTimer;
  Timer? _socketReconnectTimer;
  Future<void>? _refreshFuture;
  Future<void> _socketMessageQueue = Future<void>.value();
  Map<String, List<File>>? _downloadedMetadataFiles;
  DateTime? _lastReconcileStartedAt;
  String? _socketCredentialsKey;
  int _socketReconnectAttempts = 0;
  bool _initialized = false;
  bool _isSyncing = false;
  bool _socketConnecting = false;
  bool _isForeground = true;

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final encoded = await _storage.getString(_storageKey);
      if (encoded != null && encoded.isNotEmpty) {
        final decoded = jsonDecode(encoded) as Map<String, dynamic>;
        _pending.addAll(
          decoded.map(
            (id, value) =>
                MapEntry(id, Map<String, dynamic>.from(value as Map)),
          ),
        );
      }
    } catch (error) {
      debugPrint(
        'Nie udało się odczytać kolejki synchronizacji odtwarzania: $error',
      );
    }
    // Changes queued by older versions have no owner. They were recorded
    // by the account logged in now (logout did not clear the queue), so
    // they are assigned to it once.
    if (_pending.values.any((change) => change['userId'] == null)) {
      try {
        final userId = (await _storage.getCredentials())?['userId'];
        if (userId != null) {
          for (final change in _pending.values) {
            change['userId'] ??= userId;
          }
          await _save();
        }
      } catch (_) {
        // Retried at the next start.
      }
    }

    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      states,
    ) {
      if (states.any((state) => state != ConnectivityResult.none)) {
        unawaited(syncPending());
        unawaited(_ensureSocketConnected());
        unawaited(refreshDownloadedUserData(force: true));
      }
    });
    _retryTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(syncPending()),
    );
    unawaited(syncPending());
    unawaited(_ensureSocketConnected());
    unawaited(refreshDownloadedUserData(force: true));
  }

  void onAppPaused() {
    _isForeground = false;
    _socketReconnectTimer?.cancel();
    _socketReconnectTimer = null;
    final socket = _socket;
    _socket = null;
    _socketCredentialsKey = null;
    _socketKeepAliveTimer?.cancel();
    _socketKeepAliveTimer = null;
    unawaited(_socketSubscription?.cancel());
    _socketSubscription = null;
    if (socket != null) unawaited(socket.close(WebSocketStatus.goingAway));
  }

  void onAppResumed() {
    _isForeground = true;
    unawaited(syncPending());
    unawaited(_ensureSocketConnected());
    unawaited(refreshDownloadedUserData(force: true));
  }

  void onCredentialsChanged() {
    _closeSocket();
    unawaited(_ensureSocketConnected());
    unawaited(refreshDownloadedUserData(force: true));
  }

  Future<void> _recordQueue = Future<void>.value();

  /// Saves the position locally and queues it for Jellyfin. Calls are handled
  /// one by one, so a periodic report cannot overwrite the final one.
  ///
  /// [finished] marks the item as watched whatever the exact position is, for
  /// example when the credits were skipped.
  Future<void> record({
    required String itemId,
    required String filePath,
    required Duration position,
    required Duration duration,
    required bool stopped,
    bool finished = false,
  }) {
    return _recordQueue = _recordQueue
        .then(
          (_) => _record(
            itemId: itemId,
            filePath: filePath,
            position: position,
            duration: duration,
            stopped: stopped,
            finished: finished,
          ),
        )
        .catchError((Object error) {
          debugPrint('Nie udało się zapisać postępu: $error');
        });
  }

  Future<void> _record({
    required String itemId,
    required String filePath,
    required Duration position,
    required Duration duration,
    required bool stopped,
    required bool finished,
  }) async {
    // Without a duration nothing was played; saving it would erase progress.
    if (itemId.isEmpty || duration <= Duration.zero) return;
    final durationMs = duration.inMilliseconds;
    final positionMs = finished
        ? durationMs
        : position.inMilliseconds.clamp(0, durationMs);
    final played = finished || isPlaybackFinished(position, duration);

    // Make offline playback visible immediately, even without a network.
    try {
      await DownloadService().updateSidecar(filePath, (data) {
        if (data == null) return null;
        return {
          ...data,
          'UserData': {
            ...?(data['UserData'] as Map?)?.cast<String, dynamic>(),
            'PlaybackPositionTicks': positionMs * 10000,
            'Played': played,
          },
        };
      });
      downloadedMetadataRevision.value++;
    } catch (error) {
      debugPrint('Nie udało się zapisać lokalnego postępu: $error');
    }

    String? userId;
    try {
      userId = (await _storage.getCredentials())?['userId'];
    } catch (_) {}
    _pending[itemId] = {
      'itemId': itemId,
      'userId': ?userId,
      'positionMs': positionMs,
      'durationMs': durationMs,
      'played': played,
      'stopped': stopped,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
    };
    await _save();
    unawaited(syncPending());
  }

  /// Reconciles only downloaded item IDs, in bounded batches. This is called
  /// on app resume/connectivity restoration and when Downloads is opened.
  Future<void> refreshDownloadedUserData({bool force = false}) {
    if (_refreshFuture != null) return _refreshFuture!;
    final now = DateTime.now();
    if (!force &&
        _lastReconcileStartedAt != null &&
        now.difference(_lastReconcileStartedAt!) < _reconcileThrottle) {
      return Future<void>.value();
    }
    _lastReconcileStartedAt = now;
    final refresh = _refreshDownloadedUserData();
    _refreshFuture = refresh;
    return refresh.whenComplete(() => _refreshFuture = null);
  }

  Future<void> _refreshDownloadedUserData() async {
    // Flush this device's newer offline edits before applying a server snapshot.
    await syncPending();
    if (_isSyncing) return;

    Map<String, String>? credentials;
    try {
      credentials = await _storage.getCredentials();
    } catch (error) {
      debugPrint(
        'Nie można odczytać danych do synchronizacji (${error.runtimeType}).',
      );
      return;
    }
    if (credentials == null) return;
    unawaited(DownloadService().repairMissingMetadata(credentials));
    final filesByItemId = await _scanDownloadedMetadataFiles();
    _downloadedMetadataFiles = filesByItemId;
    final itemIds = filesByItemId.keys.toList();
    if (itemIds.isEmpty) return;

    final api = JellyfinApi();
    final pendingAtStart = _pending.keys.toSet();
    final socketRevisionsAtStart = Map<String, int>.from(_socketRevisions);
    var changed = false;
    for (var start = 0; start < itemIds.length; start += _itemBatchSize) {
      final end = min(start + _itemBatchSize, itemIds.length);
      final ids = itemIds.sublist(start, end);
      final items = await api.fetchUserDataForItems(
        baseUrl: credentials['baseUrl']!,
        token: credentials['token']!,
        userId: credentials['userId']!,
        itemIds: ids,
      );
      for (final item in items) {
        final itemId = item['Id']?.toString();
        final userData = item['UserData'];
        if (itemId == null ||
            userData is! Map ||
            pendingAtStart.contains(itemId) ||
            _pending.containsKey(itemId) ||
            (_socketRevisions[itemId] ?? 0) >
                (socketRevisionsAtStart[itemId] ?? 0)) {
          continue;
        }
        changed |= await _writeUserDataToSidecars(
          filesByItemId[itemId] ?? const [],
          Map<String, dynamic>.from(userData),
        );
      }
    }
    if (changed) downloadedMetadataRevision.value++;
  }

  Future<Map<String, List<File>>> _scanDownloadedMetadataFiles() async {
    final result = <String, List<File>>{};
    try {
      final root = Directory(await DownloadService().getDirectoryPath());
      if (!await root.exists()) return result;
      await for (final folder in root.list(followLinks: false)) {
        if (folder is! Directory) continue;
        await for (final entity in folder.list(followLinks: false)) {
          if (entity is! File || !entity.path.toLowerCase().endsWith('.mp4')) {
            continue;
          }
          final metadataFile = File('${entity.path}.json');
          if (!await metadataFile.exists()) continue;
          try {
            final metadata = jsonDecode(await metadataFile.readAsString());
            if (metadata is! Map) continue;
            final itemId = metadata['Id']?.toString();
            if (itemId == null || itemId.isEmpty) continue;
            result.putIfAbsent(itemId, () => []).add(metadataFile);
          } catch (_) {
            // Ignore incomplete or older sidecars; they will not be synced.
          }
        }
      }
    } catch (error) {
      debugPrint('Nie udało się znaleźć metadanych pobranych odcinków: $error');
    }
    return result;
  }

  Future<bool> _writeUserDataToSidecars(
    List<File> sidecars,
    Map<String, dynamic> remoteUserData,
  ) async {
    var changed = false;
    const syncFields = {
      'Played',
      'PlaybackPositionTicks',
      'PlayedPercentage',
      'PlayCount',
      'LastPlayedDate',
      'IsFavorite',
      'UnplayedItemCount',
    };
    for (final file in sidecars) {
      try {
        final videoPath = file.path.substring(0, file.path.length - 5);
        await DownloadService().updateSidecar(videoPath, (data) {
          if (data == null) return null;
          final userData = Map<String, dynamic>.from(
            data['UserData'] as Map? ?? {},
          );
          var fileChanged = false;
          for (final field in syncFields) {
            if (!remoteUserData.containsKey(field)) continue;
            if (userData[field] != remoteUserData[field]) fileChanged = true;
            userData[field] = remoteUserData[field];
          }
          if (!fileChanged) return null;
          changed = true;
          return {...data, 'UserData': userData};
        });
      } catch (error) {
        debugPrint('Nie udało się zaktualizować ${file.path}: $error');
      }
    }
    return changed;
  }

  Future<void> syncPending() async {
    if (_isSyncing || _pending.isEmpty) return;
    _isSyncing = true;
    try {
      final credentials = await _storage.getCredentials();
      if (credentials == null || credentials['token'] == null) return;
      final api = JellyfinApi();
      await flushPendingPlaybackChanges(
        pending: _pending,
        // Only this account's changes; another user's wait for them.
        include: (change) => belongsToUser(change, credentials['userId']),
        synchronize: (change) async {
          final position = Duration(
            milliseconds: change['positionMs'] as int? ?? 0,
          );
          return synchronizePlaybackChange(
            change: change,
            reportProgress: () => api.reportPlaybackProgress(
              baseUrl: credentials['baseUrl']!,
              token: credentials['token']!,
              userId: credentials['userId']!,
              itemId: change['itemId'] as String,
              position: position,
              isPaused: true,
              isStopped: change['stopped'] as bool? ?? true,
            ),
            markPlayed: () => api.setPlayed(
              baseUrl: credentials['baseUrl']!,
              token: credentials['token']!,
              userId: credentials['userId']!,
              itemId: change['itemId'] as String,
              played: true,
            ),
          );
        },
        save: _save,
      );
    } catch (error) {
      debugPrint('Synchronizacja postępu odtwarzania nie powiodła się: $error');
    } finally {
      _isSyncing = false;
    }
  }

  Future<void> _ensureSocketConnected() async {
    if (!_initialized || !_isForeground || _socketConnecting) return;
    _socketConnecting = true;
    try {
      final credentials = await _storage.getCredentials();
      if (credentials == null) return;
      final baseUrl = credentials['baseUrl']!;
      final token = credentials['token']!;
      final userId = credentials['userId']!;
      final credentialsKey = '$baseUrl|$token|$userId';
      if (_socketCredentialsKey == credentialsKey &&
          (_socket?.readyState == WebSocket.open ||
              _socket?.readyState == WebSocket.connecting)) {
        return;
      }
      if (_socket != null) _closeSocket();

      final deviceId = await _getDeviceId();
      final baseUri = Uri.parse(baseUrl);
      final scheme = baseUri.scheme == 'https' ? 'wss' : 'ws';
      final basePath = baseUri.path.replaceFirst(RegExp(r'/+$'), '');
      final socketUri = baseUri.replace(
        scheme: scheme,
        path: '$basePath/socket',
        queryParameters: {...baseUri.queryParameters, 'deviceId': deviceId},
      );
      final socket = await WebSocket.connect(
        socketUri.toString(),
        headers: jellyfinAuthHeaders(token),
      );
      if (!_isForeground) {
        await socket.close(WebSocketStatus.goingAway);
        return;
      }
      _socket = socket;
      _socketCredentialsKey = credentialsKey;
      _socketReconnectAttempts = 0;
      _socketReconnectTimer?.cancel();
      _socketKeepAliveTimer?.cancel();
      _socketKeepAliveTimer = Timer.periodic(const Duration(seconds: 20), (_) {
        if (socket.readyState == WebSocket.open) {
          socket.add(jsonEncode({'MessageType': 'KeepAlive'}));
        }
      });
      _socketSubscription = socket.listen(
        (message) {
          _socketMessageQueue = _socketMessageQueue
              .then((_) => _handleSocketMessage(message, userId))
              .catchError((Object error) {
                debugPrint(
                  'Nie udało się obsłużyć wiadomości Jellyfin: $error',
                );
              });
        },
        onError: (_) => _onSocketEnded(socket),
        onDone: () => _onSocketEnded(socket),
        cancelOnError: true,
      );
    } catch (error) {
      debugPrint('Nie udało się połączyć z kanałem Jellyfin.');
      _scheduleSocketReconnect();
    } finally {
      _socketConnecting = false;
    }
  }

  void _closeSocket() {
    final socket = _socket;
    _socket = null;
    _socketCredentialsKey = null;
    _socketKeepAliveTimer?.cancel();
    _socketKeepAliveTimer = null;
    unawaited(_socketSubscription?.cancel());
    _socketSubscription = null;
    if (socket != null) unawaited(socket.close(WebSocketStatus.goingAway));
  }

  void _onSocketEnded(WebSocket socket) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    _socketCredentialsKey = null;
    _socketKeepAliveTimer?.cancel();
    _socketKeepAliveTimer = null;
    _socketSubscription = null;
    _scheduleSocketReconnect();
  }

  void _scheduleSocketReconnect() {
    if (!_initialized || !_isForeground || _socketReconnectTimer != null) {
      return;
    }
    final seconds = min(60, 2 << min(_socketReconnectAttempts, 5));
    _socketReconnectAttempts++;
    _socketReconnectTimer = Timer(Duration(seconds: seconds), () {
      _socketReconnectTimer = null;
      unawaited(_ensureSocketConnected());
    });
  }

  Future<void> _handleSocketMessage(dynamic message, String userId) async {
    try {
      final decoded = jsonDecode(message.toString());
      if (decoded is! Map || decoded['MessageType'] != 'UserDataChanged') {
        return;
      }
      final payload = decoded['Data'];
      if (payload is! Map || payload['UserId']?.toString() != userId) return;
      final entries = payload['UserDataList'];
      if (entries is! List) return;

      var filesByItemId = _downloadedMetadataFiles;
      var refreshedIndexAfterMiss = false;
      for (final entry in entries) {
        if (entry is! Map) continue;
        final itemId = entry['ItemId']?.toString();
        if (itemId == null || itemId.isEmpty || _pending.containsKey(itemId)) {
          continue;
        }
        _socketRevisions.update(
          itemId,
          (revision) => revision + 1,
          ifAbsent: () => 1,
        );
        filesByItemId ??= await _scanDownloadedMetadataFiles();
        if (!filesByItemId.containsKey(itemId) && !refreshedIndexAfterMiss) {
          // A download may have completed since the last index was built.
          filesByItemId = await _scanDownloadedMetadataFiles();
          _downloadedMetadataFiles = filesByItemId;
          refreshedIndexAfterMiss = true;
        }
        final sidecars = filesByItemId[itemId];
        if (sidecars == null || sidecars.isEmpty) continue;
        if (await _writeUserDataToSidecars(
          sidecars,
          Map<String, dynamic>.from(entry),
        )) {
          downloadedMetadataRevision.value++;
        }
      }
      _downloadedMetadataFiles ??= filesByItemId;
    } catch (error) {
      debugPrint('Nie udało się zastosować zmiany Jellyfin UserData: $error');
    }
  }

  Future<String> _getDeviceId() => _storage.getDeviceId();

  Future<void> dispose() async {
    await _connectivitySubscription?.cancel();
    _connectivitySubscription = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _socketReconnectTimer?.cancel();
    _socketReconnectTimer = null;
    onAppPaused();
    _initialized = false;
  }

  Future<void> _save() =>
      _storage.saveString(_storageKey, jsonEncode(_pending));
}
