import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tadabbur/core/services/auth_service.dart';
import 'package:tadabbur/core/services/firestore_service.dart';
import 'package:tadabbur/core/services/local_storage_service.dart';

class _FakeFirestore implements FirestoreService {
  @override
  String? userId = 'uid';

  @override
  void setUser(String id) => userId = id;

  @override
  void resetUser() => userId = null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = <String, String>{};

  setUp(() {
    secure.clear();
    SharedPreferences.setMockInitialValues({'has_onboarded': true});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        final args = (call.arguments as Map?) ?? const {};
        switch (call.method) {
          case 'write':
            secure[args['key'] as String] = args['value'] as String;
          case 'read':
            return secure[args['key']];
          case 'delete':
            secure.remove(args['key']);
          case 'deleteAll':
            secure.clear();
        }
        return null;
      },
    );
  });

  Future<LocalStorageService> signedInStorage() async {
    final storage = LocalStorageService();
    await storage.init();
    await storage.setAuthToken('access');
    await storage.setRefreshToken('refresh');
    await storage.setQfIdToken('id');
    return storage;
  }

  test('a failed cloud deletion throws and leaves the device alone', () async {
    final storage = await signedInStorage();
    final firestore = _FakeFirestore();
    var cleanedUp = false;
    final auth = AuthService(
      storage,
      firestore,
      ensureLinked: () async => true,
      deleteCloudAccount: () async => throw Exception('offline'),
    );

    await expectLater(
      auth.deleteAccount(beforeLocalClear: () async => cleanedUp = true),
      throwsException,
    );

    expect(cleanedUp, isFalse);
    expect(storage.hasOnboarded, isTrue);
    expect(storage.authToken, 'access');
    expect(secure, hasLength(3));
    expect(firestore.userId, 'uid', reason: 'sync has to keep working');
  });

  test('refuses to delete when linked to the wrong cloud account', () async {
    final storage = await signedInStorage();
    final firestore = _FakeFirestore();
    var called = false;
    final auth = AuthService(
      storage,
      firestore,
      ensureLinked: () async => false,
      deleteCloudAccount: () async => called = true,
    );

    await expectLater(
      auth.deleteAccount(),
      throwsA(isA<AccountNotLinkedException>()),
    );

    expect(called, isFalse);
    expect(storage.authToken, 'access');
    expect(firestore.userId, 'uid');
  });

  test('a successful deletion clears data and sign-in tokens', () async {
    final storage = await signedInStorage();
    final firestore = _FakeFirestore();
    String? syncUserDuringDelete = 'unset';
    final auth = AuthService(
      storage,
      firestore,
      ensureLinked: () async => true,
      deleteCloudAccount: () async => syncUserDuringDelete = firestore.userId,
    );

    await auth.deleteAccount(
      beforeLocalClear: () async => throw Exception('must not block'),
    );

    expect(syncUserDuringDelete, isNull, reason: 'no writes mid-deletion');
    expect(storage.hasOnboarded, isFalse);
    expect(storage.authToken, isNull);
    expect(storage.refreshToken, isNull);
    expect(secure, isEmpty);
    expect(firestore.userId, isNull);
  });
}
