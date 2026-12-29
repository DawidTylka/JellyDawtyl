import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../services/jellyser_api.dart';
import '../widgets/jellyser_widgets.dart';
import '../widgets/media_grid_card.dart';
import '../widgets/message_view.dart';
import '../widgets/responsive_grid_layout.dart';
import 'jellyser_details_screen.dart';

/// Jellyseerr inside the app: finding movies and series to request, and the
/// user's own requests.
class JellyserScreen extends StatelessWidget {
  final String baseUrl;
  final String token;
  final String userId;
  final JellyserConfig config;
  final String initialQuery;

  const JellyserScreen({
    super.key,
    required this.baseUrl,
    required this.token,
    required this.userId,
    required this.config,
    this.initialQuery = '',
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    void open(int tmdbId, bool isMovie) => Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => JellyserDetailsScreen(
          baseUrl: baseUrl,
          token: token,
          userId: userId,
          tmdbId: tmdbId,
          isMovie: isMovie,
        ),
      ),
    );
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(config.label),
          bottom: TabBar(
            tabs: [
              Tab(text: l10n.jellyserDiscover),
              Tab(text: l10n.jellyserMyRequests),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _DiscoverTab(
              baseUrl: baseUrl,
              token: token,
              initialQuery: initialQuery,
              onOpen: open,
            ),
            _RequestsTab(baseUrl: baseUrl, token: token, onOpen: open),
          ],
        ),
      ),
    );
  }
}

typedef _Open = void Function(int tmdbId, bool isMovie);

/// Loads the next page when the list is scrolled near its end.
class _LoadMore extends StatelessWidget {
  final VoidCallback onMore;
  final Widget child;

  const _LoadMore({required this.onMore, required this.child});

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.metrics.axis == Axis.vertical && n.metrics.extentAfter < 600) {
            onMore();
          }
          return false;
        },
        child: child,
      );
}

class _DiscoverTab extends StatefulWidget {
  final String baseUrl;
  final String token;
  final String initialQuery;
  final _Open onOpen;

  const _DiscoverTab({
    required this.baseUrl,
    required this.token,
    required this.initialQuery,
    required this.onOpen,
  });

  @override
  State<_DiscoverTab> createState() => _DiscoverTabState();
}

class _DiscoverTabState extends State<_DiscoverTab>
    with AutomaticKeepAliveClientMixin {
  final _api = JellyserApi();
  late final _controller = TextEditingController(text: widget.initialQuery);
  Timer? _debounce;
  List<JellyserItem> _items = [];
  int _page = 0;
  bool _hasMore = true;
  bool _loading = false;
  Object? _error;
  int _generation = 0;
  bool _started = false;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _api.changes.addListener(_reload);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _loadMore();
  }

  @override
  void dispose() {
    _api.changes.removeListener(_reload);
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  /// Starts again from the first page, keeping the old results until then.
  Future<void> _reload() {
    _generation++;
    _page = 0;
    _hasMore = true;
    _loading = false;
    return _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || !_hasMore || !mounted) return;
    final generation = _generation;
    final query = _controller.text.trim();
    final page = _page + 1;
    final language = Localizations.localeOf(context).languageCode;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = query.isEmpty
          ? await _api.trending(
              widget.baseUrl,
              widget.token,
              page: page,
              language: language,
            )
          : await _api.search(
              widget.baseUrl,
              widget.token,
              query,
              page: page,
              language: language,
            );
      // Ignore answers to a query the user has already changed.
      if (!mounted || generation != _generation) return;
      setState(() {
        // Lists shift between pages, so an item may come twice.
        final seen = <(bool, int)>{};
        _items = [
          if (page > 1) ..._items,
          ...result.items,
        ].where((i) => seen.add((i.isMovie, i.tmdbId))).toList();
        _page = page;
        _hasMore = result.hasMore;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _error = e;
        _loading = false;
        if (page == 1) _items = [];
        // Do not repeat a failing request on every scroll.
        _hasMore = false;
      });
    }
  }

  void _onChanged(String _) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), _reload);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = AppLocalizations.of(context)!;
    final Widget body;
    if (_items.isNotEmpty) {
      body = _LoadMore(
        onMore: _loadMore,
        child: ResponsiveGridLayout(
          itemCount: _items.length,
          itemBuilder: (context, index) {
            final item = _items[index];
            final status = jellyserAvailabilityStyle(l10n, item.availability);
            return MediaGridCard(
              title: item.title,
              subtitle: [
                if (item.year != null) '${item.year}',
                if (status != null) status.$1,
              ].join(' · '),
              image: JellyserPoster(url: item.posterUrl, isMovie: item.isMovie),
              badgeIcon:
                  status?.$2 ?? (item.isMovie ? Icons.local_movies : Icons.tv),
              onTap: () => widget.onOpen(item.tmdbId, item.isMovie),
            );
          },
        ),
      );
    } else if (_error != null) {
      body = MessageView(
        icon: Icons.cloud_off,
        title: jellyserErrorText(l10n, _error),
        actionLabel: l10n.retry,
        onAction: _reload,
      );
    } else if (_loading) {
      body = const Center(child: CircularProgressIndicator());
    } else {
      body = MessageView(
        icon: Icons.search_off,
        title: l10n.noSearchResults(_controller.text.trim()),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: TextField(
            controller: _controller,
            textInputAction: TextInputAction.search,
            onChanged: _onChanged,
            decoration: InputDecoration(
              hintText: l10n.jellyserSearchHint,
              prefixIcon: const Icon(Icons.search),
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: _controller.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _controller.clear();
                        _onChanged('');
                      },
                    ),
            ),
          ),
        ),
        SizedBox(
          height: 2,
          child: _loading && _items.isNotEmpty
              ? const LinearProgressIndicator(minHeight: 2)
              : null,
        ),
        Expanded(child: body),
      ],
    );
  }
}

