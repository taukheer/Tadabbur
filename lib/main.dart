import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:intl/date_symbol_data_local.dart' as date_locale;
import 'package:tadabbur/core/providers/app_providers.dart';
import 'package:tadabbur/core/router/app_router.dart';
import 'package:tadabbur/core/services/local_storage_service.dart';
import 'package:tadabbur/core/services/notification_service.dart';
import 'package:tadabbur/core/services/sync_reporter.dart';
import 'package:tadabbur/core/theme/app_theme.dart';
import 'package:tadabbur/core/widgets/time_of_day_ribbon.dart';
import 'package:tadabbur/firebase_options.dart';

/// How long to wait between foreground-resume triggered hydrations.
/// Prevents spamming the QF API on rapid app-switching (e.g. user
/// flipping between Tadabbur and a browser while debugging).
const _kForegroundHydrateCooldown = Duration(seconds: 30);

/// Guarantee the app has a usable Firebase session.
///
/// Signing in anonymously when `currentUser == null` isn't enough on its
/// own: FirebaseAuth caches the user locally, so an account deleted
/// server-side (from the console, by an admin script, or by Identity
/// Platform's anonymous-user cleanup) leaves a stale non-null
/// `currentUser` behind. The app then looks signed in while every
/// Firestore write is rejected and every callable returns
/// `unauthenticated` — permanently, because the null check never fires
/// again to mint a replacement.
///
/// Forcing a token refresh is what surfaces that state. If the server
/// disowns the cached user we drop it and sign in fresh.
Future<void> _ensureAnonymousSession() async {
  final auth = FirebaseAuth.instance;
  try {
    final current = auth.currentUser;
    if (current != null) {
      try {
        await current.getIdToken(true);
        return; // Session is genuinely valid.
      } on FirebaseAuthException catch (e) {
        const dead = {
          'user-not-found',
          'user-token-expired',
          'user-disabled',
          'invalid-user-token',
        };
        if (!dead.contains(e.code)) {
          // Offline or a transient failure — keep the cached session
          // rather than throwing away a perfectly good account.
          debugPrint('[FirebaseAuth] token refresh deferred (${e.code})');
          return;
        }
        debugPrint('[FirebaseAuth] cached user is dead (${e.code}) — resetting');
        await auth.signOut();
      }
    }

    final cred = await auth.signInAnonymously();
    debugPrint('[FirebaseAuth] anonymous sign-in: ${cred.user != null}');
  } catch (e) {
    // Non-fatal: the app stays usable offline and local storage remains
    // the source of truth. Retried on the next launch.
    debugPrint('[FirebaseAuth] session setup failed: $e');
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize date-formatting locale data so DateFormat(pattern,
  // langCode) produces localized weekday and month names. Without this
  // call, every non-English `DateFormat('MMM d', 'ur').format(...)`
  // throws or silently falls back to English. The default load is
  // ~80kb gzipped; trivial relative to translating the journal
  // calendar by hand for 20 locales.
  await date_locale.initializeDateFormatting();

  // iPhone is locked to portrait via Info.plist (one orientation),
  // while iPad allows all four for Split View / Slide Over compliance
  // (Apple guideline 2.5.1). Letting Flutter accept any orientation
  // here lets iOS pick whatever the device class permits, instead of
  // forcing portrait everywhere and breaking iPad layouts on rotate.
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);

  // Initialize Firebase
  bool firebaseReady = false;
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
    firebaseReady = true;
  } catch (e) {
    debugPrint('[Firebase] Initialization failed: $e');
  }

  // Initialize Crashlytics — catch all uncaught errors
  if (firebaseReady) {
    FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;
    PlatformDispatcher.instance.onError = (error, stack) {
      FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
      return true;
    };
    // Disable Crashlytics in debug mode to avoid noise
    await FirebaseCrashlytics.instance
        .setCrashlyticsCollectionEnabled(!kDebugMode);

    // Anonymous Firebase Auth. The app's product-side identity is
    // Quran Foundation OAuth (tokens in local storage), but Firestore
    // security rules need a real `request.auth` object — without one,
    // every write to /feedback and /users/* silently fails. Signing
    // in anonymously gives each install a stable Firebase UID that
    // satisfies the auth-not-null check. It's per-device (not shared
    // across devices); the QF identity is what carries cross-device
    // continuity via the User APIs.
    //
    // Fire-and-forget: if this fails (network, Auth disabled in
    // console), the app stays usable — Firestore writes just keep
    // their current silent-failure behavior.
    unawaited(_ensureAnonymousSession());
  }

  final localStorage = LocalStorageService();
  await localStorage.init();

  // Initialize notifications (non-blocking). Failures are captured on
  // the service itself so the Settings screen can read
  // `notifService.lastScheduleError` and tell users their reminder
  // didn't actually arm.
  //
  // First-launch default: if the user has never set a reminder time,
  // seed it to 08:00 local so every new user starts on a daily cadence
  // without having to dig into Settings. The user can change or
  // disable in Settings whenever they want — we only set the default
  // once. Without this seed, the previous behavior was opt-in only:
  // permission was requested but no alarm was ever armed, so a user
  // who never visited Settings got zero reminders.
  final notifService = NotificationService(localStorage);
  try {
    await notifService.init();
    if (localStorage.notificationTime == null ||
        localStorage.notificationTime!.isEmpty) {
      await localStorage.setNotificationTime('08:00');
      debugPrint('[Notifications] Default reminder seeded at 08:00 local');
    }
    notifService.requestPermission(); // fire-and-forget
    notifService.ensureDailyScheduled().catchError((Object e) {
      notifService.lastScheduleError = e.toString();
      debugPrint('[Notifications] ensureDailyScheduled failed: $e');
    });
  } catch (e) {
    notifService.lastScheduleError = e.toString();
    debugPrint('[Notifications] Initialization failed: $e');
  }

  runApp(
    ProviderScope(
      overrides: [
        localStorageProvider.overrideWithValue(localStorage),
        notificationServiceProvider.overrideWithValue(notifService),
      ],
      child: const TadabburApp(),
    ),
  );
}

