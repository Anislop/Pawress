import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'config.dart';
import 'models.dart';

/// A list of posts loaded a page at a time. A refresh can keep the posts
/// already shown until the new ones arrive, and [seed] starts a feed with
/// the last session's, so there is something to read while it loads.
abstract class Feed extends ChangeNotifier {
  final List<Post> posts = [];
  bool loading = false;

  /// No more pages.
  bool done = false;
  String? error;

  final _keys = <String>{};
  int _generation = 0;
  bool _stale = false;
  List<Post>? _fresh;

  /// Whether the user has scrolled into the posts, set by the list showing
  /// them. A refresh then waits as [hasFresh] rather than moving what is
  /// being read.
  bool reading = false;

  /// Called with the first page of every refresh, to save it.
  void Function(List<Post> posts)? onRefreshed;

  /// The posts shown are from before a refresh that hasn't finished (or
  /// failed), or from the last session.
  bool get stale => _stale;

  /// A refresh finished while the user was [reading]; [showFresh] shows it.
  bool get hasFresh => _fresh != null;

  /// Identifies the refresh in progress. A [fetchNext] that awaits checks
  /// it before touching paging state a later [reset] may have cleared.
  @protected
  int get generation => _generation;

  /// Fetches the next batch, or nothing when there is none.
  @protected
  Future<List<Post>> fetchNext();

  /// Clears paging state before a refresh.
  @protected
  void reset() {}

  /// Starts with [saved] posts, [stale] until the first refresh.
  void seed(List<Post> saved) {
    if (posts.isNotEmpty || loading) return;
    _add(saved);
    _stale = posts.isNotEmpty;
  }

  /// Loads from the start again. With [keep], the posts shown stay until
  /// the new ones are here; leave it off when they no longer belong, such as
  /// after switching to another range.
  Future<void> refresh({bool keep = false}) async {
    _generation++;
    if (!keep) _clear();
    _stale = posts.isNotEmpty;
    _fresh = null;
    done = false;
    error = null;
    loading = false;
    reset();
    await _load();
  }

  /// Puts the posts a refresh brought in place of the old ones.
  void showFresh() {
    final fresh = _fresh;
    if (fresh == null) return;
    _replace(fresh);
    notifyListeners();
  }

  Future<void> loadMore() async {
    if (hasFresh) return showFresh();
    // The next page follows the refreshed posts, not the old ones.
    if (loading || done || _stale) return;
    await _load();
  }

  void _clear() {
    posts.clear();
    _keys.clear();
  }

  void _add(List<Post> batch) {
    for (final post in batch) {
      if (_keys.add(post.key)) posts.add(post);
    }
  }

  void _replace(List<Post> batch) {
    _clear();
    _add(batch);
    _stale = false;
    _fresh = null;
  }

  Future<void> _load() async {
    final first = _stale || posts.isEmpty;
    final generation = _generation;
    loading = true;
    error = null;
    notifyListeners();
    try {
      final batch = await fetchNext();
      if (generation != _generation) return;
      if (batch.isEmpty) done = true;
      if (!_stale) {
        _add(batch);
      } else if (reading && batch.isNotEmpty) {
        _fresh = batch;
      } else {
        _replace(batch);
      }
      if (first) onRefreshed?.call(batch);
    } on ApiException catch (e) {
      if (generation == _generation) error = e.message;
    } catch (e) {
      // A response the models could not read; show it rather than hang.
      debugPrint('Feed failed: $e');
      if (generation == _generation) {
        error = 'The site sent something Pawress could not read.';
      }
    } finally {
      if (generation == _generation) {
        loading = false;
        notifyListeners();
      }
    }
  }
}

/// An endpoint paged by offset, such as a creator's posts or a search.
class OffsetFeed extends Feed {
  OffsetFeed(this._fetch);

  final Future<List<Post>> Function(int offset) _fetch;
  int _offset = 0;

  @override
  void reset() => _offset = 0;

  @override
  Future<List<Post>> fetchNext() async {
    final started = generation;
    final page = await _fetch(_offset);
    if (started != generation) return const [];
    _offset += pageSize;
    if (page.length < pageSize) done = true;
    return transform(page);
  }

  @protected
  List<Post> transform(List<Post> page) => page;
}

/// The site's most favorited posts over a [period]. The newest range needs
/// the start date the site links to (none for the last 24 hours), read from
/// a first page once; older and newer ranges come from each page's own
/// links, so [showRange] steps through them.
class PopularFeed extends Feed {
  PopularFeed(this._api);

