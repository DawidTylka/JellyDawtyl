import 'package:flutter/material.dart';
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import '../l10n/app_localizations.dart';
import 'player/player_screen.dart';
import '../utils/download_file_name.dart';
import '../services/download_service.dart';
import '../services/playback_sync_service.dart';
import '../widgets/active_downloads_panel.dart';
import '../widgets/ad_banner_widget.dart';
import '../widgets/message_view.dart';
import '../widgets/responsive_grid_layout.dart';
import '../widgets/media_grid_card.dart';
import '../widgets/episode_card.dart';
import '../models/episode.dart';
import '../utils/html_description.dart';

class DownloadsScreen extends StatefulWidget {
  const DownloadsScreen({super.key});

  @override
  State<DownloadsScreen> createState() => _DownloadsScreenState();
}

class _DownloadsScreenState extends State<DownloadsScreen> {
  List<FileSystemEntity> _items = [];
  Directory? _currentFolder;
  final Set<int> _selectedIndices = {};
  bool _isSelectionMode = false;
  bool _isLoading = true;
  bool _isSearching = false;
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();

  List<FileSystemEntity> get _visibleItems {
    final query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) return _items;
    return _items.where((entity) {
      if (entity is Directory) {
        return entity.path
            .split(Platform.pathSeparator)
            .last
            .toLowerCase()
            .contains(query);
      }
      if (entity is File) {
        final metadata = _readMetadata(entity);
        final haystack = [
          metadata?['Name'],
          metadata?['Overview'],
          metadata?['SeriesName'],
          entity.uri.pathSegments.last,
        ].whereType<String>().join(' ').toLowerCase();
        return haystack.contains(query);
      }
      return false;
    }).toList();
  }

  /// Sidecars of the listed files, read asynchronously in [_loadData] so
  /// that `build` does not read JSON files from disk on every frame.
  final Map<String, Map<String, dynamic>?> _metadataCache = {};

  Future<void> _refreshMetadataCache() async {
    final files = _items.whereType<File>().toList();
    final entries = await Future.wait(
      files.map((file) async {
        final jsonFile = File('${file.path}.json');
        try {
          if (!await jsonFile.exists()) return MapEntry(file.path, null);
          final decoded = jsonDecode(await jsonFile.readAsString());
          return MapEntry(
            file.path,
            decoded is Map<String, dynamic> ? decoded : null,
          );
        } catch (_) {
          return MapEntry<String, Map<String, dynamic>?>(file.path, null);
        }
      }),
    );
    _metadataCache
      ..clear()
      ..addEntries(entries);
  }

  /// The sidecar, with the file name filling in for a missing one.
  Map<String, dynamic>? _readMetadata(File videoFile) => {
    ...metadataFromFileName(videoFile.path),
    ...?_readSidecar(videoFile),
  };

  Map<String, dynamic>? _readSidecar(File videoFile) {
    if (_metadataCache.containsKey(videoFile.path)) {
      return _metadataCache[videoFile.path];
    }
    final jsonFile = File('${videoFile.path}.json');
    if (!jsonFile.existsSync()) return null;
    try {
      final decoded = jsonDecode(jsonFile.readAsStringSync());
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    PlaybackSyncService.instance.downloadedMetadataRevision.addListener(
      _onDownloadedMetadataChanged,
    );
    _loadData();
    unawaited(
      PlaybackSyncService.instance.refreshDownloadedUserData(force: true),
    );
  }

  @override
  void dispose() {
    PlaybackSyncService.instance.downloadedMetadataRevision.removeListener(
      _onDownloadedMetadataChanged,
    );
    _searchController.dispose();
    super.dispose();
  }

  void _onDownloadedMetadataChanged() {
    unawaited(
      _refreshMetadataCache().then((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  Future<void> _loadData() async {
    setState(() {
      _isLoading = true;
      _selectedIndices.clear();
      _isSelectionMode = false;
    });

    try {
      String dirPath = await DownloadService().getDirectoryPath();
      Directory? baseDir;

      if (dirPath.isNotEmpty) {
        baseDir = Directory(dirPath);
        if (!baseDir.existsSync()) {
          baseDir.createSync(recursive: true);
        }
      }

      if (baseDir != null && baseDir.existsSync()) {
        if (_currentFolder == null) {
          _items = baseDir.listSync().whereType<Directory>().toList();
        } else {
          _items = _currentFolder!
              .listSync()
              .where((e) => e is File && e.path.toLowerCase().endsWith('.mp4'))
              .toList();
        }

        _items.sort((a, b) => a.path.compareTo(b.path));
      } else {
        _items = [];
      }
      await _refreshMetadataCache();
      if (!mounted) return;

      setState(() => _isLoading = false);
    } catch (e) {
      debugPrint("Błąd ładowania danych: $e");
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _toggleSelection(int index) {
    setState(() {
      if (_selectedIndices.contains(index)) {
        _selectedIndices.remove(index);
        if (_selectedIndices.isEmpty) _isSelectionMode = false;
      } else {
        _selectedIndices.add(index);
        _isSelectionMode = true;
      }
    });
  }

  void _deleteSelected(AppLocalizations l10n) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: Theme.of(context).colorScheme.surface,
        title: Text(l10n.deleteItems(_selectedIndices.length)),
        content: Text(l10n.deleteConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () {
              List<int> sorted = _selectedIndices.toList()
                ..sort((a, b) => b.compareTo(a));
              final selectedEntities = sorted
                  .where((index) => index >= 0 && index < _visibleItems.length)
                  .map((index) => _visibleItems[index])
                  .toList();
              Navigator.of(context).pop();

              () async {
                for (final entity in selectedEntities) {
                  try {
                    // Stop a transfer into this file or folder first, or
                    // the background sync would download it again.
                    await DownloadService().cancelDownloadsInPath(entity.path);
                    if (entity.existsSync()) {
                      await entity.delete(recursive: true);
                    }
                  } catch (e) {
                    debugPrint("Nie udało się usunąć: ${e.toString()}");
                  }
                }
                if (mounted) {
                  await _loadData();
                }
              }();
            },
            child: Text(
              l10n.delete,
              style: const TextStyle(color: Colors.redAccent),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    String title = _currentFolder == null
        ? l10n.offlineFiles
        : _currentFolder!.path.split(Platform.pathSeparator).last;

    return PopScope(
      canPop: !_isSelectionMode && _currentFolder == null,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;

        if (_isSelectionMode) {
          setState(() {
            _isSelectionMode = false;
            _selectedIndices.clear();
          });
        } else if (_currentFolder != null) {
          setState(() => _currentFolder = null);
          _loadData();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: _isSelectionMode
              ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.2)
              : Theme.of(context).appBarTheme.backgroundColor,
          elevation: 0,
          title: _isSelectionMode
              ? Text(l10n.selectedCount(_selectedIndices.length))
              : _isSearching
              ? TextField(
                  controller: _searchController,
                  autofocus: true,
                  decoration: InputDecoration(
                    hintText: l10n.searchDownloadsHint,
                    border: InputBorder.none,
                  ),
                  onChanged: (value) => setState(() => _searchQuery = value),
                )
              : Text(title),
          leading: _isSelectionMode
              ? IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() {
                    _isSelectionMode = false;
                    _selectedIndices.clear();
                  }),
                )
              : (_currentFolder != null
                    ? IconButton(
                        icon: const Icon(Icons.arrow_back),
                        onPressed: () {
                          setState(() => _currentFolder = null);
                          _loadData();
                        },
                      )
                    : null),
          actions: [
            if (_isSelectionMode) ...[
              IconButton(
                icon: const Icon(Icons.select_all),
                tooltip: l10n.selectAll,
                onPressed: () => setState(() {
                  _selectedIndices.addAll(
                    List.generate(_visibleItems.length, (i) => i),
                  );
                }),
              ),
              IconButton(
                icon: const Icon(Icons.delete_sweep),
                tooltip: l10n.delete,
                onPressed: _selectedIndices.isEmpty
                    ? null
                    : () => _deleteSelected(l10n),
              ),
            ] else ...[
              if (_isSearching)
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() {
                    _isSearching = false;
                    _searchQuery = '';
                    _searchController.clear();
                  }),
                )
              else
                IconButton(
                  icon: const Icon(Icons.search),
                  tooltip: l10n.searchDownloadsHint,
                  onPressed: () => setState(() => _isSearching = true),
                ),
              if (_visibleItems.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.checklist),
                  tooltip: l10n.selectItems,
                  onPressed: () => setState(() => _isSelectionMode = true),
                ),
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: l10n.refresh,
                onPressed: _loadData,
              ),
            ],
          ],
        ),
        body: Column(
          children: [
            if (_currentFolder == null) const ActiveDownloadsPanel(),
            Expanded(
              child: _isLoading
                  ? const Center(
                      child: CircularProgressIndicator(
                        color: Colors.deepPurple,
                      ),
                    )
                  : _visibleItems.isEmpty
                  ? _buildEmptyState(l10n)
                  : (_currentFolder == null
                        ? _buildFolderGrid()
                        : _buildFileList()),
            ),
          ],
        ),

        bottomNavigationBar: const AdBannerWidget(),
      ),
    );
  }

  // Files that are too small are failed image downloads. They are skipped
  // here instead of being deleted while the widget tree is being built.
  static bool _isUsableImage(File? file) {
    try {
      return file != null && file.existsSync() && file.lengthSync() > 1000;
    } catch (_) {
      return false;
    }
  }

  Widget _buildThumbnail(File? thumbnailFile, File? coverFile) {
    final image = _isUsableImage(thumbnailFile)
        ? thumbnailFile
        : (_isUsableImage(coverFile) ? coverFile : null);
    if (image != null) {
      return Container(
        width: 100,
        height: 60,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          image: DecorationImage(image: FileImage(image), fit: BoxFit.cover),
        ),
      );
    }

    return const SizedBox(
      width: 60,
      height: 40,
      child: Icon(Icons.video_library, color: Colors.white24),
    );
  }

  Widget _buildEmptyState(AppLocalizations l10n) => MessageView(
    icon: _searchQuery.isEmpty
        ? Icons.download_for_offline_outlined
        : Icons.search_off,
    title: _searchQuery.isEmpty
        ? l10n.noOfflineFiles
        : l10n.noSearchResults(_searchQuery),
    hint: _searchQuery.isEmpty ? l10n.noOfflineFilesHint : null,
  );

  Widget _buildFolderGrid() {
    return ResponsiveGridLayout(
      itemCount: _visibleItems.length,
      itemBuilder: (context, index) {
        final folder = _visibleItems[index] as Directory;
        final folderName = folder.path.split(Platform.pathSeparator).last;
        final coverFile = File('${folder.path}/folder.jpg');
        final isSelected = _selectedIndices.contains(index);

        return MediaGridCard(
          title: folderName,
          // Używamy FileImage do ładowania z pamięci telefonu
          imageProvider: coverFile.existsSync() ? FileImage(coverFile) : null,
          fallbackIcon: Icons.folder_copy_outlined, // Ikona gdy nie ma okładki
          isSelected: isSelected,
          onTap: () {
            if (_isSelectionMode) {
              _toggleSelection(index);
            } else {
              setState(() => _currentFolder = folder);
              _loadData();
            }
          },
          onLongPress: () => _toggleSelection(index),
        );
      },
    );
  }

  Widget _buildFileList() {
    final files = _visibleItems.whereType<File>().toList();
    final episodes = files
        .where((file) => _readMetadata(file)?['Type'] == 'Episode')
        .toList();
    final otherFiles = files.where((file) => !episodes.contains(file)).toList();
    final seasons = <int, List<File>>{};
    for (final file in episodes) {
      final metadata = _readMetadata(file);
      final season =
          (metadata?['ParentIndexNumber'] as num?)?.toInt() ??
          _seasonNumber(file);
      seasons.putIfAbsent(season, () => []).add(file);
    }
    for (final seasonFiles in seasons.values) {
      seasonFiles.sort(
        (a, b) => _episodeNumber(a).compareTo(_episodeNumber(b)),
      );
    }

    return ListView(
      children: [
        ...(seasons.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
            .map((entry) {
              final seasonFiles = entry.value;
              final watched = seasonFiles.where(_isPlayed).length;
              return ExpansionTile(
                key: PageStorageKey('offline-season-${entry.key}'),
                initiallyExpanded: true,
                collapsedBackgroundColor: Colors.white12,
                backgroundColor: Colors.white10,
                leading: const Icon(
                  Icons.video_collection,
                  color: Colors.white,
                ),
                title: Row(
                  children: [
                    Text(
                      'SEZON ${entry.key}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1.2,
                      ),
                    ),
                    const SizedBox(width: 10),
                    _seasonBadge(watched, seasonFiles.length),
                  ],
                ),
                children: seasonFiles.map((file) {
                  final index = _visibleItems.indexOf(file);
                  final metadata = _readMetadata(file) ?? <String, dynamic>{};
                  final episode = Episode.fromJson({
                    ...metadata,
                    'Id': metadata['Id'] ?? '',
                    'Name': _title(file, metadata),
                    'IndexNumber':
                        metadata['IndexNumber'] ?? _episodeNumber(file),
                    'ParentIndexNumber':
                        metadata['ParentIndexNumber'] ?? entry.key,
                  });
                  final poster = File(
                    '${file.path.substring(0, file.path.length - 4)}.jpg',
                  );
                  final selected = _selectedIndices.contains(index);
                  return GestureDetector(
                    onLongPress: () => _toggleSelection(index),
                    onTap: () => _isSelectionMode
                        ? _toggleSelection(index)
                        : _playDownloaded(file, metadata),
                    child: Stack(
                      children: [
                        EpisodeCard(
                          episode: episode,
                          baseUrl: '',
                          token: '',
                          userId: '',
                          isOffline: true,
                          offlineImage: poster,
                          onDownload: () => _isSelectionMode
                              ? _toggleSelection(index)
                              : _playDownloaded(file, metadata),
                        ),
                        if (selected)
                          const Positioned(
                            right: 24,
                            top: 16,
                            child: Icon(
                              Icons.check_circle,
                              color: Colors.greenAccent,
                            ),
                          ),
                      ],
                    ),
                  );
                }).toList(),
              );
            }),
        ...otherFiles.map(_buildDownloadedMovie),
      ],
    );
  }

  Widget _seasonBadge(int watched, int total) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: Colors.deepPurpleAccent.withValues(alpha: 0.25),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Text(
      '$watched/$total',
      style: const TextStyle(color: Colors.white70, fontSize: 12),
    ),
  );

  Widget _buildDownloadedMovie(File file) {
    final index = _visibleItems.indexOf(file);
    final metadata = _readMetadata(file) ?? <String, dynamic>{};
    final poster = File('${file.path.substring(0, file.path.length - 4)}.jpg');
    final selected = _selectedIndices.contains(index);
    return ListTile(
      selected: selected,
      leading: selected
          ? const Icon(Icons.check_circle, color: Colors.greenAccent)
          : _buildThumbnail(poster, File('${file.parent.path}/folder.jpg')),
      title: Text(_title(file, metadata)),
      subtitle: Text(
        cleanHtmlDescription(metadata['Overview'] as String?),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: () => _isSelectionMode
          ? _toggleSelection(index)
          : _playDownloaded(file, metadata),
      onLongPress: () => _toggleSelection(index),
    );
  }

  Future<void> _playDownloaded(File file, Map<String, dynamic> metadata) async {
    if (_isSelectionMode) {
      final index = _visibleItems.indexOf(file);
      if (index >= 0) _toggleSelection(index);
      return;
    }
    final userData = metadata['UserData'] as Map<String, dynamic>?;
    final positionMs =
        ((userData?['PlaybackPositionTicks'] as num?)?.toInt() ?? 0) ~/ 10000;
    final durationMs =
        ((metadata['RunTimeTicks'] as num?)?.toInt() ?? 0) ~/ 10000;
    final isPlayed =
        userData?['Played'] == true ||
        (durationMs > 0 && positionMs / durationMs >= 0.95);
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => PlayerScreen(
          url: file.path,
          title: _title(file, metadata),
          isOffline: true,
          itemId: metadata['Id'] as String? ?? '',
          startPositionMs: positionMs > 0 && !isPlayed ? positionMs : null,
        ),
      ),
    );
    await _loadData();
  }

  bool _isPlayed(File file) {
    final metadata = _readMetadata(file);
    final userData = metadata?['UserData'] as Map<String, dynamic>?;
    if (userData?['Played'] == true) return true;
    final durationMs =
        ((metadata?['RunTimeTicks'] as num?)?.toInt() ?? 0) ~/ 10000;
    final positionMs =
        ((userData?['PlaybackPositionTicks'] as num?)?.toInt() ?? 0) ~/ 10000;
    return durationMs > 0 && positionMs / durationMs >= 0.95;
  }

  int _seasonNumber(File file) =>
      int.tryParse(RegExp(r'_S(\d+)E').firstMatch(file.path)?.group(1) ?? '') ??
      1;

  int _episodeNumber(File file) =>
      (_readMetadata(file)?['IndexNumber'] as num?)?.toInt() ??
      int.tryParse(
        RegExp(r'_S\d+E(\d+)').firstMatch(file.path)?.group(1) ?? '',
      ) ??
      0;

  String _title(File file, Map<String, dynamic> metadata) {
    final name = metadata['Name'];
    if (name is String && name.isNotEmpty) return name;
    final number = metadata['IndexNumber'];
    return number is int
        ? AppLocalizations.of(context)!.episodeNumber(number)
        : titleFromFileName(file.path);
  }
}
