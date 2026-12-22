import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pawress/core/api.dart';
import 'package:pawress/core/app_state.dart';
import 'package:pawress/core/config.dart';
import 'package:pawress/core/creators.dart';
import 'package:pawress/core/disk_cache.dart';
import 'package:pawress/core/feeds.dart';
import 'package:pawress/core/for_you.dart';
import 'package:pawress/core/models.dart';
import 'package:pawress/core/store.dart';
import 'package:pawress/ui/app_scope.dart';
import 'package:pawress/ui/image_cache.dart';
import 'package:pawress/ui/widgets.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

Post _post(String id, {String user = '7', DateTime? published}) => Post(
  id: id,
  user: user,
  service: 'patreon',
  title: 'Post $id',
  published: published,
);

Follow _follow(String id) => Follow(
  creator: Creator(id: id, service: 'patreon', name: 'Artist $id'),
  followedAt: DateTime.utc(2026),
);

List<String> _ids(Feed feed) => [for (final post in feed.posts) post.id];

/// Answers each fetch when the test says so.
class _ManualFeed extends Feed {
  final fetches = <Completer<List<Post>>>[];

  @override
  Future<List<Post>> fetchNext() {
    fetches.add(Completer());
    return fetches.last.future;
  }

  Future<void> answer(List<Post> posts) async {
    fetches.last.complete(posts);
    await pumpEventQueue();
  }

  Future<void> fail() async {
    fetches.last.completeError(const ApiException('offline'));
    await pumpEventQueue();
  }
}