  final ArchiveApi _api;
  PopularPeriod _period = PopularPeriod.day;
  Map<PopularPeriod, PopularRange>? _ranges;
  Provider? _provider;
  int _offset = 0;

  /// The range's start date, or null for the newest.
  String? date;

  /// The shown range in words and the dates of the ranges either side,
  /// once its first page has loaded.
  String? label;
  String? previousDate;
  String? nextDate;

  PopularPeriod get period => _period;

  /// Switches period at its newest range; call [refresh] after.
  set period(PopularPeriod value) {
    _period = value;
    date = null;
  }

  /// Loads the range starting on [start], or the newest with null.
  Future<void> showRange(String? start) {
    date = start;
    return refresh();
  }

  @override
  void reset() {
    _offset = 0;
    label = null;
    previousDate = null;
    nextDate = null;
  }

  @override
  Future<List<Post>> fetchNext() async {
    // Range dates belong to the site they were read from.
    if (_provider != _api.browse) {
      _provider = _api.browse;
      _ranges = null;
    }
    final started = generation;
    var start = date;
    if (start == null && period != PopularPeriod.day) {
      final ranges = _ranges ?? (await _api.popularPosts()).ranges;
      if (started != generation) return const [];
      _ranges = ranges;
      start = _ranges![period]?.current;
      if (start == null) return const [];
    }
    final page = await _api.popularPosts(
      period: period,
      date: start,
      offset: _offset,
    );
    if (started != generation) return const [];
    if (_offset == 0) {
      // The day's page links the newest week and month too.
      if (start == null) _ranges = page.ranges;
      label = page.label;
      previousDate = page.ranges[period]?.previous;
      nextDate = page.ranges[period]?.next;
    }
    _offset += pageSize;
    if (page.posts.length < pageSize) done = true;
    return page.posts;
  }
}

/// Every followed creator's posts merged newest first. Each creator is
/// paged on its own and only fetched again once its loaded posts have all
/// been placed.
class FollowingFeed extends Feed {
  FollowingFeed(this._api, this._follows);

  final ArchiveApi _api;
  final List<Follow> Function() _follows;

  /// Posts placed per [loadMore].
  static const _batch = 30;

  /// Concurrent creator requests.
  static const _parallel = 3;

  var _sources = <String, _Source>{};

  /// A new map, so a load still running keeps to its own.
  @override
  void reset() => _sources = {};

  @override
  Future<List<Post>> fetchNext() async {
    final sources = _sources;
    for (final follow in _follows()) {
      sources.putIfAbsent(follow.key, () => _Source(follow.creator));
    }
    final batch = <Post>[];
    while (batch.length < _batch) {
      await _fill(sources.values);
      final live = sources.values.where((s) => s.buffer.isNotEmpty).toList();
      if (live.isEmpty) break;
      live.sort(
        (a, b) => _time(b.buffer.first).compareTo(_time(a.buffer.first)),
      );
      batch.add(live.first.buffer.removeAt(0));
    }
    return batch;
  }

  static DateTime _time(Post post) =>
      post.date ?? DateTime.fromMillisecondsSinceEpoch(0);

  /// Loads the next page for every source that has run out, starting the
  /// next one as soon as any finishes so a slow creator holds up nobody.
  Future<void> _fill(Iterable<_Source> sources) async {
    final empty = Queue.of(sources.where((s) => s.buffer.isEmpty && !s.done));
    Future<void> work() async {
      while (empty.isNotEmpty) {
        await _loadSource(empty.removeFirst(), sources);
      }
    }

    await Future.wait([for (var i = 0; i < _parallel; i++) work()]);
  }

  Future<void> _loadSource(_Source source, Iterable<_Source> sources) async {
    final creator = source.creator;
    final List<Post> page;
    try {
      page = await _api.creatorPosts(
        creator.service,
        creator.id,
        offset: source.offset,
      );
    } on ApiException {
      // One unreachable creator should not block the rest of the feed.
      if (sources.every((s) => s == source || s.done)) rethrow;
      source.done = true;
      return;
    }
    source.offset += pageSize;
    source.buffer.addAll(page);
    if (page.length < pageSize) source.done = true;
  }
}

class _Source {
  _Source(this.creator);

  final Creator creator;
  final buffer = <Post>[];
  int offset = 0;
  bool done = false;
}
