/// Codec named in mpv's "no decoder" error, lower-cased, or null when
/// [message] reports something else.
String? failedDecoderCodec(String message) => RegExp(
  r"Failed to initialize a decoder for codec '([^']+)'",
).firstMatch(message)?.group(1)?.toLowerCase();

String? _codecOf(dynamic stream) => (stream['Codec'] as String?)?.toLowerCase();

/// Whether the Jellyfin audio stream [index] uses one of [unsupported].
bool isAudioUnsupported(
  List<dynamic> streams,
  int? index,
  Set<String> unsupported,
) => streams.any(
  (s) => s['Index'] == index && unsupported.contains(_codecOf(s)),
);

/// Index of another audio stream in the same language that the device can
/// play (Blu-ray rips often carry AC3 next to TrueHD), or null.
///
/// A different language is never picked silently, and neither is a
/// commentary track.
int? playableAudioAlternative(
  List<dynamic> streams,
  int? index,
  Set<String> unsupported,
) {
  final selected = streams.where((s) => s['Index'] == index).firstOrNull;
  if (selected == null) return null;
  bool isCommentary(dynamic s) =>
      '${s['Title'] ?? ''} ${s['DisplayTitle'] ?? ''}'.toLowerCase().contains(
        RegExp('comment|komentarz'),
      );

  return streams
          .where(
            (s) =>
                s['Index'] != index &&
                s['Language'] == selected['Language'] &&
                !unsupported.contains(_codecOf(s)) &&
                !isCommentary(s),
          )
          .firstOrNull?['Index']
      as int?;
}