void main() {
  group('Feed refresh', () {
    late _ManualFeed feed;
    late List<List<String>> saved;

    setUp(() {
      saved = [];
      feed = _ManualFeed()
        ..onRefreshed = (posts) =>
            saved.add([for (final post in posts) post.id]);
    });

    test('keeps the posts until the new ones arrive', () async {
      feed.seed([_post('old')]);
      expect(feed.stale, isTrue);
      unawaited(feed.refresh(keep: true));
      expect(_ids(feed), ['old']);
      await feed.answer([_post('new')]);
      expect(_ids(feed), ['new']);
      expect(feed.stale, isFalse);
      unawaited(feed.loadMore());
      await feed.answer([_post('next')]);
      expect(_ids(feed), ['new', 'next']);
      expect(saved, [
        ['new'],
      ]);
    });

    test('without keep clears them at once', () async {
      feed.seed([_post('old')]);
      unawaited(feed.refresh());
      expect(feed.posts, isEmpty);
      await feed.answer([_post('new')]);
      expect(_ids(feed), ['new']);
    });

    test('waits while the posts are being read', () async {
      feed
        ..seed([_post('old')])
        ..reading = true;
      unawaited(feed.refresh(keep: true));
      await feed.answer([_post('new')]);
      expect(_ids(feed), ['old']);
      expect(feed.hasFresh, isTrue);
      feed.showFresh();
      expect(_ids(feed), ['new']);
      expect(feed.hasFresh, isFalse);
    });

    test('that fails leaves the posts, and only a refresh goes on', () async {
      feed.seed([_post('old')]);
      unawaited(feed.refresh(keep: true));
      await feed.fail();
      expect(_ids(feed), ['old']);
      expect(feed.error, 'offline');
      await feed.loadMore();
      expect(feed.fetches, hasLength(1));
      unawaited(feed.refresh(keep: true));
      await feed.answer([_post('new')]);
      expect(_ids(feed), ['new']);
      expect(feed.error, isNull);
    });

    test('drops a page still loading without skipping the next', () async {
      final asked = <int>[];
      final pages = <Completer<List<Post>>>[];
      final feed = OffsetFeed((offset) {
        asked.add(offset);
        pages.add(Completer());
        return pages.last.future;
      });
      List<Post> page(String name) => [
        for (var i = 0; i < pageSize; i++) _post('$name$i'),
      ];
      unawaited(feed.refresh());
      unawaited(feed.refresh(keep: true));
      pages[0].complete(page('a'));
      await pumpEventQueue();
      expect(feed.posts, isEmpty);
      pages[1].complete(page('b'));
      await pumpEventQueue();
      unawaited(feed.loadMore());
      expect(asked, [0, 0, 50]);
      expect(feed.posts.first.id, 'b0');
    });
  });

  test('Following loads three artists at a time without waiting for the '
      'slowest', () async {
    final slow = Completer<void>();
    final asked = <String>[];
    var running = 0;
    var most = 0;
    final client = MockClient((request) async {
      final user = request.url.pathSegments.last;
      asked.add(user);
      running++;
      if (running > most) most = running;
      if (user == '0') {
        await slow.future;
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      running--;
      return http.Response(
        jsonEncode([
          {
            'id': 'p$user',
            'user': user,
            'service': 'patreon',
            'published': '2026-01-0${int.parse(user) + 1}T00:00:00',
          },
        ]),
        200,
      );
    });
    final feed = FollowingFeed(ArchiveApi(client: client), () {
      return [for (var i = 0; i < 8; i++) _follow('$i')];
    });
    final loading = feed.refresh();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(asked, hasLength(8));
    slow.complete();
    await loading;
    expect(most, 3);
    expect(_ids(feed), [for (var i = 7; i >= 0; i--) 'p$i']);
  });

  group('For You', () {
    ForYouFeed feed({
      required Future<List<Post>> Function(int) recent,
      required Future<List<Post>> Function(Creator) creatorPosts,
    }) => ForYouFeed.custom(
      recent: recent,
      creatorPosts: creatorPosts,
      signals: () => (
        follows: [_follow('1')],
        likes: const [],
        favorites: const [],
        dislikes: const [],
        blocklist: Blocklist(),
        followingShare: .65,
      ),
    );

    test('asks for recent posts alongside the artists', () async {
      final artists = Completer<List<Post>>();
      final asked = <int>[];
      final forYou = feed(
        recent: (offset) async {
          asked.add(offset);
          return [_post('r', user: '9')];
        },
        creatorPosts: (_) => artists.future,
      );
      final loading = forYou.refresh();
      await pumpEventQueue();
      expect(asked, [0]);
      artists.complete([_post('a', user: '1')]);
      await loading;
      expect(_ids(forYou).toSet(), {'a', 'r'});
      expect(asked, [0]);
    });

    test('goes on with the artists when recent posts fail', () async {
      final forYou = feed(
        recent: (_) async => throw const ApiException('down'),
        creatorPosts: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return [_post('a', user: '1')];
        },
      );
      await forYou.refresh();
      expect(_ids(forYou), ['a']);
      expect(forYou.error, isNull);
    });
  });

  test("Popular's week uses the dates the day page linked", () async {
    final asked = <String>[];
    final client = MockClient((request) async {
      asked.add(request.url.query);
      return http.Response(
        jsonEncode({
          'info': {
            'navigation_dates': {
              'week': ['2026-12-07', '2026-12-21', '2026-12-14'],
            },
          },
          'posts': [
            {'id': '1', 'user': '2', 'service': 'fansly'},
          ],
        }),
        200,
      );
    });
    final feed = PopularFeed(
      ArchiveApi(client: client)..enabled = {Provider.coomer},
    );
    await feed.refresh();
    feed.period = PopularPeriod.week;
    await feed.refresh();
    expect(asked, ['', 'date=2026-12-14&period=week']);
  });

  group('ArchiveApi', () {
    test('tries a GET again once when the connection drops', () async {
      var calls = 0;
      final api = ArchiveApi(
        client: MockClient((_) async {
          if (++calls == 1) throw http.ClientException('closed');
          return http.Response('[]', 200);
        }),
      );
      expect(await api.recentPosts(), isEmpty);
      expect(calls, 2);
    });

    test('never repeats a change to the account', () async {
      var calls = 0;
      final api = ArchiveApi(
        client: MockClient((_) async {
          calls++;
          throw http.ClientException('closed');
        }),
      );
      await expectLater(
        api.addFavoriteCreator('patreon', '1'),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 1);
    });

    test('reads large pages in another isolate', () async {
      final api = ArchiveApi(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode([
              {'id': '1', 'user': '2', 'service': 'patreon'},
              {'id': '2', 'content': 'x' * 100000},
            ]),
            200,
          ),
        ),
      );
      final posts = await api.creatorPosts('patreon', '2');
      expect([for (final post in posts) post.id], ['1', '2']);
    });
  });

  group('Saved between launches', () {
    late Directory folder;
    late DiskCache cache;

    setUp(() async {
      folder = await Directory.systemTemp.createTemp('pawress');
      cache = DiskCache(parent: () async => folder);
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
    });

    tearDown(() => folder.delete(recursive: true));

    File file(String name) =>
        File('${folder.path}/${DiskCache.folderName}/$name.json');

    test('a feed comes back only for the same sites', () async {
      await cache.saveFeed('for-you', 'pawchive.pw', [
        _post('1', published: DateTime.utc(2026, 5)),
      ]);
      final posts = await cache.feed('for-you', 'pawchive.pw');
      expect(posts!.single.key, 'patreon/7/1');
      expect(posts.single.date, DateTime.utc(2026, 5));
      expect(await cache.feed('for-you', 'coomer.st'), isNull);
      expect(await cache.feed('following', 'pawchive.pw'), isNull);
    });

    test('a damaged file reads as nothing saved', () async {
      await cache.saveFeed('for-you', 'a', [_post('1')]);
      await file('feed-for-you').writeAsString('{"source":"a","da');
      expect(await cache.feed('for-you', 'a'), isNull);
    });

    test('names are kept, and looked up again after two weeks', () async {
      var calls = 0;
      final api = ArchiveApi(
        client: MockClient((request) async {
          calls++;
          return http.Response(
            jsonEncode({'id': '1', 'service': 'patreon', 'name': 'Ann'}),
            200,
          );
        }),
      );
      final first = CreatorDirectory(api);
      final idle = Completer<void>();
      first.onLookups = idle.complete;
      await first.lookup('patreon', '1');
      await idle.future;
      await cache.saveProfiles(first.lookups);
      final saved = (await cache.profiles())!;

      final second = CreatorDirectory(api)..restore(saved);
      expect(second.known('patreon/1')?.name, 'Ann');
      final later = CreatorDirectory(api)
        ..restore(saved, now: DateTime.now().add(const Duration(days: 15)));
      expect(later.known('patreon/1'), isNull);
      expect(calls, 1);
    });

    test('the artist list opens saved and is renewed once when old', () async {
      var calls = 0;
      AppState app() => AppState(
        store: Store(),
        cache: cache,
        api: ArchiveApi(
          client: MockClient((_) async {
            calls++;
            return http.Response(
              jsonEncode([
                for (final (id, favorited) in [('low', 1), ('high', 9)])
                  {
                    'id': id,
                    'service': 'patreon',
                    'name': 'v$calls',
                    'favorited': favorited,
                    'updated': 1797660000,
                  },
              ]),
              200,
            );
          }),
        ),
      );
      final downloaded = await app().allCreators();
      expect([for (final c in downloaded) c.id], ['high', 'low']);
      // Saved in the background; the next write waits for it.
      await cache.saveProfiles(const []);

      final fresh = await app().allCreators();
      expect([for (final c in fresh) c.id], ['high', 'low']);
      expect(fresh.first.updated, downloaded.first.updated);
      expect(calls, 1);

      final saved = file('creators-pawchive');
      final json = jsonDecode(await saved.readAsString()) as Map;
      json['at'] = DateTime.now()
          .subtract(const Duration(days: 1))
          .millisecondsSinceEpoch;
      await saved.writeAsString(jsonEncode(json));

      final state = app();
      final renewed = Completer<void>();
      final revision = state.creatorsRevision;
      state.addListener(renewed.complete);
      expect((await state.allCreators()).first.name, 'v1');
      await renewed.future;
      expect(state.creatorsRevision, revision + 1);
      expect((await state.allCreators()).first.name, 'v2');
      await pumpEventQueue();
      expect(calls, 2);
      await cache.saveProfiles(const []);
    });

    test('launch hands the home feeds their last posts once', () async {
      AppState app() => AppState(
        store: Store(),
        cache: cache,
        api: ArchiveApi(
          client: MockClient((_) async => http.Response('', 500)),
        ),
      );
      final first = app();
      await first.init();
      expect(first.takeSavedFeed(AppState.forYouFeed), isEmpty);
      await first.saveFeed(AppState.forYouFeed, [_post('1')]);
      final second = app();
      await second.init();
      expect(second.initialized, isTrue);
      expect(second.takeSavedFeed(AppState.forYouFeed).single.id, '1');
      expect(second.takeSavedFeed(AppState.forYouFeed), isEmpty);
    });
  });

  test('only small images go to the thumbnail cache', () {
    const file = MediaFile(name: 'a.png', path: '/aa/bb/a.png');
    const creator = Creator(id: '1', service: 'patreon', name: 'A');
    expect(isThumbnail(file.thumbnailUrl!), isTrue);
    expect(isThumbnail(creator.iconUrl), isTrue);
    expect(isThumbnail(creator.bannerUrl), isTrue);
    expect(isThumbnail(Service.of('patreon').iconUrl), isTrue);
    expect(isThumbnail(file.fullUrl!), isFalse);
    expect(isThumbnail('https://t1.pawchive.pw/f/abc'), isFalse);
  });

  test('previewText matches the full text up to its cut', () {
    Post post(String content) => Post(
      id: '1',
      user: '2',
      service: 'patreon',
      title: '',
      content: content,
    );
    expect(previewText(post('<p>Hi &amp; bye</p>')), 'Hi & bye');
    final long = '<p>word <b>&amp;</b></p>' * 2000;
    expect(previewText(post(long)), plainText(long).substring(0, 1000));
    // Markup with little text early on still finds the text after it.
    final late = '${'<img src="x">' * 1000}<p>the text</p>';
    expect(previewText(post(late)), 'the text');
  });

  testWidgets('A refresh while reading offers the new posts', (tester) async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    final feed = _ManualFeed()
      ..seed([for (var i = 0; i < 40; i++) _post('old$i')]);
    await tester.pumpWidget(
      AppScope(
        state: AppState(),
        child: MaterialApp(
          home: Scaffold(
            body: FeedView(
              feed: feed,
              itemBuilder: (_, post) =>
                  SizedBox(height: 100, child: Text(post.id)),
            ),
          ),
        ),
      ),
    );
    // The saved posts show at once while the refresh runs.
    expect(find.text('old0'), findsOneWidget);
    expect(feed.fetches, hasLength(1));

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -800));
    await tester.pump(const Duration(seconds: 1));
    feed.fetches.single.complete([for (var i = 0; i < 40; i++) _post('new$i')]);
    await tester.pump();
    await tester.pump();
    expect(find.text('New posts'), findsOneWidget);
    expect(find.text('old8'), findsOneWidget);

    await tester.tap(find.text('New posts'));
    await tester.pumpAndSettle();
    expect(find.text('new0'), findsOneWidget);
    expect(find.text('New posts'), findsNothing);

    unawaited(feed.refresh(keep: true));
    feed.fetches.last.completeError(const ApiException('offline'));
    await tester.pump();
    await tester.pump();
    expect(find.text('new0'), findsOneWidget);
    expect(find.text('Could not refresh. Try again'), findsOneWidget);
  });
}
