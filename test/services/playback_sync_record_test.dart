import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jellydawtyl/services/pending_playback_changes.dart';
import 'package:jellydawtyl/services/playback_sync_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const duration = Duration(minutes: 20);
  late Directory dir;
  late String video;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('jd_record');
    video = '${dir.path}/Show_S001E001_a_720p.mp4';
    await File('$video.json').writeAsString(jsonEncode({'Id': 'a'}));
  });
  tearDown(() => dir.delete(recursive: true));

  Future<Map<String, dynamic>> userData() async =>
      (jsonDecode(await File('$video.json').readAsString())['UserData'] as Map?)
          ?.cast<String, dynamic>() ??
      {};

  Future<void> record(
    Duration position, {
    Duration length = duration,
    bool finished = false,
  }) => PlaybackSyncService.instance.record(
    itemId: 'a',
    filePath: video,
    position: position,
    duration: length,
    stopped: true,
    finished: finished,
  );

  test(
    'a report from a stopped player does not erase the watched mark',
    () async {
      await record(duration);
      // player.stop() resets both the position and the duration to zero.
      await record(Duration.zero, length: Duration.zero);
      expect((await userData())['Played'], isTrue);
    },
  );

  test('skipping the credits marks the episode as watched', () async {
    await record(const Duration(minutes: 17), finished: true);
    expect(await userData(), {
      'Played': true,
      'PlaybackPositionTicks': duration.inMicroseconds * 10,
    });
  });

  test('leaving halfway keeps the position and is not watched', () async {
    await record(const Duration(minutes: 10));
    expect(await userData(), {
      'Played': false,
      'PlaybackPositionTicks': const Duration(minutes: 10).inMicroseconds * 10,
    });
  });

  test('reports are saved in the order they were made', () async {
    final periodic = record(const Duration(minutes: 18));
    final last = record(duration, finished: true);
    await Future.wait([periodic, last]);
    expect((await userData())['Played'], isTrue);
  });

  test('an unknown duration never counts as finished', () {
    expect(isPlaybackFinished(Duration.zero, Duration.zero), isFalse);
    expect(isPlaybackFinished(const Duration(minutes: 19), duration), isTrue);
    expect(isPlaybackFinished(const Duration(minutes: 18), duration), isFalse);
  });
}
