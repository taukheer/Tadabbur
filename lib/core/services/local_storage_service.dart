import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tadabbur/core/constants/app_constants.dart';
import 'package:tadabbur/core/models/bookmark.dart';
import 'package:tadabbur/core/models/journal_entry.dart';
import 'package:tadabbur/core/models/user_profile.dart';
import 'package:tadabbur/core/models/user_progress.dart';

enum AuthType { guest, google, quranFoundation, none }

class LocalStorageService {
  static const _keyAuthType = 'auth_type';

  static const _keyProgress = 'user_progress';
  static const _keyJournal = 'journal_entries';
  static const _keyOnboarded = 'has_onboarded';
  static const _keyProfile = 'user_profile';
  static const _keyReciterId = 'preferred_reciter_id';
  static const _keyNotificationTime = 'notification_time';
  static const _keyReciterPath = 'reciter_cdn_path';
  static const _keyArabicFontSize = 'arabic_font_size';
  static const _keyTranslationId = 'translation_id';
  static const _keyUserId = 'user_id';
  static const _keyUserName = 'user_display_name';

  // Secure storage keys (encrypted on device)
  static const _secureKeyAuthToken = 'auth_token';
  static const _secureKeyRefreshToken = 'refresh_token';
  static const _secureKeyQfIdToken = 'qf_id_token';
  static const _secureKeyCodeVerifier = 'pkce_code_verifier';
  static const _secureKeyOAuthState = 'oauth_state';

