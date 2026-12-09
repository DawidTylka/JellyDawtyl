import 'package:flutter_test/flutter_test.dart';
import 'package:jellydawtyl/screens/player/audio_fallback.dart';

void main() {
  Map<String, dynamic> audio(
    int index,
    String codec,
    String? language, [
    String? title,
  ]) => {'Index': index, 'Codec': codec, 'Language': language, 'Title': title};

  const unsupported = {'truehd'};

  test('reads the codec from the mpv decoder error', () {
    expect(
      failedDecoderCodec("Failed to initialize a decoder for codec 'truehd'."),
      'truehd',
    );
    expect(failedDecoderCodec('tcp: connection reset'), isNull);
  });

  test('only the selected stream decides whether audio is unsupported', () {
    final streams = [audio(1, 'TrueHD', 'eng'), audio(2, 'ac3', 'eng')];
    expect(isAudioUnsupported(streams, 1, unsupported), isTrue);
    expect(isAudioUnsupported(streams, 2, unsupported), isFalse);
    expect(isAudioUnsupported(streams, null, unsupported), isFalse);
  });

  test('picks a playable track in the same language', () {
    final streams = [
      audio(1, 'truehd', 'eng'),
      audio(2, 'ac3', 'pol'),
      audio(3, 'ac3', 'eng', 'Director Commentary'),
      audio(4, 'ac3', 'eng'),
    ];
    expect(playableAudioAlternative(streams, 1, unsupported), 4);
  });

  test('does not switch to another language or to commentary', () {
    final streams = [
      audio(1, 'truehd', 'eng'),
      audio(2, 'ac3', 'pol'),
      audio(3, 'ac3', 'eng', 'Commentary'),
    ];
    expect(playableAudioAlternative(streams, 1, unsupported), isNull);
  });
}