class TadabburApp extends ConsumerStatefulWidget {
  const TadabburApp({super.key});

  static final _analytics = FirebaseAnalytics.instance;
  static final analyticsObserver =
      FirebaseAnalyticsObserver(analytics: _analytics);

  @override
  ConsumerState<TadabburApp> createState() => _TadabburAppState();
}

class _TadabburAppState extends ConsumerState<TadabburApp>
    with WidgetsBindingObserver {
  late final AppLinks _appLinks;
  StreamSubscription<Uri>? _linkSub;
  ProviderSubscription<AsyncValue<bool>>? _connectivitySub;

  /// Timestamp of the last foreground-resume hydrate run. Used with
  /// [_kForegroundHydrateCooldown] to throttle refresh calls so the
  /// app doesn't hit QF repeatedly during rapid app-switching.
  DateTime? _lastForegroundHydrate;

  /// Current solar band. Rebuilds the app when it changes so the
  /// dark-theme variant (warm navy vs. OLED black) can swap at
  /// maghrib/fajr without the user having to toggle anything.
  SolarBand _band = bandForHour(DateTime.now().hour);
  Timer? _bandTicker;

  @override
  void initState() {
    super.initState();
    _appLinks = AppLinks();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initDeepLinks();
      _wireConnectivity();
      _bootSyncProfile();
    });
    // Band transitions only happen at hour boundaries, so a 1-minute
    // poll is cheap and more than responsive enough. setState is a
    // no-op when the band hasn't changed.
    _bandTicker = Timer.periodic(const Duration(minutes: 1), (_) {
      final now = bandForHour(DateTime.now().hour);
      if (now != _band && mounted) {
        setState(() => _band = now);
      }
    });
  }

  /// Forward connectivity changes into FirestoreService so writes stop
  /// hammering the network when offline. The pending-sync queue takes
  /// over once the device reconnects.
  void _wireConnectivity() {
    _connectivitySub = ref.listenManual<AsyncValue<bool>>(
      connectivityProvider,
      (prev, next) {
        final online = next.valueOrNull ?? true;
        ref.read(firestoreServiceProvider).setOnline(online);
        debugPrint('[Connectivity] online=$online');
      },
      fireImmediately: true,
    );
  }

  /// Opportunistic profile sync on every app boot.
  ///
  /// Onboarding writes `/users/{userId}` once, but anyone who was
  /// already onboarded before we added Firestore tracking (or whose
  /// Firestore doc was deleted) would never appear in the users
  /// collection on their own. This boot-time write ensures every
  /// returning install re-stamps its profile and `last_active_at` —
  /// so the admin view actually reflects the user base over time.
  ///
  /// Gated behind `hasOnboarded` to avoid writing for users who
  /// haven't finished onboarding yet (they'll be captured by
  /// `_completeOnboarding`).
  ///
  /// Small delay to wait for anonymous Firebase Auth to land; if
  /// it hasn't completed after 3 s we give up this cycle and try
  /// again next boot.
  Future<void> _bootSyncProfile() async {
    final storage = ref.read(localStorageProvider);
    if (!storage.hasOnboarded) return;

    // Wait for anonymous Firebase Auth to settle so the Firestore
    // rule `isOwner(userId)` (request.auth.uid == userId) passes.
    for (var attempts = 0; attempts < 6; attempts++) {
      if (FirebaseAuth.instance.currentUser != null) break;
      await Future.delayed(const Duration(milliseconds: 500));
    }
    final authUid = FirebaseAuth.instance.currentUser?.uid;
    if (authUid == null) {
      debugPrint('[BootSync] skipping — anonymous auth did not land');
      return;
    }

    // Keep the local userId pinned to the live Firebase UID.
    //
    // Firestore's rules require `request.auth.uid == docId`, so a
    // stored id that has drifted from the current session — the legacy
    // hardcoded 'guest' string, or a UID whose account was deleted
    // server-side and replaced by _ensureAnonymousSession — makes every
    // write target a document the rules reject, silently and forever.
    // Realigning costs nothing when they already match.
    if (storage.userId != authUid) {
      debugPrint('[BootSync] realigning userId');
      await storage.setUserId(authUid);
    }

    final uid = storage.userId;
    if (uid == null || uid.isEmpty) return;

    final firestore = ref.read(firestoreServiceProvider);
    firestore.setUser(uid);

    // Retry the Firebase identity link for anyone whose sign-in
    // predates it, or whose call failed on a flaky network. No-ops once
    // linked, and for every auth type other than Quran Foundation.
    unawaited(ref.read(qfIdentityLinkProvider).linkIfNeeded());

    final profile = storage.getProfile();
    final authUser = ref.read(authUserProvider);
    final method = storage.authType == AuthType.guest
        ? 'guest'
        : storage.authType == AuthType.quranFoundation
            ? 'quran_foundation'
            : authUser != null
                ? 'apple'
                : 'unknown';

    unawaited(firestore
        .saveUserProfile(
          name: authUser?.name,
          email: authUser?.email,
          photoUrl: authUser?.photoUrl,
          language: storage.language,
          arabicLevel: profile?.arabicLevel.name,
          understandingLevel: profile?.understandingLevel.name,
          motivation: profile?.motivation.name,
          currentVerseKey: storage.getProgress()?.currentVerseKey,
          reciterPath: storage.reciterPath,
          arabicFont: storage.arabicFont,
          arabicFontSize: storage.arabicFontSize,
          authMethod: method,
          // Boot re-sync — preserve the original sign-in timestamp,
          // only update last_active_at.
          stampSignedIn: false,
        )
        .catchError((Object e) {
      debugPrint('[BootSync] profile write failed: $e');
    }));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _linkSub?.cancel();
    _connectivitySub?.close();
    _bandTicker?.cancel();
    super.dispose();
  }

  /// Silently refresh bookmarks + notes from QF whenever the app comes
  /// back to the foreground. This is the "real-time enough" path for
  /// two-way sync — if a user is signed in on mobile and adds a
  /// bookmark on quran.com from their laptop, the phone will pull it
  /// in the next time they switch back to the app. Throttled so rapid
  /// app-switching doesn't spam the API.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state != AppLifecycleState.resumed) return;

    // Only hydrate when the user is authenticated via QF — other
    // auth types (Google/Apple/guest) don't have QF User API access.
    final storage = ref.read(localStorageProvider);
    if (storage.authType != AuthType.quranFoundation) return;
    if (storage.authToken == null || storage.authToken!.isEmpty) return;

    final now = DateTime.now();
    final lastRun = _lastForegroundHydrate;
    if (lastRun != null &&
        now.difference(lastRun) < _kForegroundHydrateCooldown) {
      return;
    }
    _lastForegroundHydrate = now;

    debugPrint('[Foreground] refreshing bookmarks + notes from QF');
    unawaited(ref.read(bookmarkProvider.notifier).hydrateFromQF());
    unawaited(ref.read(journalProvider.notifier).hydrateFromQF());
  }

  Future<void> _initDeepLinks() async {
    try {
      final initial = await _appLinks.getInitialLink();
      if (initial != null) {
        _handleUri(initial);
      }
    } catch (e) {
      debugPrint('[DeepLink] initial link error: $e');
    }

    _linkSub = _appLinks.uriLinkStream.listen(
      _handleUri,
      onError: (Object e) => debugPrint('[DeepLink] stream error: $e'),
    );
  }

  void _handleUri(Uri uri) {
    // Never log the query: the OAuth callback carries the sign-in code.
    debugPrint('[DeepLink] Received ${uri.scheme}://${uri.host}${uri.path}');

    if (uri.scheme != 'com.tadabbur.tadabbur') {
      return;
    }
    if (uri.host != 'oauth' || uri.path != '/callback') {
      debugPrint('[DeepLink] ignoring unrelated deep link');
      return;
    }

    final error = uri.queryParameters['error'];
    if (error != null) {
      final desc = uri.queryParameters['error_description'] ?? error;
      debugPrint('[DeepLink] OAuth error: $error ($desc)');
      // Surface the OAuth failure via SyncReporter so the user sees
      // *why* sign-in didn't complete instead of landing silently
      // back on /home. A silent return looks identical to "nothing
      // happened" and wastes cycles debugging UI when the problem is
      // actually a rejected scope or a flagged client.
      SyncReporter.report(
        'sign-in · ${error == "invalid_scope" ? "scope rejected" : error}',
        desc,
      );
      return;
    }

    final code = uri.queryParameters['code'];
    final state = uri.queryParameters['state'];
    if (code == null || state == null) {
      debugPrint('[DeepLink] Missing code or state in OAuth callback');
      return;
    }

    debugPrint('[DeepLink] Routing to /oauth/callback');
    final router = ref.read(routerProvider);
    router.go(
      '/oauth/callback'
      '?code=${Uri.encodeComponent(code)}'
      '&state=${Uri.encodeComponent(state)}',
    );
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);

    // Night band (roughly maghrib → fajr) uses a pure-black OLED
    // variant; other bands use the warm-navy dark theme so the app
    // doesn't feel clinical in dim daytime/evening.
    final isNight = _band == SolarBand.night || _band == SolarBand.preDawn;
    final darkVariant = isNight ? AppTheme.midnightOled : AppTheme.dark;

    // Appearance is a user choice, defaulting to light — see
    // themeModeProvider. Following the OS was the old behaviour and
    // is still available, but as an opt-in: too many users landed in
    // dark mode without meaning to (scheduled/auto dark mode) and had
    // no way back to the light design the app is built around.
    final themeMode = ref.watch(themeModeProvider);
    final textScale = ref.watch(textScaleProvider);

    return MaterialApp.router(
      title: 'Tadabbur',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: darkVariant,
      themeMode: themeMode,
      routerConfig: router,
      // The in-app text size *multiplies* the platform setting rather
      // than replacing it: someone who has already turned their phone's
      // fonts up shouldn't have that quietly undone by opening this
      // app. Clamped so an extreme combination of the two can't break
      // the layouts outright.
      builder: (context, child) {
        if (child == null) return const SizedBox.shrink();
        final media = MediaQuery.of(context);
        final combined = (media.textScaler.scale(1.0) * textScale).clamp(0.85, 2.0);
        return MediaQuery(
          data: media.copyWith(textScaler: TextScaler.linear(combined)),
          child: child,
        );
      },
    );
  }
}
