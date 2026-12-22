import 'dart:async';
import 'dart:collection';

import 'api.dart';
import 'models.dart';

/// Creator profiles by key. Posts only carry the creator's id, so feeds look
/// names up here. Lookups run a few at a time to stay under Pawchive's rate
/// limits, and are kept between launches so names show at once.
class CreatorDirectory {
  CreatorDirectory(this._api);

  final ArchiveApi _api;
  final _known = <String, Creator>{};
  final _pending = <String, Completer<Creator?>>{};
  final _queue = Queue<(String service, String id)>();
  int _running = 0;

  /// Looked-up profiles and when, oldest first; follows aren't in here.
  final _lookups = <String, (Creator, DateTime)>{};

  /// Called when the queue empties after new lookups, to save [lookups].
  void Function()? onLookups;
  bool _changed = false;

  static const _parallel = 3;

  /// The newest lookups kept, and how long before one is made again in case
  /// the artist changed their name.
  static const _maxLookups = 2000;
  static const _maxAge = Duration(days: 14);

  Iterable<(Creator, DateTime)> get lookups => _lookups.values;

  /// Brings back the last session's [lookups].
  void restore(Map<String, (Creator, DateTime)> saved, {DateTime? now}) {
    final oldest = (now ?? DateTime.now()).subtract(_maxAge);
    for (final MapEntry(:key, :value) in saved.entries) {
      if (value.$2.isBefore(oldest)) continue;
      _lookups.putIfAbsent(key, () => value);
      _known.putIfAbsent(key, () => value.$1);
    }
  }

  Creator? known(String key) => _known[key];

  /// Adds profiles already in hand, such as follows.
  void remember(Iterable<Creator> creators) {
    for (final creator in creators) {
      _known[creator.key] = creator;
    }
  }

  /// The profile, or null when it could not be loaded.
  Future<Creator?> lookup(String service, String id) {
    final key = '$service/$id';
    final hit = _known[key];
    if (hit != null) return Future.value(hit);
    final pending = _pending[key];
    if (pending != null) return pending.future;
    final completer = _pending[key] = Completer<Creator?>();
    _queue.add((service, id));
    _pump();
    return completer.future;
  }

  void _pump() {
    while (_running < _parallel && _queue.isNotEmpty) {
      final (service, id) = _queue.removeFirst();
      _running++;
      unawaited(_load(service, id));
    }
  }

  Future<void> _load(String service, String id) async {
    final key = '$service/$id';
    Creator? creator;
    try {
      creator = await _api.creator(service, id);
      _known[key] = creator;
      _lookups[key] = (creator, DateTime.now());
      _changed = true;
      if (_lookups.length > _maxLookups) _lookups.remove(_lookups.keys.first);
    } on ApiException {
      creator = null;
    } finally {
      _running--;
      _pending.remove(key)?.complete(creator);
      _pump();
      if (_running == 0 && _changed) {
        _changed = false;
        onLookups?.call();
      }
    }
  }
}
