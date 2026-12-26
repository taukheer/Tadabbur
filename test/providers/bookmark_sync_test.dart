// firebase_core_platform_interface is a transitive dep pulled in only for
// its test harness — same exemption widget_test.dart takes.
// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tadabbur/core/models/bookmark.dart';
import 'package:tadabbur/core/providers/app_providers.dart';
import 'package:tadabbur/core/services/firestore_service.dart';
import 'package:tadabbur/core/services/local_storage_service.dart';
import 'package:tadabbur/core/services/quran_api_service.dart';
import 'package:tadabbur/core/services/user_api_service.dart';

/// Records the QF calls a [BookmarkNotifier] makes. Declaring
/// `noSuchMethod` lets Dart forward the rest of the (large) service
/// surface, so only the bookmark endpoints need stubbing.
class _FakeUserApi implements UserApiService {
  /// Bookmarks the server believes it holds, in QF's wire shape.
  List<Map<String, dynamic>> remote;

  /// Id returned by the next POST; null models a response with no id.
  String? nextId;

  final List<String> added = [];
  final List<String> deleted = [];
  final List<String> deletedFromFavorites = [];

  _FakeUserApi({this.remote = const [], this.nextId});

  @override
  Future<String?> addBookmark(String verseKey) async {
    added.add(verseKey);
    return nextId;
  }

  @override
  Future<List<Map<String, dynamic>>> getBookmarks() async {
    return remote;
  }

