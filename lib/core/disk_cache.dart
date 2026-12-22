import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'models.dart';

/// What was on screen or downloaded last time, kept in Android's cache
/// folder so the next launch starts with it instead of a loading screen.
/// Losing any of it only means loading it again, so every failure reads as
/// "nothing saved".
class DiskCache {
  DiskCache({Future<Directory> Function()? parent})
    : _parent = parent ?? getTemporaryDirectory;

  final Future<Directory> Function() _parent;

  static const folderName = 'pawress_pages';

  /// Writes run one after another, so two of the same file can't mix.
  Future<void> _writes = Future.value();

  Future<File> _file(String name) async =>
      File('${(await _parent()).path}/$folderName/$name.json');

  /// The posts a feed last started with, if they came from [source].
  Future<List<Post>?> feed(String name, String source) =>
      _read('feed-$name', source, _postsFrom).then((saved) => saved?.data);

  Future<void> saveFeed(String name, String source, List<Post> posts) =>
      _write('feed-$name', source, [for (final post in posts) post.toJson()]);

  /// Artist profiles looked up for feeds, with when each was.
  Future<Map<String, (Creator, DateTime)>?> profiles() =>
      _read('profiles', '', _profilesFrom).then((saved) => saved?.data);

  Future<void> saveProfiles(Iterable<(Creator, DateTime)> profiles) =>
      _write('profiles', '', [
        for (final (creator, at) in profiles)
          [...creatorRow(creator), at.millisecondsSinceEpoch],
      ]);

  /// Every artist on one site, with when the list was downloaded.
  Future<({List<Creator> data, DateTime at})?> creators(
    String provider,
    String source,
  ) => _read('creators-$provider', source, _creatorsFrom);

  Future<void> saveCreators(
    String provider,
    String source,
    List<Creator> creators,
  ) => _write('creators-$provider', source, creators, encode: _creatorRows);

  /// Reads and parses in another isolate: the artist list is several
  /// megabytes.
  Future<({T data, DateTime at})?> _read<T>(
    String name,
    String source,
    T Function(List<dynamic>) parse,
  ) async {
    try {
      final file = await _file(name);
      if (!await file.exists()) return null;
      return await compute(_decodeFile<T>, (file.path, source, parse));
    } catch (_) {
      return null;
    }
  }

  Future<void> _write(
    String name,
    String source,
    List<Object?> data, {
    List<Object?> Function(List<Object?>)? encode,
  }) {
    final at = DateTime.now().millisecondsSinceEpoch;
    return _writes = _writes.then((_) async {
      try {
        final file = await _file(name);
        await file.parent.create(recursive: true);
        await compute(_encodeFile, (file.path, source, at, data, encode));
      } catch (e) {
        debugPrint('Could not save $name: $e');
      }
    });
  }
}

/// A creator as a short list, which is far quicker to read back than a JSON
/// object when there are 100,000 of them.
List<Object?> creatorRow(Creator creator) => [
  creator.id,
  creator.service,
  creator.name,
  creator.publicId,
  creator.indexed?.millisecondsSinceEpoch,
  creator.updated?.millisecondsSinceEpoch,
  creator.favorited,
];

Creator creatorFromRow(List<dynamic> row) => Creator(
  id: row[0] as String,
  service: row[1] as String,
  name: row[2] as String,
  publicId: row[3] as String?,
  indexed: _time(row[4] as int?),
  updated: _time(row[5] as int?),
  favorited: row[6] as int,
);

DateTime? _time(int? at) =>
    at == null ? null : DateTime.fromMillisecondsSinceEpoch(at, isUtc: true);

List<Object?> _creatorRows(List<Object?> creators) => [
  for (final creator in creators) creatorRow(creator! as Creator),
];

List<Creator> _creatorsFrom(List<dynamic> rows) => [
  for (final row in rows) creatorFromRow(row as List<dynamic>),
];

List<Post> _postsFrom(List<dynamic> items) => [
  for (final item in items) Post.fromJson(item as Map<String, dynamic>),
];

Map<String, (Creator, DateTime)> _profilesFrom(List<dynamic> rows) => {
  for (final row in rows)
    if (creatorFromRow(row as List<dynamic>) case final creator)
      creator.key: (creator, _time(row[7] as int)!),
};

({T data, DateTime at})? _decodeFile<T>(
  (String path, String source, T Function(List<dynamic>) parse) job,
) {
  final (path, source, parse) = job;
  final json = jsonDecode(File(path).readAsStringSync());
  if (json is! Map<String, dynamic> || json['source'] != source) return null;
  return (data: parse(json['data'] as List), at: _time(json['at'] as int)!);
}

/// Writes beside the old file and swaps it in, so a kill halfway leaves
/// the old one.
void _encodeFile(
  (
    String path,
    String source,
    int at,
    List<Object?> data,
    List<Object?> Function(List<Object?>)? encode,
  )
  job,
) {
  final (path, source, at, data, encode) = job;
  File('$path.new')
    ..writeAsStringSync(
      jsonEncode({
        'source': source,
        'at': at,
        'data': encode == null ? data : encode(data),
      }),
    )
    ..renameSync(path);
}
