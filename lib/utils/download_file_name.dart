/// What the name of a downloaded file says about its item.
///
/// Names look like `Show_S001E002_<item id>_720p.mp4` or
/// `Film_<item id>_original.mp4`. Used when the metadata sidecar is missing
/// or damaged, so the file can still be listed, played and marked as watched.
library;

final _episode = RegExp(r'_S(\d+)E(\d+)_');
final _itemId = RegExp(r'_([0-9a-fA-F]{32})_[^_/\\]*$');

/// Item ID written in the name; null for files of old app versions.
String? itemIdFromFileName(String path) => _itemId.firstMatch(path)?.group(1);

/// The known part of the metadata, in the format of a sidecar. Zero stands
/// for a number that the server did not know yet, so it is left out.
Map<String, dynamic> metadataFromFileName(String path) {
  final name = path.split(RegExp(r'[/\\]')).last;
  final id = itemIdFromFileName(name);
  final match = _episode.firstMatch(name);
  final season = int.parse(match?.group(1) ?? '0');
  final episode = int.parse(match?.group(2) ?? '0');
  return {
    'Id': ?id,
    if (match != null) 'Type': 'Episode',
    if (episode > 0) 'ParentIndexNumber': season,
    if (episode > 0) 'IndexNumber': episode,
  };
}

/// Title without the technical parts (numbers, item ID and quality).
String titleFromFileName(String path) {
  final name = path
      .split(RegExp(r'[/\\]'))
      .last
      .replaceAll(RegExp(r'\.mp4$', caseSensitive: false), '');
  final end =
      _episode.firstMatch(name)?.start ?? _itemId.firstMatch(name)?.start;
  return name.substring(0, end).replaceAll('_', ' ').trim();
}