  @override
  Future<void> removeBookmark(String bookmarkId,
      {bool inFavorites = false}) async {
    deleted.add(bookmarkId);
    if (inFavorites) deletedFromFavorites.add(bookmarkId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFirestore implements FirestoreService {
  @override
  Future<void> saveBookmark(Bookmark bookmark,
          {LocalStorageService? storage}) async {}

  @override
  Future<void> removeBookmark(String verseKey,
          {LocalStorageService? storage}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeQuranApi implements QuranApiService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// `LocalStorageService.init` preloads OAuth tokens from
/// flutter_secure_storage, which has no implementation in a unit-test
/// host. Stub the channel so `init()` completes.
void _stubSecureStorage() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
    const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
    (call) async => call.method == 'readAll' ? <String, String>{} : null,
  );
}

Future<LocalStorageService> _storage() async {
  SharedPreferences.setMockInitialValues({});
  final storage = LocalStorageService();
  await storage.init();
  return storage;
}

/// QF's bookmark wire shape: `key` is the surah, `verseNumber` the ayah.
Map<String, dynamic> _remoteBookmark(
  String id,
  String verseKey, {
  bool inFavorites = false,
}) {
  final parts = verseKey.split(':');
  return {
    'id': id,
    'key': int.parse(parts[0]),
    'verseNumber': int.parse(parts[1]),
    'type': 'ayah',
    'isInDefaultCollection': inFavorites,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // add/remove log analytics events, which touch FirebaseAnalytics.instance.
  setupFirebaseCoreMocks();

  setUpAll(() async {
    _stubSecureStorage();
    await Firebase.initializeApp();
  });

  group('BookmarkNotifier QF id round-trip', () {
    test('add persists the id QF returns', () async {
      final userApi = _FakeUserApi(nextId: 'cmy3vx');
      final notifier = BookmarkNotifier(
        await _storage(),
        userApi,
        _FakeFirestore(),
        _FakeQuranApi(),
      );

      await notifier.add(
        verseKey: '2:255',
        arabicText: 'a',
        translationText: 't',
      );
      await pumpEventQueue();

      expect(userApi.added, ['2:255']);
      expect(notifier.state.single.qfBookmarkId, 'cmy3vx',
          reason: 'without the id, remove() can never issue the DELETE');
    });

    test('remove deletes server-side using the stored id', () async {
      final userApi = _FakeUserApi(nextId: 'cm7');
      final notifier = BookmarkNotifier(
        await _storage(),
        userApi,
        _FakeFirestore(),
        _FakeQuranApi(),
      );

      await notifier.add(verseKey: '1:1', arabicText: 'a', translationText: 't');
      await pumpEventQueue();
      await notifier.remove('1:1');
      await pumpEventQueue();

      expect(notifier.state, isEmpty);
      expect(userApi.deleted, ['cm7'],
          reason: 'the lookup found nothing, so the stored id is used');
    });

    test('remove resolves a missing id rather than skipping the DELETE',
        () async {
      // Models a bookmark saved before the id was persisted: present
      // locally with no qfBookmarkId, but live on the server.
      final userApi = _FakeUserApi(remote: [_remoteBookmark('cm99', '18:10')]);
      final storage = await _storage();
      await storage.saveBookmarks([
        Bookmark(
          verseKey: '18:10',
          arabicText: 'a',
          translationText: 't',
          bookmarkedAt: DateTime(2026, 7, 1),
        ),
      ]);
      final notifier = BookmarkNotifier(
        storage,
        userApi,
        _FakeFirestore(),
        _FakeQuranApi(),
      );
      expect(notifier.state.single.qfBookmarkId, isNull);

      await notifier.remove('18:10');
      await pumpEventQueue();

      expect(userApi.deleted, ['cm99'],
          reason: 'a skipped DELETE lets hydrateFromQF resurrect the bookmark');
    });

    test('remove tolerates a verse the server does not know about', () async {
      final userApi = _FakeUserApi(remote: [_remoteBookmark('cm99', '18:10')]);
      final storage = await _storage();
      await storage.saveBookmarks([
        Bookmark(
          verseKey: '3:5',
          arabicText: 'a',
          translationText: 't',
          bookmarkedAt: DateTime(2026, 7, 1),
        ),
      ]);
      final notifier = BookmarkNotifier(
        storage,
        userApi,
        _FakeFirestore(),
        _FakeQuranApi(),
      );

      await notifier.remove('3:5');
      await pumpEventQueue();

      expect(notifier.state, isEmpty);
      expect(userApi.deleted, isEmpty);
    });

    test('a null id from QF leaves the bookmark usable locally', () async {
      final userApi = _FakeUserApi(nextId: null);
      final notifier = BookmarkNotifier(
        await _storage(),
        userApi,
        _FakeFirestore(),
        _FakeQuranApi(),
      );

      await notifier.add(verseKey: '5:5', arabicText: 'a', translationText: 't');
      await pumpEventQueue();

      expect(notifier.state.single.qfBookmarkId, isNull);
      expect(notifier.isBookmarked('5:5'), isTrue);
    });

    test('a removed bookmark stays removed when the server still has it',
        () async {
      final userApi = _FakeUserApi(
        remote: [_remoteBookmark('cm1', '36:72', inFavorites: true)],
        nextId: 'cm1',
      );
      final storage = await _storage();
      final notifier = BookmarkNotifier(
          storage, userApi, _FakeFirestore(), _FakeQuranApi());
      await notifier.add(verseKey: '36:72', arabicText: 'a', translationText: 't');
      await pumpEventQueue();

      await notifier.remove('36:72');
      await pumpEventQueue();
      await notifier.hydrateFromQF();

      expect(notifier.state, isEmpty);
      expect(userApi.deletedFromFavorites, ['cm1']);

      // Adding it again lifts the block, even if QF reuses the id.
      await notifier.add(verseKey: '36:72', arabicText: 'a', translationText: 't');
      await pumpEventQueue();
      expect(storage.removedQfBookmarkIds, isEmpty);
      expect(notifier.isBookmarked('36:72'), isTrue);
    });

    test('a verse bookmarked again on quran.com syncs back', () async {
      final userApi = _FakeUserApi(nextId: 'old');
      final notifier = BookmarkNotifier(
          await _storage(), userApi, _FakeFirestore(), _FakeQuranApi());
      await notifier.add(verseKey: '2:2', arabicText: 'a', translationText: 't');
      await pumpEventQueue();
      await notifier.remove('2:2');
      await pumpEventQueue();

      userApi.remote = [_remoteBookmark('new', '2:2')];
      await notifier.hydrateFromQF();
      expect(notifier.state.single.qfBookmarkId, 'new');
    });

    test('hydrate fills in ids missing from existing bookmarks', () async {
      final userApi = _FakeUserApi(remote: [_remoteBookmark('cm5', '1:5')]);
      final storage = await _storage();
      await storage.saveBookmarks([
        Bookmark(
          verseKey: '1:5',
          arabicText: 'a',
          translationText: 't',
          bookmarkedAt: DateTime(2026, 7, 1),
        ),
      ]);
      final notifier = BookmarkNotifier(
          storage, userApi, _FakeFirestore(), _FakeQuranApi());
      await notifier.hydrateFromQF();
      expect(storage.getBookmarks().single.qfBookmarkId, 'cm5');
    });

    test('removing while the add is still in flight deletes it on QF',
        () async {
      final userApi = _FakeUserApi(nextId: 'cm8');
      final notifier = BookmarkNotifier(
          await _storage(), userApi, _FakeFirestore(), _FakeQuranApi());
      final adding =
          notifier.add(verseKey: '4:4', arabicText: 'a', translationText: 't');
      final removing = notifier.remove('4:4');
      await Future.wait([adding, removing]);
      await pumpEventQueue();
      expect(notifier.state, isEmpty);
      expect(userApi.deleted, contains('cm8'));
    });
  });

  test('numeric ids saved by older versions still load', () {
    final b = Bookmark.fromJson({
      'verse_key': '1:1',
      'arabic_text': 'a',
      'translation_text': 't',
      'bookmarked_at': '2026-07-01T00:00:00.000',
      'qf_bookmark_id': 42,
    });
    expect(b.qfBookmarkId, '42');
  });

  group('UserApiService bookmark requests', () {
    Future<(UserApiService, _FakeHttp)> service() async {
      final storage = await _storage();
      await storage.setAuthType(AuthType.quranFoundation);
      await storage.setAuthToken('test');
      final http = _FakeHttp();
      return (UserApiService(storage, httpClientAdapter: http), http);
    }

    test('reads the string id from a POST response', () async {
      final (api, _) = await service();
      expect(await api.addBookmark('1:5'), 'cmy3vx');
    });

    test('walks every page', () async {
      final (api, _) = await service();
      final all = await api.getBookmarks();
      expect(all.map((b) => b['id']), ['p1', 'p2']);
    });

    test('detaches from Favorites before deleting', () async {
      final (api, http) = await service();
      await api.removeBookmark('cm1', inFavorites: true);
      await api.removeBookmark('cm2');
      expect(http.calls, [
        'DELETE /auth/v1/collections/__default__/bookmarks/cm1',
        'DELETE /auth/v1/bookmarks/cm1',
        'DELETE /auth/v1/bookmarks/cm2',
      ]);
    });
  });
}

/// Answers with the response shapes in QF's API reference.
class _FakeHttp implements HttpClientAdapter {
  final List<String> calls = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls.add('${options.method} ${options.uri.path}');
    final second = options.uri.queryParameters['after'] == 'c1';
    final Object body = switch (options.method) {
      'POST' => {
          'success': true,
          'data': {'id': 'cmy3vx', 'key': 1, 'verseNumber': 5},
        },
      'GET' => {
          'success': true,
          'data': [
            {'id': second ? 'p2' : 'p1', 'key': 1, 'verseNumber': 1},
          ],
          'pagination': {
            'endCursor': second ? 'c2' : 'c1',
            'hasNextPage': !second,
          },
        },
      _ => {'success': true},
    };
    return ResponseBody.fromString(jsonEncode(body), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}
