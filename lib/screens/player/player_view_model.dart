import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:audio_session/audio_session.dart';
import 'package:audio_service/audio_service.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../main.dart'; // globalny audioHandler
import '../../models/media_segment.dart';
import '../../utils/download_file_name.dart';
import '../../services/jellyfin_api.dart';
import '../../services/pending_playback_changes.dart';
import '../../services/playback_sync_service.dart';
import '../../services/storage_service.dart';
import '../../utils/jellyfin_auth.dart';
import 'audio_fallback.dart';
import 'offline_episodes.dart';
import 'player_tls.dart';

class PlayerViewModel extends ChangeNotifier {
  // === Parametry Wejściowe ===
  final String originalUrl;
  final String title;
  final String itemId;
  final String? baseUrl;
  final String? token;
  final String? userId;
  final bool isOffline;
  final int? startPositionMs;

  // Callback nawigacji (wywoływany, gdy trzeba odtworzyć następny/poprzedni odcinek)
  final void Function(String url, String title, String itemId, bool isOffline)?
  onPlayNext;
  final void Function(String url, String title, String itemId, bool isOffline)?
  onPlayPrevious;

  // === Komponenty Odtwarzacza ===
  late final Player player;
  late final VideoController controller;

  // === Stan UI ===
  bool isLoading = true;
  String? error;

  // === Stan Strumieni (Jakość, Audio, Napisy) ===
  int? selectedWidth;
  int? selectedBitrate;
  int? selectedAudioIndex;
  int? selectedSubtitleIndex;
  bool _isChangingEpisode = false;

  String? _sourceVideoCodec;
  List<dynamic> jellyfinAudioStreams = [];
  List<dynamic> jellyfinSubtitleStreams = [];
  Map<String, dynamic>? itemData;

  String? currentExternalSubtitlePath;
  List<File> localSubtitleFiles = [];
  final Map<String, String> localSubtitleLabels = {};

  // === Segmenty do pominięcia (Intro Skipper / MediaSegments) ===
  List<MediaSegment> segments = const [];
  MediaSegment? activeSegment;
  bool _showSkipButton = true;
  bool _autoSkipIntro = false;
  bool _autoSkipCredits = false;
  bool _autoPlayNext = true;
  final Set<Duration> _autoSkippedSegments = {};
  StreamSubscription<Duration>? _positionSubscription;

  // === Sesja odtwarzania na serwerze ===
  // PlaySessionId wiąże raporty z zadaniem transkodowania, żeby serwer mógł
  // zatrzymać ffmpeg po zakończeniu lub zmianie jakości.
  String _playSessionId = _newPlaySessionId();
  String? _deviceId;

  static String _newPlaySessionId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  // === Dźwięk, którego urządzenie nie umie dekodować (np. TrueHD) ===
  // Wspólne dla kolejnych odcinków, żeby nie powtarzać nieudanej próby.
  static final Set<String> _unsupportedAudioCodecs = {};
  // Serwer przekodowuje wtedy sam dźwięk, a obraz kopiuje bez zmian.
  bool _transcodeAudio = false;

  bool get _isTranscoding => selectedWidth != null || _transcodeAudio;

  String get _playMethod => _isTranscoding ? 'Transcode' : 'DirectPlay';

  // === Stan Wewnętrzny Logiki ===
  Timer? _progressTimer;
  Duration? _pendingSeek;
  // Rośnie przy każdym ponownym otwarciu strumienia; unieważnia opóźnione
  // operacje zaplanowane dla poprzedniego.
  int _openGeneration = 0;
  bool _firstLoadDone = false;
  bool _hasPerformedInitialSeek = false;
  bool _isDisposed = false;
  bool _isHandlingCompletion = false;

