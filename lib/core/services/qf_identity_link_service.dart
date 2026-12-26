import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'package:tadabbur/core/services/firestore_service.dart';
import 'package:tadabbur/core/services/local_storage_service.dart';

/// Upgrades the device's anonymous Firebase session to one keyed on the
/// signed-in Quran.com identity.
///
/// The app authenticates to Firebase anonymously so Firestore rules
/// have a real `request.auth`. That works, but anonymous accounts are
/// per-install: reinstalling or resetting the session mints a brand new
/// one. Since Firebase requires emails to be unique, the user's address
/// would strand on whichever dead account claimed it first, leaving the
/// live account blank in the console and inflating the account count
/// well past the number of actual people.
///
/// Deriving the Firebase UID from the QF `sub` removes that failure
/// mode: one human maps to one account permanently, reinstalls land
/// back on it, and the email is always attached to the account the user
/// is actually using.
///
/// The `signInWithQf` Cloud Function does the work — it verifies the
/// id_token against QF's JWKS, migrates the departing anonymous
/// account's Firestore data, and returns a custom token. Migration has
/// to happen server-side because once the UID changes the client can no
/// longer read its own former document under the security rules.
///
/// Best-effort throughout: this is identity plumbing, never something
/// the user waits on, so failures log and retry on a later launch.
class QfIdentityLinkService {
  final LocalStorageService _storage;
  final FirestoreService _firestore;

  /// Gets new tokens from QF, which stores a fresh id_token.
  final Future<bool> Function() _refreshTokens;

  QfIdentityLinkService(this._storage, this._firestore, this._refreshTokens);

  /// Whether the Firebase session belongs to the signed-in user, trying
  /// to link it first if it doesn't. Always true for other sign-in types,
  /// which have no account to link to.
  Future<bool> ensureLinked() async {
    if (_storage.authType != AuthType.quranFoundation) return true;
    if (_isLinked) return true;
    await linkIfNeeded();
    return _isLinked;
  }

  bool get _isLinked {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    return uid != null &&
        (uid.startsWith('qf_') || uid == _storage.qfLinkedUid);
  }

  static const _functionName = 'signInWithQf';

  /// Guards against the double-firing OAuth callback (deep-link stream
  /// plus router rebuild) running two exchanges for one sign-in.
  Future<void>? _inFlight;

  /// Upgrade the session if it hasn't been done already. Safe to call on
  /// every boot and after every sign-in.
  Future<void> linkIfNeeded() {
    return _inFlight ??= _linkIfNeeded().whenComplete(() {
      _inFlight = null;
    });
  }

  Future<void> _linkIfNeeded() async {
    if (_storage.authType != AuthType.quranFoundation) return;

    // Anonymous sign-in has to have landed first: the function checks
    // that the caller really owns the account whose data it is asked to
    // migrate, which means we need a Firebase session to call from.
    final currentUid = FirebaseAuth.instance.currentUser?.uid;
    if (currentUid == null) {
      debugPrint('[QfLink] skipping — no Firebase user yet');
      return;
    }

    // Compare against the UID we upgraded to, not a boolean flag: an
    // account replaced since the last run needs upgrading again.
    if (_storage.qfLinkedUid == currentUid) return;

    final stored = await _storage.getQfIdToken();
    if (stored != null &&
        stored.isNotEmpty &&
        await _linkWith(stored, currentUid)) {
      return;
    }

    // id_tokens are short-lived, so the stored one is usually too old
    // when the session is replaced long after sign-in.
    await _storage.setQfIdToken(null);
    if (!await _refreshTokens()) {
      debugPrint('[QfLink] could not refresh — will retry next launch');
      return;
    }
    final fresh = await _storage.getQfIdToken();
    if (fresh == null || fresh.isEmpty) {
      debugPrint('[QfLink] refresh returned no id_token');
      return;
    }
    await _linkWith(fresh, currentUid);
  }

  /// Returns false only if the token itself was rejected, meaning a
  /// newer one is worth trying.
  Future<bool> _linkWith(String idToken, String currentUid) async {
    try {
      final callable = FirebaseFunctions.instanceFor(region: 'us-central1')
          .httpsCallable(_functionName);
      final result = await callable.call<Map<String, dynamic>>({
        'idToken': idToken,
        // The account we're leaving behind, so its journal and
        // bookmarks come with us.
        'previousUid': currentUid,
      });

      final token = result.data['token'] as String?;
      if (token == null || token.isEmpty) {
        debugPrint('[QfLink] function returned no token');
        return true;
      }

      final cred =
          await FirebaseAuth.instance.signInWithCustomToken(token);
      final newUid = cred.user?.uid;
      if (newUid == null) return true;

      // Point local state and Firestore at the new UID. The rules
      // require `request.auth.uid == docId`, so a stale userId here
      // would make every subsequent write fail silently.
      await _storage.setUserId(newUid);
      await _storage.setQfLinkedUid(newUid);
      _firestore.setUser(newUid);

      debugPrint('[QfLink] signed in '
          '(migrated=${result.data['migrated']})');
    } on FirebaseFunctionsException catch (e) {
      if (e.code == 'permission-denied' || e.code == 'invalid-argument') {
        debugPrint('[QfLink] token rejected (${e.code})');
        return false;
      }
      debugPrint('[QfLink] failed (${e.code}) — will retry next launch');
    } catch (e) {
      debugPrint('[QfLink] failed: $e — will retry next launch');
    }
    return true;
  }
}