class _RequestsTab extends StatefulWidget {
  final String baseUrl;
  final String token;
  final _Open onOpen;

  const _RequestsTab({
    required this.baseUrl,
    required this.token,
    required this.onOpen,
  });

  @override
  State<_RequestsTab> createState() => _RequestsTabState();
}

class _RequestsTabState extends State<_RequestsTab>
    with AutomaticKeepAliveClientMixin {
  final _api = JellyserApi();
  List<JellyserRequest>? _requests;
  bool _hasMore = false;
  bool _loadingMore = false;
  Object? _error;
  int _generation = 0;

  /// Requests have no titles, so each visible row asks for its own.
  final Map<(bool, int), Future<JellyserDetails?>> _details = {};

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _api.changes.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    _api.changes.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    try {
      final page = await _api.myRequests(widget.baseUrl, widget.token);
      if (!mounted || generation != _generation) return;
      setState(() {
        _requests = page.items;
        _hasMore = page.hasMore;
        _loadingMore = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _error = e;
        _requests = null;
      });
    }
  }

  Future<void> _loadMore() async {
    final current = _requests;
    if (current == null || !_hasMore || _loadingMore) return;
    final generation = _generation;
    _loadingMore = true;
    try {
      final page = await _api.myRequests(
        widget.baseUrl,
        widget.token,
        skip: current.length,
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _requests = [...current, ...page.items];
        _hasMore = page.hasMore;
        _loadingMore = false;
      });
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _hasMore = false;
        _loadingMore = false;
      });
    }
  }

  Future<JellyserDetails?> _detailsOf(JellyserRequest request) {
    final language = Localizations.localeOf(context).languageCode;
    return _details[(request.isMovie, request.tmdbId)] ??= () async {
      try {
        return await _api.details(
          widget.baseUrl,
          widget.token,
          tmdbId: request.tmdbId,
          isMovie: request.isMovie,
          language: language,
        );
      } catch (_) {
        return null;
      }
    }();
  }

  Future<void> _cancel(JellyserRequest request, String title) async {
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(l10n.jellyserCancelQuestion(title)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.close),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.jellyserCancelRequest),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _api.cancelRequest(widget.baseUrl, widget.token, request.id);
      messenger.showSnackBar(
        SnackBar(content: Text(l10n.jellyserCancelled(title))),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text(jellyserErrorText(l10n, e))),
      );
      if (mounted) _load();
    }
  }

  (String, Color) _status(AppLocalizations l10n, JellyserRequest request) {
    switch (request.status) {
      case JellyserRequestStatus.pending:
        return (l10n.jellyserStatusPending, Colors.amberAccent);
      case JellyserRequestStatus.declined:
        return (l10n.jellyserStatusDeclined, Colors.redAccent);
      case JellyserRequestStatus.failed:
        return (l10n.jellyserStatusFailed, Colors.redAccent);
      case JellyserRequestStatus.completed:
        return (l10n.jellyserStatusAvailable, Colors.greenAccent);
      case JellyserRequestStatus.approved:
        final media = jellyserAvailabilityStyle(
          l10n,
          request.mediaAvailability,
        );
        return switch (request.mediaAvailability) {
          JellyserAvailability.partial ||
          JellyserAvailability.available => (media!.$1, media.$3),
          _ => (l10n.jellyserStatusProcessing, Colors.lightBlueAccent),
        };
    }
  }

  Widget _buildRow(AppLocalizations l10n, JellyserRequest request) {
    return FutureBuilder<JellyserDetails?>(
      key: ValueKey(request.id),
      future: _detailsOf(request),
      builder: (context, snapshot) {
        final item = snapshot.data?.item;
        final title = item?.title ?? '…';
        final status = _status(l10n, request);
        return ListTile(
          onTap: () => widget.onOpen(request.tmdbId, request.isMovie),
          leading: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              width: 44,
              height: 66,
              child: JellyserPoster(
                url: item?.posterUrl,
                isMovie: request.isMovie,
              ),
            ),
          ),
          title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: status.$1,
                  style: TextStyle(color: status.$2),
                ),
                if (request.seasons.isNotEmpty)
                  TextSpan(
                    text:
                        ' · ${l10n.jellyserSeasonList(request.seasons.join(', '))}',
                  ),
              ],
            ),
          ),
          trailing: request.status == JellyserRequestStatus.pending
              ? IconButton(
                  tooltip: l10n.jellyserCancelRequest,
                  icon: const Icon(Icons.close),
                  onPressed: () => _cancel(request, title),
                )
              : null,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = AppLocalizations.of(context)!;
    final requests = _requests;
    if (_error != null) {
      return MessageView(
        icon: Icons.cloud_off,
        title: jellyserErrorText(l10n, _error),
        actionLabel: l10n.retry,
        onAction: () {
          setState(() => _error = null);
          _load();
        },
      );
    }
    if (requests == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: requests.isEmpty
          ? MessageView(icon: Icons.inbox, title: l10n.jellyserNoRequests)
          : _LoadMore(
              onMore: _loadMore,
              child: ListView.builder(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: requests.length,
                itemBuilder: (context, index) =>
                    _buildRow(l10n, requests[index]),
              ),
            ),
    );
  }
}