  PlayerViewModel({
    required this.originalUrl,
    required this.title,
    required this.itemId,
    this.baseUrl,
    this.token,
    this.userId,
    this.isOffline = false,
    this.startPositionMs,
    this.onPlayNext,
    this.onPlayPrevious,
  }) {
    player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 32 * 1024 * 1024,
        ready: null,
      ),
    );
    controller = VideoController(player);
  }

  // ==========================================
  // INICJALIZACJA
  // ==========================================
  Future<void> init() async {
    try {
      WakelockPlus.enable();

      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());

      audioHandler.attachPlayer(player);
      final artworkUri = await _cacheArtworkUri();
      audioHandler.mediaItem.add(
        MediaItem(
          id: itemId,
          title: title,
          album: 'JellyDawtyl',
          artUri: artworkUri,
        ),
      );

      audioHandler.onSkipToNextLocal = () {
        if (hasNextEpisode) skipToNext();
      };

      audioHandler.onSkipToPreviousLocal = () {
        if (hasPreviousEpisode) skipToPrevious();
      };

      await _fetchJellyfinStreamData();
      _choosePlayableAudio();
      await _loadSkipSettings();
      unawaited(_loadSegments());
      if (!isOffline) _deviceId = await StorageService().getDeviceId();

      final storage = StorageService();
      await configurePlayerTls(
        player,
        baseUrl: isOffline ? null : baseUrl,
        enabled: await storage.getSetting(
          playerTlsVerifySettingKey,
          defaultValue: playerTlsVerifyDefault,
        ),
      );

      // Od razu ładujemy listę odcinków serialu (potrzebne do przycisków nawigacji)
      if (isOffline) {
        _loadOfflineEpisodes();
      } else {
        await _ensureEpisodesLoaded();
      }

      if (isOffline) {
        await player.setRate(1.0);
        await _findLocalSubtitles();
      }

      String finalSource = isOffline
          ? File(originalUrl).absolute.path
          : _buildCompatibleUrl(originalUrl);

      final headers = token != null ? jellyfinAuthHeaders(token!) : null;

      _setupPlayerListeners();

      await player.open(Media(finalSource, httpHeaders: headers), play: true);
      _reportSessionStart();

      if (isOffline || baseUrl != null) {
        _startProgressReporting();
      }
    } catch (e) {
      _setError("Wystąpił błąd inicjalizacji odtwarzacza.");
      debugPrint('Błąd inicjalizacji odtwarzacza (${e.runtimeType}).');
    }
  }

  void _updateAudioHandlerEpisodeStatus() {
    audioHandler.updateEpisodeStatus(hasPreviousEpisode, hasNextEpisode);
  }

  Future<Uri?> _cacheArtworkUri() async {
    if (isOffline || baseUrl == null || token == null) return null;
    // HttpOverrides.global (ServerCertificateTrust) already applies the
    // per-host certificate trust to every HttpClient.
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('$baseUrl/Items/$itemId/Images/Primary'),
      );
      request.headers.set('Authorization', jellyfinAuthorization(token!));
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      if (response.statusCode != HttpStatus.ok) return null;
      final bytes = await response
          .fold<List<int>>(<int>[], (buffer, chunk) => buffer..addAll(chunk))
          .timeout(const Duration(seconds: 5));
      if (bytes.isEmpty) return null;
      final file = File('${Directory.systemTemp.path}/jellydawtyl_art_$itemId');
      await file.writeAsBytes(bytes, flush: true);
      return file.uri;
    } catch (error) {
      debugPrint(
        'Nie udało się pobrać grafiki odtwarzania (${error.runtimeType}).',
      );
      return null;
    } finally {
      client.close();
    }
  }

  void _setupPlayerListeners() {
    player.stream.tracks.listen((tracks) {
      if (_isTranscoding && currentExternalSubtitlePath != null) {
        final currentId = player.state.track.subtitle.id;
        if (!currentId.contains('.srt')) {
          player.setSubtitleTrack(
            SubtitleTrack.uri(currentExternalSubtitlePath!),
          );
        }
      }
    });

    player.stream.duration.listen((duration) async {
      if (duration.inSeconds > 0 && !_firstLoadDone) {
        _firstLoadDone = true;

        final generation = _openGeneration;
        bool isStale() => _isDisposed || generation != _openGeneration;

        // Daj odtwarzaczowi "odetchnąć" po otwarciu strumienia
        await Future.delayed(const Duration(milliseconds: 200));
        if (isStale()) return;

        _applyInitialTracks();

        // Pozycja sprzed ponownego otwarcia, a przy pierwszym otwarciu
        // startPositionMs (tylko raz).
        final target = _pendingSeek ?? _initialSeek;
        if (target == null) return;
        // Seek do zera w HLS gubi pierwsze sekundy, a strumień i tak zaczyna
        // się od początku.
        if (target < const Duration(seconds: 2)) {
          _pendingSeek = null;
          _hasPerformedInitialSeek = true;
          isLoading = false;
          notifyListeners();
          return;
        }
        // Pause -> delay -> seek -> delay -> play dla stabilności
        await player.pause();
        await Future.delayed(const Duration(milliseconds: 100));
        if (isStale()) return;
        await player.seek(target);
        if (isStale()) return;
        _pendingSeek = null;
        _hasPerformedInitialSeek = true;
        await Future.delayed(const Duration(milliseconds: 100));
        if (isStale()) return;
        await player.play();
      }
    });

    player.stream.completed.listen((completed) {
      if (completed && !_isDisposed) {
        _handlePlaybackCompleted();
      }
    });

    player.stream.error.listen((event) {
      if (!_isDisposed) {
        debugPrint("Player Error: $event");
        if (_handleUnsupportedAudio(event)) return;
        // Ignoruj błędy TCP - to przejściowe błędy połączeń
        if (!event.toString().contains('tcp:') &&
            !event.toString().contains('ffurl_read') &&
            !isLoading) {
          _setError("Wystapił błąd odtwarzania.");
        }
      }
    });

    player.stream.playing.listen((isPlaying) async {
      if (isPlaying && !_isDisposed) {
        if (isLoading) {
          isLoading = false;
          notifyListeners();
        }
      }
    });
  }

  // ==========================================
  // LOGIKA STRUMIENI I ZMIANY JAKOŚCI
  // ==========================================
  Future<void> changeOnlineQuality(int? width, int? bitrate) async {
    if (selectedWidth == width) return;

    if (width != null && !_isTranscoding) {
      selectedAudioIndex =
          _getTrueJellyfinIndexAudio(
            player.state.track.audio,
            player.state.tracks.audio,
          ) ??
          selectedAudioIndex;
      selectedSubtitleIndex =
          _getTrueJellyfinIndexSub(
            player.state.track.subtitle,
            player.state.tracks.subtitle,
          ) ??
          selectedSubtitleIndex;
    }

    selectedWidth = width;
    selectedBitrate = bitrate;
    _choosePlayableAudio();
    await _reopenStream();
  }

  Duration? get _initialSeek =>
      !_hasPerformedInitialSeek && (startPositionMs ?? 0) > 0
      ? Duration(milliseconds: startPositionMs!)
      : null;

  /// Otwiera strumień od nowa z bieżącymi ustawieniami i wraca do tej samej
  /// pozycji.
  Future<void> _reopenStream() async {
    _openGeneration++;
    _pendingSeek ??= _initialSeek ?? player.state.position;
    isLoading = true;
    _firstLoadDone =
        false; // Reset, aby duration listener obsłużył _pendingSeek
    notifyListeners();

    // End the previous server session first, so its transcode stops now
    // instead of running until the server's own timeout.
    _reportSessionStopped(position: _pendingSeek ?? Duration.zero);
    _playSessionId = _newPlaySessionId();

    final newUrl = _buildCompatibleUrl(originalUrl);
    final headers = token != null ? jellyfinAuthHeaders(token!) : null;

    await player.open(Media(newUrl, httpHeaders: headers), play: true);
    _reportSessionStart();
  }

  void _reportSessionStart() {
    if (isOffline || baseUrl == null || token == null || userId == null) {
      return;
    }
    unawaited(
      JellyfinApi().reportPlaybackProgress(
        baseUrl: baseUrl!,
        token: token!,
        userId: userId!,
        itemId: itemId,
        position: Duration(milliseconds: startPositionMs ?? 0),
        isPaused: false,
        isStopped: false,
        isStart: true,
        playSessionId: _playSessionId,
        mediaSourceId: itemId,
        playMethod: _playMethod,
      ),
    );
  }

  void _reportSessionStopped({required Duration position}) {
    if (isOffline || baseUrl == null || token == null || userId == null) {
      return;
    }
    unawaited(
      JellyfinApi().reportPlaybackProgress(
        baseUrl: baseUrl!,
        token: token!,
        userId: userId!,
        itemId: itemId,
        position: position,
        isPaused: false,
        isStopped: true,
        playSessionId: _playSessionId,
        mediaSourceId: itemId,
        playMethod: _playMethod,
      ),
    );
  }

  void setAudioTrack(dynamic track, {bool isJellyfinIndex = false}) {
    if (isOffline || !isJellyfinIndex) {
      player.setAudioTrack(track);
    } else {
      selectedAudioIndex = track as int;
      final wasTranscoding = _isTranscoding;
      _choosePlayableAudio();
      if (wasTranscoding || _isTranscoding) {
        unawaited(_reopenStream());
      } else {
        _applyOriginalAudio();
      }
    }
    notifyListeners();
  }

  /// Gdy urządzenie nie obsługuje wybranej ścieżki, bierze inną w tym samym
  /// języku, a jeśli jej nie ma, włącza przekodowanie dźwięku na serwerze.
  void _choosePlayableAudio() {
    _transcodeAudio = false;
    // Przy obniżonej jakości serwer i tak wysyła AAC.
    if (isOffline || selectedWidth != null) return;
    if (!isAudioUnsupported(
      jellyfinAudioStreams,
      selectedAudioIndex,
      _unsupportedAudioCodecs,
    )) {
      return;
    }
    final alternative = playableAudioAlternative(
      jellyfinAudioStreams,
      selectedAudioIndex,
      _unsupportedAudioCodecs,
    );
    if (alternative != null) {
      selectedAudioIndex = alternative;
    } else {
      _transcodeAudio = true;
    }
  }

  /// Reaguje na brak dekodera dźwięku. Zwraca false, gdy [message] dotyczy
  /// czego innego albo nic nie da się zrobić.
  bool _handleUnsupportedAudio(String message) {
    final codec = failedDecoderCodec(message);
    if (codec == null) return false;

    if (isOffline) {
      final tracks = player.state.tracks.audio
          .where((t) => t.id != 'no' && t.id != 'auto')
          .toList();
      if (!tracks.any((t) => t.codec?.toLowerCase() == codec)) return false;
      _unsupportedAudioCodecs.add(codec);
      final playable = tracks
          .where(
            (t) => !_unsupportedAudioCodecs.contains(t.codec?.toLowerCase()),
          )
          .firstOrNull;
      if (playable == null) return false;
      player.setAudioTrack(playable);
      notifyListeners();
      return true;
    }

    if (!jellyfinAudioStreams.any(
      (s) => (s['Codec'] as String?)?.toLowerCase() == codec,
    )) {
      return false;
    }
    _unsupportedAudioCodecs.add(codec);
    // Spóźniony błąd poprzedniego strumienia; nowy gra już z AAC.
    if (_isTranscoding) return true;

    final previousIndex = selectedAudioIndex;
    _choosePlayableAudio();
    if (_transcodeAudio) {
      unawaited(_reopenStream());
    } else if (selectedAudioIndex != previousIndex) {
      _applyOriginalAudio();
      notifyListeners();
    }
    return true;
  }

  Future<void> setSubtitleTrack(
    dynamic track, {
    bool isJellyfinIndex = false,
    String? externalPath,
  }) async {
    if (externalPath != null) {
      currentExternalSubtitlePath = externalPath;
      player.setSubtitleTrack(SubtitleTrack.uri(externalPath));
    } else if (isOffline || !isJellyfinIndex) {
      currentExternalSubtitlePath = null;
      player.setSubtitleTrack(track);
    } else {
      selectedSubtitleIndex = track as int?;
      if (!_isTranscoding) {
        _applyOriginalSubtitles();
      } else {
        await _applyExternalSubtitles();
      }
    }
    notifyListeners();
  }

  // ==========================================
  // METODY WEWNĘTRZNE (API & URL)
  // ==========================================
  Future<void> _fetchJellyfinStreamData() async {
    if (isOffline || baseUrl == null || token == null) return;

    final httpClient = HttpClient();
    try {
      final url = Uri.parse(
        '$baseUrl/Items/$itemId',
      ).replace(queryParameters: {'UserId': '$userId'});
      final request = await httpClient.getUrl(url);
      request.headers.set('Authorization', jellyfinAuthorization(token!));
      final response = await request.close();

      if (response.statusCode == 200) {
        final data = jsonDecode(await response.transform(utf8.decoder).join());
        itemData = data;

        final sources = data['MediaSources'] as List?;
        if (sources != null && sources.isNotEmpty) {
          final streams = sources[0]['MediaStreams'] as List?;
          if (streams != null) {
            _sourceVideoCodec =
                streams.where((s) => s['Type'] == 'Video').firstOrNull?['Codec']
                    as String?;
            jellyfinAudioStreams = streams
                .where((s) => s['Type'] == 'Audio')
                .toList();
            jellyfinSubtitleStreams = streams
                .where((s) => s['Type'] == 'Subtitle')
                .toList();

            if (selectedAudioIndex == null && jellyfinAudioStreams.isNotEmpty) {
              try {
                selectedAudioIndex = jellyfinAudioStreams.firstWhere(
                  (s) => s['IsDefault'] == true,
                )['Index'];
              } catch (_) {
                selectedAudioIndex = jellyfinAudioStreams.first['Index'];
              }
            }
            if (selectedSubtitleIndex == null &&
                jellyfinSubtitleStreams.isNotEmpty) {
              try {
                selectedSubtitleIndex = jellyfinSubtitleStreams.firstWhere(
                  (s) => s['IsDefault'] == true,
                )['Index'];
              } catch (_) {}
            }
            notifyListeners();
          }
        }
      }
    } catch (e) {
      debugPrint('Błąd pobierania strumieni (${e.runtimeType}).');
    } finally {
      httpClient.close();
    }
  }

  String _buildCompatibleUrl(String url) {
    if (isOffline) return url;

    if (selectedWidth != null && selectedBitrate != null && baseUrl != null) {
      final query = <String, String>{
        'MediaSourceId': itemId,
        'VideoCodec': 'h264',
        'AudioCodec': 'aac,mp3',
        'VideoBitrate': '$selectedBitrate',
        'AudioBitrate': '320000',
        'MaxWidth': '$selectedWidth',
        'TranscodingMaxAudioChannels': '2',
        'SegmentContainer': 'ts',
        'MinSegments': '1',
        'BreakOnNonKeyFrames': 'True',
        'EnableAdaptiveBitrateStreaming': 'true',
        'RequireAvc': 'false',
      };
      if (selectedAudioIndex != null) {
        query['AudioStreamIndex'] = '$selectedAudioIndex';
      }
      query['PlaySessionId'] = _playSessionId;
      if (_deviceId != null) query['DeviceId'] = _deviceId!;
      return Uri.parse(
        '$baseUrl/Videos/$itemId/master.m3u8',
      ).replace(queryParameters: query).toString();
    }

    if (_transcodeAudio && baseUrl != null) {
      // Kodek źródła na pierwszym miejscu i brak limitów rozdzielczości oraz
      // bitrate pozwalają serwerowi skopiować obraz bez przekodowania.
      return Uri.parse('$baseUrl/Videos/$itemId/master.m3u8')
          .replace(
            queryParameters: {
              'MediaSourceId': itemId,
              // Tylko HEVC i H.264 da się skopiować do segmentów ts.
              'VideoCodec': _sourceVideoCodec?.toLowerCase() == 'hevc'
                  ? 'hevc,h264'
                  : 'h264',
              'AudioCodec': 'aac',
              'AudioBitrate': '384000',
              'TranscodingMaxAudioChannels': '6',
              // mpv po przewinięciu segmentów mp4 z Jellyfina przestaje grać.
              'SegmentContainer': 'ts',
              'MinSegments': '1',
              'AllowVideoStreamCopy': 'true',
              'AllowAudioStreamCopy': 'false',
              'AudioStreamIndex': '$selectedAudioIndex',
              'PlaySessionId': _playSessionId,
              'DeviceId': ?_deviceId,
            },
          )
          .toString();
    }

    final uri = Uri.parse(url);
    final query = Map<String, String>.from(uri.queryParameters);
    query.remove('api_key');
    query.remove('ApiKey');
    query['Static'] = 'true';
    // Usuwamy ALL problematyczne parametry które mogą kolidować z seekiem
    query.removeWhere(
      (key, value) => [
        'MaxWidth',
        'VideoBitrate',
        'VideoCodec',
        'AudioCodec',
        'MaxFramerate',
        'AudioBitrate',
        'MaxAudioChannels',
        'StartTimeTicks',
        'StartTime',
      ].contains(key),
    );

    return uri.replace(queryParameters: query).toString();
  }

  Future<void> _applyExternalSubtitles() async {
    if (selectedSubtitleIndex == null || baseUrl == null || token == null) {
      player.setSubtitleTrack(SubtitleTrack.no());
      currentExternalSubtitlePath = null;
      notifyListeners();
      return;
    }
    final httpClient = HttpClient();
    try {
      final subUrl = Uri.parse(
        '$baseUrl/Videos/$itemId/$itemId/Subtitles/$selectedSubtitleIndex/0/Stream.srt',
      );
      final request = await httpClient.getUrl(subUrl);
      request.headers.set('Authorization', jellyfinAuthorization(token!));
      final response = await request.close();

      if (response.statusCode == 200) {
        final content = await response.transform(utf8.decoder).join();
        final file = File(
          '${Directory.systemTemp.path}/subs_${itemId}_$selectedSubtitleIndex.srt',
        );
        await file.writeAsString(content);

        currentExternalSubtitlePath = file.path;
        player.setSubtitleTrack(
          SubtitleTrack.uri(currentExternalSubtitlePath!),
        );
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Błąd pobierania napisów (${e.runtimeType}).');
    } finally {
      httpClient.close();
    }
  }

  void _applyInitialTracks() async {
    if (!_isTranscoding) {
      _applyOriginalAudio();
      _applyOriginalSubtitles();
      if (isOffline && currentExternalSubtitlePath != null) {
        player.setSubtitleTrack(
          SubtitleTrack.uri(currentExternalSubtitlePath!),
        );
      }
    } else {
      if (!isOffline) await _applyExternalSubtitles();
    }
  }

  void _applyOriginalAudio() {
    if (selectedAudioIndex == null) return;
    final jfIndex = jellyfinAudioStreams.indexWhere(
      (s) => s['Index'] == selectedAudioIndex,
    );
    final realTracks = player.state.tracks.audio
        .where((t) => t.id != 'no' && t.id != 'auto')
        .toList();
    if (jfIndex != -1 && jfIndex < realTracks.length) {
      player.setAudioTrack(realTracks[jfIndex]);
    }
  }

  void _applyOriginalSubtitles() {
    if (selectedSubtitleIndex == null) {
      player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }
    final jfIndex = jellyfinSubtitleStreams.indexWhere(
      (s) => s['Index'] == selectedSubtitleIndex,
    );
    final realTracks = player.state.tracks.subtitle
        .where((t) => t.id != 'no' && t.id != 'auto')
        .toList();
    if (jfIndex != -1 && jfIndex < realTracks.length) {
      player.setSubtitleTrack(realTracks[jfIndex]);
    }
  }

  int? _getTrueJellyfinIndexAudio(AudioTrack track, List<AudioTrack> tracks) {
    if (track.id == 'no' || track.id == 'auto') return null;
    final real = tracks.where((t) => t.id != 'no' && t.id != 'auto').toList();
    final pos = real.indexWhere((t) => t.id == track.id);
    if (pos != -1 && pos < jellyfinAudioStreams.length) {
      return jellyfinAudioStreams[pos]['Index'];
    }
    return null;
  }

  int? _getTrueJellyfinIndexSub(
    SubtitleTrack track,
    List<SubtitleTrack> tracks,
  ) {
    if (track.id == 'no' || track.id == 'auto') return null;
    final real = tracks.where((t) => t.id != 'no' && t.id != 'auto').toList();
    final pos = real.indexWhere((t) => t.id == track.id);
    if (pos != -1 && pos < jellyfinSubtitleStreams.length) {
      return jellyfinSubtitleStreams[pos]['Index'];
    }
    return null;
  }

  // ==========================================
  // PROGRESS & AUTO-PLAY LOGIC
  // ==========================================
  void _startProgressReporting() {
    _progressTimer = Timer.periodic(const Duration(seconds: 15), (timer) {
      if (player.state.playing) {
        if (isOffline) {
          unawaited(_recordOfflineProgress(stopped: false));
        } else if (baseUrl != null && token != null && userId != null) {
          JellyfinApi().reportPlaybackProgress(
            baseUrl: baseUrl!,
            token: token!,
            userId: userId!,
            itemId: itemId,
            position: player.state.position,
            isPaused: false,
            isStopped: false,
            playSessionId: _playSessionId,
            mediaSourceId: itemId,
            playMethod: _playMethod,
          );
        }
      }
    });
  }

  // Końcowa pozycja jest już zapisana. Po player.stop() odtwarzacz podaje
  // pozycję 0, a zapisanie jej skasowałoby postęp i oznaczenie „obejrzane”.
  bool _finalProgressReported = false;

  /// Zapisuje końcową pozycję; wywołuj przed player.stop() i dispose.
  /// [finished] oznacza odcinek jako obejrzany mimo pominięcia napisów.
  Future<void> _reportFinalProgress({bool finished = false}) async {
    if (_finalProgressReported) return;
    _finalProgressReported = true;
    _progressTimer?.cancel();
    final duration = player.state.duration;
    if (isOffline) {
      await _recordOfflineProgress(stopped: true, finished: finished);
    } else {
      _reportSessionStopped(
        position: finished && duration > Duration.zero
            ? duration
            : _initialSeek ?? player.state.position,
      );
    }
  }

  Future<void> _recordOfflineProgress({
    required bool stopped,
    bool finished = false,
  }) async {
    // Zanim odtwarzacz wróci do zapisanej minuty, jego pozycja to 0.
    if (!finished && _initialSeek != null) return;
    final currentId = itemId.isNotEmpty ? itemId : _offlineCurrentItemId();
    if (currentId.isEmpty) return;
    await PlaybackSyncService.instance.record(
      itemId: currentId,
      filePath: originalUrl,
      position: player.state.position,
      duration: player.state.duration,
      stopped: stopped,
      finished: finished,
    );
  }

  String _offlineCurrentItemId() {
    if (_currentEpisodeIndex < 0 ||
        _episodeItems == null ||
        _currentEpisodeIndex >= _episodeItems!.length) {
      return '';
    }
    return _episodeItems![_currentEpisodeIndex]['Id'] as String? ?? '';
  }

  // === Widoczność przycisków pomijania odcinków ===
  bool _episodesLoaded = false;
  List<dynamic>? _episodeItems;
  int _currentEpisodeIndex = -1;

  bool get hasNextEpisode =>
      _episodesLoaded &&
      _currentEpisodeIndex >= 0 &&
      _currentEpisodeIndex + 1 < (_episodeItems?.length ?? 0);
  bool get hasPreviousEpisode => _episodesLoaded && _currentEpisodeIndex > 0;

  /// Publiczna metoda: pomiń do następnego odcinka. [finished] oznacza, że
  /// bieżący został obejrzany do końca (albo do napisów końcowych).
  Future<void> skipToNext({bool finished = false}) async {
    if (_isChangingEpisode || !hasNextEpisode) return;
    _isChangingEpisode = true; // Zabezpieczenie panelu PiP!
    await _reportFinalProgress(finished: finished);
    if (_isDisposed) return;
    final nextItem = _episodeItems![_currentEpisodeIndex + 1];
    final nextUrl = isOffline
        ? (_resolveOfflineUrlForEpisode(nextItem) ?? '')
        : '$baseUrl/Videos/${nextItem['Id']}/stream.mp4';
    // Zatrzymaj poprzedni strumień przed utworzeniem kolejnego ekranu.
    // Samo dispose jest asynchroniczne w media_kit i przy zmianie z
    // powiadomienia oba odcinki mogły przez to grać jednocześnie.
    await player.stop();
    if (_isDisposed) return;
    onPlayNext?.call(
      nextUrl,
      nextItem['Name'] ?? 'Odcinek',
      nextItem['Id'] ?? '',
      isOffline,
    );
  }

  /// Publiczna metoda: pomiń do poprzedniego odcinka
  Future<void> skipToPrevious() async {
    if (_isChangingEpisode || !hasPreviousEpisode) return;
    _isChangingEpisode = true; // Zabezpieczenie panelu PiP!
    await _reportFinalProgress();
    if (_isDisposed) return;
    final prevItem = _episodeItems![_currentEpisodeIndex - 1];
    final prevUrl = isOffline
        ? (_resolveOfflineUrlForEpisode(prevItem) ?? '')
        : '$baseUrl/Videos/${prevItem['Id']}/stream.mp4';
    await player.stop();
    if (_isDisposed) return;
    onPlayPrevious?.call(
      prevUrl,
      prevItem['Name'] ?? 'Odcinek',
      prevItem['Id'] ?? '',
      isOffline,
    );
  }

  /// W trybie offline: skanuje katalog z plikami i buduje listę odcinków.
  /// Odcinek pobrany w kilku jakościach jest na liście raz, więc „następny
  /// odcinek” nie odtwarza tego samego w innej jakości.
  void _loadOfflineEpisodes() {
    try {
      final file = File(originalUrl);
      final dir = file.parent;
      final videoFiles = dir.listSync().whereType<File>().where((f) {
        final lower = f.path.toLowerCase();
        return lower.endsWith('.mp4') ||
            lower.endsWith('.mkv') ||
            lower.endsWith('.m4v') ||
            lower.endsWith('.avi');
      }).toList();

      if (videoFiles.isEmpty) {
        debugPrint("_loadOfflineEpisodes: brak plików w folderze");
        return;
      }

      final candidates = videoFiles.map((f) {
        var metadata = metadataFromFileName(f.path);
        final metadataFile = File('${f.path}.json');
        if (metadataFile.existsSync()) {
          try {
            metadata = {
              ...metadata,
              ...jsonDecode(metadataFile.readAsStringSync()) as Map,
            };
          } catch (_) {}
        }
        return OfflineEpisodeFile(path: f.path, metadata: metadata);
      }).toList();

      _episodeItems = buildOfflineEpisodeList(
        candidates,
        currentPath: file.path,
        pathSeparator: Platform.pathSeparator,
      );
      _currentEpisodeIndex = _episodeItems!.indexWhere(
        (item) => item['Path'] == file.path,
      );

      _episodesLoaded = true;
      notifyListeners();
      _updateAudioHandlerEpisodeStatus();
      debugPrint(
        "Offline episodes loaded: ${_episodeItems!.length}, current index: $_currentEpisodeIndex",
      );
    } catch (e) {
      debugPrint("Błąd ładowania offline odcinków: $e");
    }
  }

  String? _resolveOfflineUrlForEpisode(Map<String, dynamic> episodeItem) {
    // W trybie offline zwracamy ścieżkę zapisaną w _loadOfflineEpisodes
    return episodeItem['Path'] as String?;
  }

  Future<void> _handlePlaybackCompleted() async {
    if (_isHandlingCompletion || _isChangingEpisode) return;
    _isHandlingCompletion = true;

    // Zerwany strumień też kończy odtwarzanie, więc liczy się pozycja.
    final finished = isPlaybackFinished(
      player.state.position,
      player.state.duration,
    );
    if (isOffline) {
      await _recordOfflineProgress(stopped: true, finished: finished);
    }

    final autoPlay = await StorageService().getSetting(
      'setting_autoplay',
      defaultValue: true,
    );
    if (_isDisposed || !autoPlay || onPlayNext == null) {
      _isHandlingCompletion = false;
      return;
    }

    if (isOffline) {
      await _playNextOffline(finished: finished);
    } else {
      await _playNextOnline(finished: finished);
    }

    if (!_isChangingEpisode) {
      _isHandlingCompletion = false;
    }
  }

  Future<void> _playNextOffline({required bool finished}) async {
    if (!_episodesLoaded) {
      _loadOfflineEpisodes();
    }
    if (hasNextEpisode) {
      await skipToNext(finished: finished);
    }
  }

  Future<void> _playNextOnline({required bool finished}) async {
    await _ensureEpisodesLoaded();
    if (hasNextEpisode) {
      await skipToNext(finished: finished);
    }
  }

  /// Ładuje listę odcinków serialu i znajduje indeks bieżącego
  Future<void> _ensureEpisodesLoaded() async {
    if (_episodesLoaded) return;
    if (itemData == null || itemData!['Type'] != 'Episode') return;
    final httpClient = HttpClient();
    try {
      final seriesId = itemData!['SeriesId'];
      if (seriesId == null) return;

      // Load the whole series. Keeping the query limited to the current season
      // made the next episode disappear at the season boundary.
      final url = Uri.parse(
        '$baseUrl/Shows/$seriesId/Episodes',
      ).replace(queryParameters: {'UserId': '$userId', 'Limit': '10000'});
      final request = await httpClient.getUrl(url);
      request.headers.set('Authorization', jellyfinAuthorization(token!));
      final response = await request.close();

      if (response.statusCode == 200) {
        final data = jsonDecode(await response.transform(utf8.decoder).join());
        _episodeItems = data['Items'] as List?;
        if (_episodeItems != null) {
          _episodeItems!.sort((a, b) {
            final seasonComparison = ((a['ParentIndexNumber'] as num?) ?? 0)
                .compareTo((b['ParentIndexNumber'] as num?) ?? 0);
            if (seasonComparison != 0) return seasonComparison;
            return ((a['IndexNumber'] as num?) ?? 0).compareTo(
              (b['IndexNumber'] as num?) ?? 0,
            );
          });
          _currentEpisodeIndex = _episodeItems!.indexWhere(
            (item) => item['Id'] == itemId,
          );
          _episodesLoaded = true;
          notifyListeners();
          _updateAudioHandlerEpisodeStatus();
        }
      }
    } catch (e) {
      debugPrint("Błąd ładowania listy odcinków: $e");
    } finally {
      httpClient.close();
    }
  }

  Future<void> _findLocalSubtitles() async {
    try {
      final videoFile = File(originalUrl);
      final dir = videoFile.parent;
      final videoFileName = videoFile.path.split(Platform.pathSeparator).last;
      final subtitleFiles = <File>[];
      localSubtitleLabels.clear();
      final metadataFile = File('${videoFile.path}.json');
      if (await metadataFile.exists()) {
        try {
          final metadata = jsonDecode(await metadataFile.readAsString());
          final subtitleEntries = metadata is Map
              ? metadata['DownloadedSubtitles']
              : null;
          if (subtitleEntries is List) {
            for (final entry in subtitleEntries) {
              if (entry is! Map || entry['Path'] is! String) continue;
              final relativePath = (entry['Path'] as String).replaceAll(
                '/',
                Platform.pathSeparator,
              );
              final subtitleFile = File('${dir.path}/$relativePath');
              if (await subtitleFile.exists() &&
                  await subtitleFile.length() > 0) {
                subtitleFiles.add(subtitleFile);
                localSubtitleLabels[subtitleFile.path] =
                    _subtitleLabelFromMetadata(entry, subtitleFile);
              }
            }
          }
        } catch (error) {
          debugPrint('Nie udało się odczytać listy napisów offline: $error');
        }
      }

      // Zgodność ze starszymi pobraniami, które zapisywały SRT obok filmu.
      if (subtitleFiles.isEmpty) {
        final videoStem = videoFileName.replaceFirst(RegExp(r'\.[^.]+$'), '');
        final episodeSubtitleDir = Directory(
          '${dir.path}/$videoStem.subtitles',
        );
        if (await episodeSubtitleDir.exists()) {
          subtitleFiles.addAll(
            episodeSubtitleDir.listSync().whereType<File>().where(
              (file) => RegExp(
                r'\.(srt|ass|ssa|vtt|smi|ttml)$',
                caseSensitive: false,
              ).hasMatch(file.path),
            ),
          );
        }
        if (subtitleFiles.isEmpty) {
          subtitleFiles.addAll(
            dir.listSync().whereType<File>().where((file) {
              final name = file.path.split(Platform.pathSeparator).last;
              return name.startsWith(videoStem) &&
                  name.toLowerCase().endsWith('.srt');
            }),
          );
        }
      }
      for (final subtitleFile in subtitleFiles) {
        localSubtitleLabels.putIfAbsent(
          subtitleFile.path,
          () => _subtitleFileLabel(subtitleFile),
        );
      }
      localSubtitleFiles = subtitleFiles;

      if (localSubtitleFiles.isNotEmpty &&
          currentExternalSubtitlePath == null) {
        currentExternalSubtitlePath = localSubtitleFiles.first.path;

        // WAŻNE: Informujemy interfejs, że znaleźliśmy i wybraliśmy domyślne napisy z pliku!
        notifyListeners();
      }
    } catch (e) {
      debugPrint("Błąd szukania lokalnych napisów: $e");
    }
  }

  String localSubtitleLabel(File file) =>
      localSubtitleLabels[file.path] ?? _subtitleFileLabel(file);

  String _subtitleLabelFromMetadata(dynamic entry, File file) {
    final title = (entry['DisplayTitle'] ?? '').toString().trim();
    final language = (entry['Language'] ?? '').toString().trim();
    final codec = (entry['Codec'] ?? '').toString().trim().toUpperCase();

    if (title.isNotEmpty &&
        (language.isEmpty ||
            title.toLowerCase().contains(language.toLowerCase()))) {
      return title;
    }
    if (title.isNotEmpty && language.isNotEmpty) return '$language — $title';
    if (title.isNotEmpty) return title;
    if (language.isNotEmpty && codec.isNotEmpty) return '$language ($codec)';
    if (language.isNotEmpty) return language;
    return _subtitleFileLabel(file);
  }

  String _subtitleFileLabel(File file) {
    final fileName = file.uri.pathSegments.last;
    final withoutExtension = fileName.replaceFirst(RegExp(r'\.[^.]+$'), '');
    return withoutExtension.replaceAll('_', ' ').trim();
  }

  // ==========================================
  // POMIJANIE INTRO / NAPISÓW (Intro Skipper)
  // ==========================================
  Future<void> _loadSkipSettings() async {
    final storage = StorageService();
    _showSkipButton = await storage.getSetting(
      'setting_show_skip_button',
      defaultValue: true,
    );
    _autoSkipIntro = await storage.getSetting(
      'setting_auto_skip_intro',
      defaultValue: false,
    );
    _autoSkipCredits = await storage.getSetting(
      'setting_auto_skip_credits',
      defaultValue: false,
    );
    _autoPlayNext = await storage.getSetting(
      'setting_autoplay',
      defaultValue: true,
    );
  }

  Future<void> _loadSegments() async {
    if (!_showSkipButton && !_autoSkipIntro && !_autoSkipCredits) return;
    List<MediaSegment> loaded = const [];
    try {
      if (isOffline) {
        final metadataFile = File('$originalUrl.json');
        if (await metadataFile.exists()) {
          final metadata = jsonDecode(await metadataFile.readAsString());
          if (metadata is Map) {
            loaded = MediaSegment.listFromJson(metadata['MediaSegments']);
          }
        }
      } else if (baseUrl != null && token != null) {
        loaded = MediaSegment.listFromJson(
          await JellyfinApi().fetchMediaSegments(
            baseUrl: baseUrl!,
            token: token!,
            itemId: itemId,
          ),
        );
      }
    } catch (error) {
      debugPrint('Nie udało się wczytać segmentów (${error.runtimeType}).');
    }
    if (_isDisposed || loaded.isEmpty) return;
    segments = loaded;
    _positionSubscription ??= player.stream.position.listen(_onPosition);
  }

  void _onPosition(Duration position) {
    if (_isDisposed || isLoading) return;
    final segment = activeSegmentAt(segments, position);
    if (segment != null && !_autoSkippedSegments.contains(segment.start)) {
      final auto =
          (segment.isIntroLike && _autoSkipIntro) ||
          (segment.type == MediaSegmentType.outro && _autoSkipCredits);
      if (auto) {
        // Only once per segment: seeking back into it plays it normally.
        _autoSkippedSegments.add(segment.start);
        // Without autoplay, skipping credits automatically only seeks.
        unawaited(skipSegment(segment, allowNextEpisode: _autoPlayNext));
        return;
      }
    }
    final visible = _showSkipButton ? segment : null;
    if (!identical(visible, activeSegment)) {
      activeSegment = visible;
      notifyListeners();
    }
  }

  /// Skips [segment] (the active one by default). Credits that run to the
  /// end of the episode go straight to the next episode when there is one.
  Future<void> skipSegment(
    MediaSegment? segment, {
    bool allowNextEpisode = true,
  }) async {
    final target = segment ?? activeSegment;
    if (target == null || _isDisposed) return;
    activeSegment = null;
    notifyListeners();
    final duration = player.state.duration;
    final reachesEnd =
        duration > Duration.zero &&
        target.end >= duration - const Duration(seconds: 3);
    if (target.type == MediaSegmentType.outro &&
        reachesEnd &&
        hasNextEpisode &&
        allowNextEpisode) {
      await skipToNext(finished: true);
      return;
    }
    var end = target.end;
    if (duration > Duration.zero && end > duration) end = duration;
    await player.seek(end);
  }

  void _setError(String msg) {
    error = msg;
    isLoading = false;
    notifyListeners();
  }

  // ==========================================
  // DISPOSE
  // ==========================================
  @override
  void dispose() {
    _isDisposed = true;
    _progressTimer?.cancel();
    _positionSubscription?.cancel();
    final ownsAudioSession = audioHandler.isAttachedTo(player);

    unawaited(_reportFinalProgress());

    // UBIJAMY sesję tylko wtedy, gdy UŻYTKOWNIK WYCHODZI Z ODTWARZACZA
    // Nie ubijamy, jeśli po prostu zmienił odcinek
    if (ownsAudioSession && !_isChangingEpisode) {
      audioHandler.stop();
    }
    audioHandler.detachPlayer(player);

    player.dispose();
    if (ownsAudioSession) {
      WakelockPlus.disable();
    }
    super.dispose();
  }
}