  late final SharedPreferences _prefs;
  static const _secureStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  // In-memory cache for secure values (avoid async reads in sync getters)
  String? _authToken;
  String? _refreshToken;

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    // Pre-load secure values into memory
    _authToken = await _secureStorage.read(key: _secureKeyAuthToken);
    _refreshToken = await _secureStorage.read(key: _secureKeyRefreshToken);
  }

  // --- Onboarding ---

  bool get hasOnboarded => _prefs.getBool(_keyOnboarded) ?? false;

  Future<void> setOnboarded(bool value) =>
      _prefs.setBool(_keyOnboarded, value);

  // --- User Profile ---

  UserProfile? getProfile() {
    final json = _prefs.getString(_keyProfile);
    if (json == null) return null;
    return UserProfile.fromJson(jsonDecode(json));
  }

  Future<void> saveProfile(UserProfile profile) =>
      _prefs.setString(_keyProfile, jsonEncode(profile.toJson()));

  // --- Auth (encrypted via flutter_secure_storage) ---

  String? get authToken => _authToken;

  Future<void> setAuthToken(String? token) async {
    _authToken = token;
    if (token == null) {
      await _secureStorage.delete(key: _secureKeyAuthToken);
    } else {
      await _secureStorage.write(key: _secureKeyAuthToken, value: token);
    }
  }

  String? get refreshToken => _refreshToken;

  Future<void> setRefreshToken(String? token) async {
    _refreshToken = token;
    if (token == null) {
      await _secureStorage.delete(key: _secureKeyRefreshToken);
    } else {
      await _secureStorage.write(key: _secureKeyRefreshToken, value: token);
    }
  }

  /// The OIDC id_token from the last QF sign-in.
  ///
  /// Kept so [linkQfIdentity] can be retried on a later launch when the
  /// first attempt failed (offline, function cold-start timeout). It is
  /// a credential, so it lives in secure storage alongside the access
  /// and refresh tokens and is cleared on sign-out.
  Future<String?> getQfIdToken() async {
    return _secureStorage.read(key: _secureKeyQfIdToken);
  }

  Future<void> setQfIdToken(String? token) async {
    if (token == null) {
      await _secureStorage.delete(key: _secureKeyQfIdToken);
    } else {
      await _secureStorage.write(key: _secureKeyQfIdToken, value: token);
    }
  }

  /// PKCE code verifier — stored securely, used only during OAuth flow.
  Future<String?> getCodeVerifier() async {
    return _secureStorage.read(key: _secureKeyCodeVerifier);
  }

  Future<void> setCodeVerifier(String? verifier) async {
    if (verifier == null) {
      await _secureStorage.delete(key: _secureKeyCodeVerifier);
    } else {
      await _secureStorage.write(key: _secureKeyCodeVerifier, value: verifier);
    }
  }

  /// OAuth state parameter — stored securely, used for CSRF validation during OAuth flow.
  Future<String?> getOAuthState() async {
    return _secureStorage.read(key: _secureKeyOAuthState);
  }

  Future<void> setOAuthState(String? state) async {
    if (state == null) {
      await _secureStorage.delete(key: _secureKeyOAuthState);
    } else {
      await _secureStorage.write(key: _secureKeyOAuthState, value: state);
    }
  }

  String? get userId => _prefs.getString(_keyUserId);

  Future<void> setUserId(String? id) async {
    if (id == null) {
      await _prefs.remove(_keyUserId);
    } else {
      await _prefs.setString(_keyUserId, id);
    }
  }

  /// Cached display name for offline user restoration.
  String? get userName => _prefs.getString(_keyUserName);

  Future<void> setUserName(String? name) async {
    if (name == null) {
      await _prefs.remove(_keyUserName);
    } else {
      await _prefs.setString(_keyUserName, name);
    }
  }

  /// True when the user has signed in via any provider (QF, Google, Apple,
  /// or guest mode). Checking authType is more robust than checking the
  /// token, since 3rd-party auth providers may not give us a usable token.
  bool get isLoggedIn {
    final t = authType;
    return t != AuthType.none;
  }

  AuthType get authType {
    final stored = _prefs.getString(_keyAuthType);
    if (stored == null) {
      // Legacy fallback for installs that pre-date authType persistence.
      if (_authToken == null) return AuthType.none;
      if (_authToken == 'guest') return AuthType.guest;
      if (_authToken!.startsWith('google_')) return AuthType.google;
      return AuthType.quranFoundation;
    }
    try {
      return AuthType.values.byName(stored);
    } catch (_) {
      return AuthType.none;
    }
  }

  Future<void> setAuthType(AuthType type) =>
      _prefs.setString(_keyAuthType, type.name);

  bool get isGuest => authType == AuthType.guest;

  Future<void> clearAuth() async {
    await setAuthToken(null);
    await setRefreshToken(null);
    await setQfIdToken(null);
    await setCodeVerifier(null);
    await setOAuthState(null);
    await _prefs.remove(_keyUserId);
    await _prefs.remove(_keyUserName);
    await _prefs.remove(_keyAuthType);
  }

  // --- Preferences ---

  int get preferredReciterId => _prefs.getInt(_keyReciterId) ?? 7; // Mishary default

  Future<void> setPreferredReciterId(int id) =>
      _prefs.setInt(_keyReciterId, id);

  int get translationId => _prefs.getInt(_keyTranslationId) ?? 20; // Saheeh International

  Future<void> setTranslationId(int id) =>
      _prefs.setInt(_keyTranslationId, id);

  String get reciterPath => _prefs.getString(_keyReciterPath) ?? 'alafasy';

  Future<void> setReciterPath(String path) =>
      _prefs.setString(_keyReciterPath, path);

  double get arabicFontSize => _prefs.getDouble(_keyArabicFontSize) ?? 36.0;

  Future<void> setArabicFontSize(double size) =>
      _prefs.setDouble(_keyArabicFontSize, size);

  static const _keyArabicFont = 'arabic_font';
  static const _keyLanguage = 'user_language';
  static const _keyShowTransliteration = 'show_transliteration';

  static const _keyUseHijriDates = 'use_hijri_dates';

  /// When true, journal month headers render as Hijri months
  /// ("Ramadan 1447") instead of Gregorian ("March 2026"). Off by
  /// default — Gregorian is the wider-recognized default — so only
  /// users who deliberately toggle it get the Hijri variant.
  bool get useHijriDates =>
      _prefs.getBool(_keyUseHijriDates) ?? false;

  Future<void> setUseHijriDates(bool value) =>
      _prefs.setBool(_keyUseHijriDates, value);

  static const _keyThemeMode = AppConstants.prefKeyThemeMode;

  /// Appearance preference: 'light', 'dark', or 'system'.
  ///
  /// Defaults to 'light' rather than 'system'. Tadabbur's visual
  /// identity is the warm-parchment light design; users on a phone
  /// with dark mode (or *scheduled* dark mode, which many have on
  /// without realising) were being dropped into the dark theme with
  /// no way out, and reported the app as unreadable. Following the
  /// system is now an explicit opt-in via Settings → Appearance.
  String get themeMode => _prefs.getString(_keyThemeMode) ?? 'light';

  Future<void> setThemeMode(String mode) =>
      _prefs.setString(_keyThemeMode, mode);

  static const _keyDailyPortion = 'daily_portion';

  /// How much of the Quran forms one day's reading — see
  /// [DailyPortion]. Defaults to a single ayah: that is the app's
  /// thesis, and existing users must not silently find themselves on
  /// a page-a-day schedule after an update.
  String get dailyPortion => _prefs.getString(_keyDailyPortion) ?? 'ayah';

  Future<void> setDailyPortion(String id) =>
      _prefs.setString(_keyDailyPortion, id);

  static const _keyTextScale = 'ui_text_scale';

  /// App-wide text size multiplier, 1.0 = the designed size.
  ///
  /// The Arabic verse already had its own point-size slider, but every
  /// other piece of text — translation, tafsir, journal, settings —
  /// could only be enlarged by changing the whole phone's font size,
  /// which most people never discover. This scales all of it, and
  /// multiplies on top of whatever the OS is already asking for.
  double get textScale => _prefs.getDouble(_keyTextScale) ?? 1.0;

  Future<void> setTextScale(double scale) =>
      _prefs.setDouble(_keyTextScale, scale);

  static const _keyPreferredTafsirPrefix = 'preferred_tafsir_';

  /// Returns the user's preferred tafsir slug for [lang] (e.g. 'en'),
  /// or null if they haven't picked one — in which case the
  /// first-available option for that language is used as default.
  String? getPreferredTafsirSlug(String lang) =>
      _prefs.getString('$_keyPreferredTafsirPrefix$lang');

  Future<void> setPreferredTafsirSlug(String lang, String slug) =>
      _prefs.setString('$_keyPreferredTafsirPrefix$lang', slug);

  static const _keyDeferredSignInShown = 'deferred_signin_shown';

  /// Whether the "save what you've written" prompt has been surfaced
  /// to a guest user. Used to ensure we only nudge once — if the user
  /// dismissed it the first time, that's a signal to leave them alone.
  bool get deferredSignInShown =>
      _prefs.getBool(_keyDeferredSignInShown) ?? false;

  Future<void> setDeferredSignInShown() =>
      _prefs.setBool(_keyDeferredSignInShown, true);

  static const _keyQfLinkedUid = 'qf_linked_firebase_uid';

  /// The Firebase UID that already carries the Quran.com identity.
  ///
  /// Stores the UID rather than a bare "done" flag on purpose: if the
  /// Firebase account is replaced — deleted server-side, then re-minted
  /// by `_ensureAnonymousSession` — a boolean would still read true and
  /// the fresh account would never get linked. Comparing UIDs makes the
  /// check self-correcting.
  String? get qfLinkedUid => _prefs.getString(_keyQfLinkedUid);

  Future<void> setQfLinkedUid(String? uid) async {
    if (uid == null) {
      await _prefs.remove(_keyQfLinkedUid);
    } else {
      await _prefs.setString(_keyQfLinkedUid, uid);
    }
  }

  static const _keyRateReviewDone = 'rate_review_done';
  static const _keyRatePromptSnoozedAt = 'rate_prompt_snoozed_at';
  static const _keyRatePromptAskCount = 'rate_prompt_ask_count';

  /// Whether the user has already accepted the review ask. Once true
  /// the prompt is retired permanently — asking someone to rate an app
  /// they already rated is the fastest way to make them stop trusting
  /// the prompt.
  ///
  /// Note this records that the user *accepted the ask*, not that a
  /// star actually landed on the store. Neither StoreKit nor the Play
  /// In-App Review API reports back whether a rating was submitted (by
  /// design — the flow is deliberately opaque to the app), so accepting
  /// is the only signal available. Treating it as "done" errs toward
  /// asking too little, which is the correct direction to err.
  bool get rateReviewDone => _prefs.getBool(_keyRateReviewDone) ?? false;

  Future<void> setRateReviewDone() =>
      _prefs.setBool(_keyRateReviewDone, true);

  /// When the user last tapped "Not now", and how many times they have
  /// been asked. Together these drive the snooze: a dismissal means
  /// "not yet", not "never", but a second dismissal means "never" and
  /// we stop for good.
  DateTime? get ratePromptSnoozedAt {
    final raw = _prefs.getString(_keyRatePromptSnoozedAt);
    return raw == null ? null : DateTime.tryParse(raw);
  }

  int get ratePromptAskCount => _prefs.getInt(_keyRatePromptAskCount) ?? 0;

  Future<void> snoozeRatePrompt() async {
    await _prefs.setString(
      _keyRatePromptSnoozedAt,
      DateTime.now().toIso8601String(),
    );
    await _prefs.setInt(_keyRatePromptAskCount, ratePromptAskCount + 1);
  }

  static const _keyQfProfile = 'qf_user_profile';

  /// Cached QF profile (JSON-encoded). We persist it so the identity
  /// row can render immediately on app launch without blocking on a
  /// network round-trip; the fresh copy lands on the next successful
  /// fetch. Kept alongside the auth token but plain-text (it's
  /// display data, not a credential).
  String? get qfProfileJson => _prefs.getString(_keyQfProfile);

  Future<void> setQfProfileJson(String? encoded) async {
    if (encoded == null || encoded.isEmpty) {
      await _prefs.remove(_keyQfProfile);
    } else {
      await _prefs.setString(_keyQfProfile, encoded);
    }
  }

  String get arabicFont => _prefs.getString(_keyArabicFont) ?? 'AmiriQuran';

  Future<void> setArabicFont(String font) =>
      _prefs.setString(_keyArabicFont, font);

  String get language => _prefs.getString(_keyLanguage) ?? 'en';

  Future<void> setLanguage(String lang) =>
      _prefs.setString(_keyLanguage, lang);

  String? get notificationTime => _prefs.getString(_keyNotificationTime);

  Future<void> setNotificationTime(String time) =>
      _prefs.setString(_keyNotificationTime, time);

  bool get showTransliteration =>
      _prefs.getBool(_keyShowTransliteration) ?? false;

  Future<void> setShowTransliteration(bool value) =>
      _prefs.setBool(_keyShowTransliteration, value);

  // --- User Progress ---

  UserProgress? getProgress() {
    final json = _prefs.getString(_keyProgress);
    if (json == null) return null;
    return UserProgress.fromJson(jsonDecode(json));
  }

  Future<void> saveProgress(UserProgress progress) =>
      _prefs.setString(_keyProgress, jsonEncode(progress.toJson()));

  // --- Bookmarks ---

  static const _keyBookmarks = 'bookmarks';

  List<Bookmark> getBookmarks() {
    final json = _prefs.getString(_keyBookmarks);
    if (json == null) return [];
    final list = jsonDecode(json) as List;
    return list.map((e) => Bookmark.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<void> saveBookmarks(List<Bookmark> bookmarks) =>
      _prefs.setString(
        _keyBookmarks,
        jsonEncode(bookmarks.map((e) => e.toJson()).toList()),
      );

  static const _keyRemovedQfBookmarkIds = 'removed_qf_bookmark_ids';

  /// Quran.com ids of bookmarks the user removed in the app. Sync skips
  /// these, so a delete that is slow or fails on the server can't bring
  /// a removed bookmark back. Keyed by id, not verse, so bookmarking the
  /// verse again on quran.com (a new id) still syncs.
  Set<String> get removedQfBookmarkIds =>
      (_prefs.getStringList(_keyRemovedQfBookmarkIds) ?? const []).toSet();

  Future<void> addRemovedQfBookmarkId(String id) => _prefs.setStringList(
        _keyRemovedQfBookmarkIds,
        ({...removedQfBookmarkIds, id}).toList(),
      );

  Future<void> forgetRemovedQfBookmarkId(String id) => _prefs.setStringList(
        _keyRemovedQfBookmarkIds,
        (removedQfBookmarkIds..remove(id)).toList(),
      );

  // --- Journal Entries ---

  List<JournalEntry> getJournalEntries() {
    final json = _prefs.getString(_keyJournal);
    if (json == null) return [];
    final list = jsonDecode(json) as List;
    return list.map((e) => JournalEntry.fromJson(e)).toList();
  }

  Future<void> saveJournalEntries(List<JournalEntry> entries) =>
      _prefs.setString(
        _keyJournal,
        jsonEncode(entries.map((e) => e.toJson()).toList()),
      );

  Future<void> addJournalEntry(JournalEntry entry) async {
    final entries = getJournalEntries();
    entries.insert(0, entry);
    await saveJournalEntries(entries);
  }

  // --- Daily Ayah Offline Cache ---
  // Stores the last successfully loaded daily ayah payload so the app can
  // fall back to cached content when the QF API is unreachable.

  static const _keyCachedDailyAyah = 'cached_daily_ayah';

  Map<String, dynamic>? getCachedDailyAyah() {
    final json = _prefs.getString(_keyCachedDailyAyah);
    if (json == null) return null;
    try {
      return jsonDecode(json) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveCachedDailyAyah(Map<String, dynamic> payload) =>
      _prefs.setString(_keyCachedDailyAyah, jsonEncode(payload));

  // --- Pending Firestore Sync ---
  // Tracks IDs of local writes that haven't been confirmed to Firestore yet.
  // On startup we replay these so a crash during sync doesn't lose cloud state.

  static const _keyPendingJournalSync = 'pending_journal_sync';
  static const _keyPendingBookmarkSync = 'pending_bookmark_sync';
  static const _keyPendingBookmarkRemoval = 'pending_bookmark_removal';
  static const _keyPendingProgressSync = 'pending_progress_sync';

  List<String> getPendingJournalSyncIds() =>
      _prefs.getStringList(_keyPendingJournalSync) ?? const [];

  Future<void> addPendingJournalSyncId(String id) async {
    final list = getPendingJournalSyncIds().toList();
    if (!list.contains(id)) {
      list.add(id);
      await _prefs.setStringList(_keyPendingJournalSync, list);
    }
  }

  Future<void> removePendingJournalSyncId(String id) async {
    final list = getPendingJournalSyncIds().toList();
    if (list.remove(id)) {
      await _prefs.setStringList(_keyPendingJournalSync, list);
    }
  }

  List<String> getPendingBookmarkSyncKeys() =>
      _prefs.getStringList(_keyPendingBookmarkSync) ?? const [];

  Future<void> addPendingBookmarkSyncKey(String verseKey) async {
    final list = getPendingBookmarkSyncKeys().toList();
    if (!list.contains(verseKey)) {
      list.add(verseKey);
      await _prefs.setStringList(_keyPendingBookmarkSync, list);
    }
  }

  Future<void> removePendingBookmarkSyncKey(String verseKey) async {
    final list = getPendingBookmarkSyncKeys().toList();
    if (list.remove(verseKey)) {
      await _prefs.setStringList(_keyPendingBookmarkSync, list);
    }
  }

  List<String> getPendingBookmarkRemovalKeys() =>
      _prefs.getStringList(_keyPendingBookmarkRemoval) ?? const [];

  Future<void> addPendingBookmarkRemovalKey(String verseKey) async {
    final list = getPendingBookmarkRemovalKeys().toList();
    if (!list.contains(verseKey)) {
      list.add(verseKey);
      await _prefs.setStringList(_keyPendingBookmarkRemoval, list);
    }
  }

  Future<void> removePendingBookmarkRemovalKey(String verseKey) async {
    final list = getPendingBookmarkRemovalKeys().toList();
    if (list.remove(verseKey)) {
      await _prefs.setStringList(_keyPendingBookmarkRemoval, list);
    }
  }

  bool get hasPendingProgressSync => _prefs.getBool(_keyPendingProgressSync) ?? false;

  Future<void> setPendingProgressSync(bool pending) =>
      _prefs.setBool(_keyPendingProgressSync, pending);

  // --- Clear All ---

  /// Erases everything the app stores on this device, including the
  /// sign-in tokens held in secure storage.
  Future<void> clearAll() async {
    _authToken = null;
    _refreshToken = null;
    await _prefs.clear();
    await _secureStorage.deleteAll();
  }
}
