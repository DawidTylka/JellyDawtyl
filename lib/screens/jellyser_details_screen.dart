import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../models/movie.dart';
import '../services/jellyser_api.dart';
import '../widgets/jellyser_widgets.dart';
import '../widgets/message_view.dart';
import 'item_navigation.dart';

/// A movie or series in Jellyseerr: its status and the request button. For a
/// series the user picks the seasons.
class JellyserDetailsScreen extends StatefulWidget {
  final String baseUrl;
  final String token;
  final String userId;
  final int tmdbId;
  final bool isMovie;

  const JellyserDetailsScreen({
    super.key,
    required this.baseUrl,
    required this.token,
    required this.userId,
    required this.tmdbId,
    required this.isMovie,
  });

  @override
  State<JellyserDetailsScreen> createState() => _JellyserDetailsScreenState();
}

class _JellyserDetailsScreenState extends State<JellyserDetailsScreen> {
  final _api = JellyserApi();
  JellyserDetails? _details;
  Object? _error;
  bool _busy = false;
  final Set<int> _selected = {};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_details == null && _error == null) _load();
  }

  Future<void> _load() async {
    final language = Localizations.localeOf(context).languageCode;
    try {
      final details = await _api.details(
        widget.baseUrl,
        widget.token,
        tmdbId: widget.tmdbId,
        isMovie: widget.isMovie,
        language: language,
      );
      if (!mounted) return;
      setState(() {
        _details = details;
        _error = null;
        _selected.retainAll(
          details.seasons.where((s) => s.canRequest).map((s) => s.number),
        );
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _request(JellyserDetails details) async {
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await _api.request(
        widget.baseUrl,
        widget.token,
        tmdbId: widget.tmdbId,
        isMovie: widget.isMovie,
        seasons: _selected.toList()..sort(),
      );
      messenger.showSnackBar(
        SnackBar(content: Text(l10n.jellyserRequestSent(details.item.title))),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text(jellyserErrorText(l10n, e))),
      );
    }
    // Also after an error: someone else may have requested it meanwhile.
    if (mounted) await _load();
    if (mounted) setState(() => _busy = false);
  }

  Widget _buildHeader(AppLocalizations l10n, JellyserDetails details) {
    final item = details.item;
    final status = jellyserAvailabilityStyle(l10n, item.availability);
    final facts = [
      if (item.year != null) '${item.year}',
      if (details.rating != null) '★ ${details.rating!.toStringAsFixed(1)}',
      ...details.genres.take(3),
    ];
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 110,
            height: 165,
            child: JellyserPoster(url: item.posterUrl, isMovie: item.isMovie),
          ),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                item.title,
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                facts.join(' · '),
                style: const TextStyle(color: Colors.white54),
              ),
              if (status != null) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(status.$2, size: 18, color: status.$3),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        status.$1,
                        style: TextStyle(color: status.$3),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSeason(AppLocalizations l10n, JellyserSeason season) {
    final status = jellyserAvailabilityStyle(l10n, season.availability);
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      value: _selected.contains(season.number),
      onChanged: !season.canRequest || _busy
          ? null
          : (value) => setState(
              () => value == true
                  ? _selected.add(season.number)
                  : _selected.remove(season.number),
            ),
      title: Text(
        season.name.isEmpty ? '${season.number}' : season.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      secondary: status == null
          ? null
          : Tooltip(
              message: status.$1,
              child: Icon(status.$2, color: status.$3),
            ),
    );
  }

  Widget _buildBody(AppLocalizations l10n, JellyserDetails details) {
    final requestable = details.seasons.where((s) => s.canRequest).toList();
    final jellyfinId = details.jellyfinId;
    final canSend = !_busy && (widget.isMovie || _selected.isNotEmpty);
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          if (details.backdropUrl != null)
            SizedBox(
              height: 180,
              child: CachedNetworkImage(
                imageUrl: details.backdropUrl!,
                fit: BoxFit.cover,
                errorWidget: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildHeader(l10n, details),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        if (details.canRequest)
                          FilledButton.icon(
                            onPressed: canSend ? () => _request(details) : null,
                            icon: const Icon(Icons.add),
                            label: Text(
                              widget.isMovie
                                  ? l10n.jellyserRequest
                                  : l10n.jellyserRequestSeasons(
                                      _selected.length,
                                    ),
                            ),
                          ),
                        if (jellyfinId != null)
                          OutlinedButton.icon(
                            onPressed: () => openItemDetails(
                              context,
                              Movie(
                                id: jellyfinId,
                                name: details.item.title,
                                type: widget.isMovie ? 'Movie' : 'Series',
                              ),
                              baseUrl: widget.baseUrl,
                              token: widget.token,
                              userId: widget.userId,
                            ),
                            icon: const Icon(Icons.play_arrow),
                            label: Text(l10n.jellyserOpenInLibrary),
                          ),
                      ],
                    ),
                    if (details.overview.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Text(
                        details.overview,
                        style: const TextStyle(
                          color: Colors.white70,
                          height: 1.4,
                        ),
                      ),
                    ],
                    if (details.seasons.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              l10n.jellyserSeasons,
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          if (requestable.length > 1)
                            TextButton(
                              onPressed: _busy
                                  ? null
                                  : () => setState(
                                      () => _selected.addAll(
                                        requestable.map((s) => s.number),
                                      ),
                                    ),
                              child: Text(l10n.selectAll),
                            ),
                        ],
                      ),
                      for (final season in details.seasons)
                        _buildSeason(l10n, season),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final details = _details;
    return Scaffold(
      appBar: AppBar(title: Text(details?.item.title ?? '')),
      body: details != null
          ? _buildBody(l10n, details)
          : _error != null
          ? MessageView(
              icon: Icons.cloud_off,
              title: jellyserErrorText(l10n, _error),
              actionLabel: l10n.retry,
              onAction: () {
                setState(() => _error = null);
                _load();
              },
            )
          : const Center(child: CircularProgressIndicator()),
    );
  }
}
