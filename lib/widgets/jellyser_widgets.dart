import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../screens/jellyser_details_screen.dart';
import '../services/jellyfin_api.dart';
import '../services/jellyser_api.dart';

String jellyserErrorText(AppLocalizations l10n, Object? error) =>
    switch (error is JellyserException ? error.error : JellyserError.other) {
      JellyserError.unreachable => l10n.jellyserErrorUnreachable,
      JellyserError.autoLoginOff => l10n.jellyserErrorAutoLoginOff,
      JellyserError.quickConnectOff => l10n.jellyserErrorQuickConnect,
      JellyserError.accessDenied => l10n.jellyserErrorAccess,
      JellyserError.notAllowed => l10n.jellyserErrorNotAllowed,
      JellyserError.quotaExceeded => l10n.jellyserErrorQuota,
      JellyserError.alreadyRequested => l10n.jellyserErrorDuplicate,
      JellyserError.other => l10n.jellyserErrorOther,
    };

/// Label, icon and color of an availability; null when there is none to show.
(String, IconData, Color)? jellyserAvailabilityStyle(
  AppLocalizations l10n,
  JellyserAvailability value,
) => switch (value) {
  JellyserAvailability.none => null,
  JellyserAvailability.requested => (
    l10n.jellyserStatusRequested,
    Icons.schedule,
    Colors.amberAccent,
  ),
  JellyserAvailability.processing => (
    l10n.jellyserStatusProcessing,
    Icons.downloading,
    Colors.lightBlueAccent,
  ),
  JellyserAvailability.partial => (
    l10n.jellyserStatusPartial,
    Icons.check_circle_outline,
    Colors.lightGreenAccent,
  ),
  JellyserAvailability.available => (
    l10n.jellyserStatusAvailable,
    Icons.check_circle,
    Colors.greenAccent,
  ),
  JellyserAvailability.blocked => (
    l10n.jellyserStatusBlocked,
    Icons.block,
    Colors.redAccent,
  ),
};

class JellyserPoster extends StatelessWidget {
  final String? url;
  final bool isMovie;

  const JellyserPoster({super.key, required this.url, required this.isMovie});

  @override
  Widget build(BuildContext context) {
    final fallback = Container(
      color: Colors.grey[900],
      child: Icon(
        isMovie ? Icons.movie_outlined : Icons.tv,
        color: Colors.white24,
      ),
    );
    final address = url;
    return address == null
        ? fallback
        : CachedNetworkImage(
            imageUrl: address,
            fit: BoxFit.cover,
            placeholder: (_, _) => Container(color: Colors.grey[900]),
            errorWidget: (_, _, _) => fallback,
          );
  }
}

/// Button on the page of a movie or series that opens it in Jellyseerr, where
/// e.g. missing seasons can be requested. Hidden without the plugin.
class JellyserButton extends StatefulWidget {
  final String baseUrl;
  final String token;
  final String userId;
  final String itemId;

  const JellyserButton({
    super.key,
    required this.baseUrl,
    required this.token,
    required this.userId,
    required this.itemId,
  });

  @override
  State<JellyserButton> createState() => _JellyserButtonState();
}

class _JellyserButtonState extends State<JellyserButton> {
  JellyserConfig? _config;
  int? _tmdbId;
  bool _isMovie = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<Map<String, dynamic>?> _item(String id) =>
      JellyfinApi().fetchItemDetails(
        baseUrl: widget.baseUrl,
        token: widget.token,
        userId: widget.userId,
        itemId: id,
      );

  Future<void> _load() async {
    final config = await JellyserApi().config(widget.baseUrl, widget.token);
    if (config == null || !config.showDetailButton) return;
    try {
      var item = await _item(widget.itemId);
      final seriesId = item?['SeriesId'];
      if (item?['Type'] == 'Episode' && seriesId is String) {
        item = await _item(seriesId);
      }
      final type = item?['Type'];
      final ids = item?['ProviderIds'];
      final tmdbId = ids is Map ? int.tryParse('${ids['Tmdb']}') : null;
      if (!mounted || tmdbId == null) return;
      if (type != 'Movie' && type != 'Series') return;
      setState(() {
        _config = config;
        _tmdbId = tmdbId;
        _isMovie = type == 'Movie';
      });
    } catch (e) {
      debugPrint('Jellyser: brak danych pozycji (${e.runtimeType}).');
    }
  }

  @override
  Widget build(BuildContext context) {
    final tmdbId = _tmdbId;
    if (tmdbId == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: OutlinedButton.icon(
        onPressed: () => Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => JellyserDetailsScreen(
              baseUrl: widget.baseUrl,
              token: widget.token,
              userId: widget.userId,
              tmdbId: tmdbId,
              isMovie: _isMovie,
            ),
          ),
        ),
        icon: const Icon(Icons.travel_explore, size: 18, color: Colors.white70),
        label: Text(
          _config!.label,
          style: const TextStyle(color: Colors.white70),
        ),
        style: OutlinedButton.styleFrom(
          visualDensity: VisualDensity.compact,
          side: const BorderSide(color: Colors.white24),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
        ),
      ),
    );
  }
}
