import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/ads.dart';
import '../config/api.dart';
import '../config/payment_helpers.dart';
import '../models/api_exceptions.dart';
import '../models/app_config.dart';
import '../models/promotion.dart';
import '../screens/force_update_screen.dart';
import '../screens/maintenance_screen.dart';
import '../services/promotion_service.dart';
import '../services/radio_player_controller.dart';
import '../widgets/floating_daka_offer_badge.dart';
import '../widgets/promotion_popup.dart';
import '../widgets/radio_player_widgets.dart';
import '../services/app_config_service.dart';
import '../services/remote_config_service.dart';
import '../services/realtime_service.dart';
import '../services/home_data_cache.dart';
import '../services/update_state.dart';
import '../services/fcm_notifications.dart';
import '../utils/premium_snapshot.dart';
import '../services/payment_checkout.dart';
import '../services/payment_pending_session.dart';
import '../services/user_premium_cache.dart';
import '../services/user_id.dart';
import '../widgets/ad_reward_modal.dart';
import '../widgets/offline_required_modal.dart';
import '../widgets/welcome_offer_modal.dart';
import 'combined_home.dart';
import 'main_shell.dart';
import '../screens/loader_screen.dart';
import '../utils/player_orientation.dart';

class StreamingApp extends StatefulWidget {
  const StreamingApp({super.key});

  @override
  State<StreamingApp> createState() => _StreamingAppState();
}

class _StreamingAppState extends State<StreamingApp> with WidgetsBindingObserver {
  final GlobalKey<CombinedHomeState> _homeKey = GlobalKey<CombinedHomeState>();

  bool _premium = false;
  DateTime? _premiumExpiresAt;
  bool _channelsPremiumOnly = false;
  int _points = 0;
  bool _congratsOpen = false;

  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _pendingPaymentWatcher;
  Timer? _premiumRefreshTimer;
  Timer? _configRefreshTimer;
  bool _checkingPendingPayment = false;
  bool _offlineModalVisible = false;
  bool _retryingConnection = false;
  bool _splashDone = false;
  bool _notifPermissionAsked = false;
  bool _maintenanceRetrying = false;
  bool _appConfigChecked = false;
  AppConfig? _appConfig;

  List<Promotion> _promotionQueue = [];
  int _promotionIndex = 0;
  bool _promotionsLoaded = false;
  /// Skipped active offer shown as a floating "Daka Ofa" badge for free & expired users.
  Promotion? _floatingOffer;
  WelcomeOfferGrant? _welcomeOffer;
  DateTime? _welcomeOfferExpiresAt;
  bool? _welcomeOfferChecked = false;
  bool? _isFirstOpenSession = false;
  /// Rewarded-ad sheet (aligned with RN `AdModal.js`).
  bool _adOverlayVisible = false;
  AdRewardPhase _adPhase = AdRewardPhase.prompt;
  int _lastPointsEarned = pointsPerReward;
  /// Set synchronously in [RewardedAd] reward callback so [onAdDismissedFullScreenContent] is safe.
  bool _rewardEarnedThisSession = false;
  bool _homeRefreshing = false;
  bool _bootstrapReady = false;
  final DateTime _appStartedAt = DateTime.now();

  DateTime? _lastFcmSyncAt;
  Timer? _registrationRetryTimer;

  static const _fcmSyncCooldown = Duration(minutes: 2);
  static const _congratsKey = 'premiumCongratsShown';
  static const _firstLaunchDoneKey = 'eamax_first_launch_done_v1';
  static const _channelsPremiumOnlyCacheKey = 'channels_premium_only_cached_v1';
  static const _maxAdLoadAttempts = 3;

  RealtimeEventHandler? _premiumRealtimeHandler;
  RealtimeEventHandler? _pointsRealtimeHandler;
  RealtimeEventHandler? _paymentRealtimeHandler;
  RealtimeEventHandler? _configRealtimeHandler;

  Future<void> _setupRealtime(String uid) async {
    if (kIsWeb) return;
    final rt = RealtimeService.instance;

    _premiumRealtimeHandler ??= (data) {
      unawaited(() async {
        final currentUid = await getLocalUserId() ?? uid;
        await _applyUserPremiumData(data, uid: currentUid);
      }());
    };
    _pointsRealtimeHandler ??= (data) {
      if (!mounted) return;
      final pts = int.tryParse('${data['points']}');
      if (pts != null) setState(() => _points = pts);
    };
    _paymentRealtimeHandler ??= (_) {
      unawaited(_checkPendingPayment());
    };
    _configRealtimeHandler ??= (_) {
      RemoteConfigService.invalidateCache();
      AppConfigService.invalidateCache();
      unawaited(_fetchAppConfig(forceRefresh: true));
      unawaited(_fetchRemoteConfig(forceRefresh: true));
    };

    rt.subscribe(kRealtimePremiumChannel, _premiumRealtimeHandler!);
    rt.subscribe(kRealtimePointsChannel, _pointsRealtimeHandler!);
    rt.subscribe(kRealtimePaymentChannel, _paymentRealtimeHandler!);
    rt.subscribe(kRealtimeConfigChannel, _configRealtimeHandler!);
    await rt.connect(uid);
  }

  Future<void> _hydrateChannelsPremiumOnlyFromCache() async {
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getBool(_channelsPremiumOnlyCacheKey);
    if (cached != null && mounted) {
      setState(() => _channelsPremiumOnly = cached);
    }
  }

  /// Persists on success; on failure restores last known value so offline / failed bootstrap
  /// does not default to “points mode” when the real mode is premium-only.
  Future<void> refreshChannelsPremiumOnlySetting() async {
    final fromBundle = RemoteConfigService.cached?.featureFlags.channelsPremiumOnly;
    if (fromBundle != null && mounted) {
      setState(() => _channelsPremiumOnly = fromBundle);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_channelsPremiumOnlyCacheKey, fromBundle);
      return;
    }
    try {
      final s = await settingsApi.getChannelsPremiumOnly();
      if (!mounted) return;
      setState(() => _channelsPremiumOnly = s);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_channelsPremiumOnlyCacheKey, s);
    } catch (_) {
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getBool(_channelsPremiumOnlyCacheKey);
      if (cached != null && mounted) {
        setState(() => _channelsPremiumOnly = cached);
      }
    }
  }

  Future<void> _applyUserPremiumData(
    Map<String, dynamic> userData, {
    required String uid,
    bool protectExistingPremium = false,
    bool suppressGenericCongrats = false,
  }) async {
    if (!mounted) return;
    final blocked = userData['blocked'] == true;
    final endRaw = userData['subscriptionEndDate'] ??
        userData['premiumExpiresAt'] ??
        userData['premium_expires_at'];
    DateTime? expires;
    if (endRaw != null && endRaw.toString().isNotEmpty) {
      expires = DateTime.tryParse(endRaw.toString())?.toLocal();
    }
    final apiPremium = userData['isPremium'] == true ||
        userData['is_premium'] == true ||
        userData['isPremium'] == 1 ||
        userData['is_premium'] == 1 ||
        userData['isPremium']?.toString().toLowerCase() == 'true' ||
        userData['is_premium']?.toString().toLowerCase() == 'true';
    var premium = PremiumSnapshot.resolveActive(
      blocked: blocked,
      apiPremium: apiPremium,
      expiresAt: expires,
    );
    // Never downgrade a freshly unlocked session from a flaky refresh.
    if (protectExistingPremium && _premium && !premium && !blocked) {
      premium = true;
      expires = _premiumExpiresAt ?? expires;
    }
    final pts = (userData['points'] as num?)?.toInt() ?? _points;
    setState(() {
      _points = pts;
      _premium = premium;
      _premiumExpiresAt = premium ? expires : null;
      if (premium) {
        _floatingOffer = null;
        _promotionQueue = _promotionQueue.where((p) => !p.isOfa).toList();
        if (_promotionIndex >= _promotionQueue.length) {
          _promotionIndex = 0;
        }
      }
    });
    unawaited(UserPremiumCache.save(
      uid: uid,
      premium: premium,
      expiresAt: expires,
      points: pts,
    ));
    if (premium && !suppressGenericCongrats && _welcomeOffer == null) {
      final prefs = await SharedPreferences.getInstance();
      final welcomeExpRaw = prefs.getString('welcome_offer_exp_$uid');
      final welcomeExp = _welcomeOfferExpiresAt ??
          (welcomeExpRaw != null ? DateTime.tryParse(welcomeExpRaw) : null);
      final onWelcomeTrial = welcomeExp != null && DateTime.now().isBefore(welcomeExp);
      final shown = prefs.getString('${_congratsKey}_$uid');
      if (!onWelcomeTrial && shown != '1' && mounted) {
        setState(() => _congratsOpen = true);
        await prefs.setString('${_congratsKey}_$uid', '1');
      }
    }
    unawaited(_syncFcmIfAllowed());
  }

  Future<void> _refreshUserForUi() async {
    try {
      final uid = await ensureLocalUserId(registerInDatabase: false);
      unawaited(ensureUserRegisteredOnce(uid));
      final userData = await userApi
          .getUser(uid)
          .timeout(const Duration(seconds: 8));
      await _applyUserPremiumData(userData, uid: uid);
    } on ApiRateLimitedException {
      debugPrint('[Premium] UI refresh rate limited — using cache');
      await _hydratePremiumFromCache();
    } catch (e) {
      debugPrint('[Premium] UI refresh failed: $e');
      await _hydratePremiumFromCache();
    }
  }

  Future<void> _refreshUser({int maxAttempts = 2, bool protectExistingPremium = false}) async {
    try {
      final uid = await ensureLocalUserId();

      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        try {
          final userData = await userApi.getUser(uid);
          await _applyUserPremiumData(
            userData,
            uid: uid,
            protectExistingPremium: protectExistingPremium,
          );
          return;
        } on ApiRateLimitedException catch (e) {
          debugPrint('[Premium] getUser rate limited ($attempt/$maxAttempts)');
          await _hydratePremiumFromCache();
          if (attempt < maxAttempts) {
            final waitSec = (e.retryAfterSeconds ?? attempt * 2).clamp(2, 8);
            await Future<void>.delayed(Duration(seconds: waitSec));
            continue;
          }
          return;
        } catch (e) {
          final msg = e.toString().toLowerCase();
          final notFound = msg.contains('not found') || msg.contains('404');
          debugPrint('[Premium] getUser failed ($attempt/$maxAttempts): $e');
          if (notFound) {
            await registerUserInDatabase(id: uid, maxRetries: 5);
            if (attempt < maxAttempts) continue;
          }
          if (attempt < maxAttempts) {
            await Future<void>.delayed(Duration(seconds: attempt));
            continue;
          }
        }
      }
      await _hydratePremiumFromCache();
    } catch (e) {
      debugPrint('[Premium] _refreshUser error: $e');
      await _hydratePremiumFromCache();
    }
  }

  Future<void> _hydratePremiumFromCache() async {
    try {
      final localId = await getLocalUserId();
      final cached = await UserPremiumCache.load();
      if (localId == null || cached == null || cached.uid != localId) return;
      final premium = PremiumSnapshot.resolveActive(
        blocked: false,
        apiPremium: cached.premium,
        expiresAt: cached.expiresAt,
      );
      // Don't wipe an active in-memory unlock with a stale non-premium cache.
      if (!premium && _premium) return;
      if (!mounted) return;
      setState(() {
        _premium = premium;
        _premiumExpiresAt = premium ? cached.expiresAt : null;
        _points = cached.points;
      });
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    if (!kIsWeb) {
      unawaited(PlayerOrientation.lockHomePortrait());
    }
    WidgetsBinding.instance.addObserver(this);
    appUpdateState.addListener(_onGlobalUpdateStateChanged);
    unawaited(_hydrateChannelsPremiumOnlyFromCache());
    unawaited(HomeDataCache.loadChannels());
    unawaited(HomeDataCache.loadCarousel());
    onPremiumUnlockRequested = ({userPayload}) => _onPaymentSuccess(userPayload: userPayload);
    _bootstrap();
    unawaited(_initConnectivity());
  }

  @override
  void dispose() {
    appUpdateState.removeListener(_onGlobalUpdateStateChanged);
    WidgetsBinding.instance.removeObserver(this);
    _connectivitySub?.cancel();
    _pendingPaymentWatcher?.cancel();
    _premiumRefreshTimer?.cancel();
    _registrationRetryTimer?.cancel();
    _configRefreshTimer?.cancel();
    unawaited(RealtimeService.instance.disconnect());
    onPremiumUnlockRequested = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(retryPendingRegistrations());
      unawaited(_refreshUser());
      unawaited(_syncFcmIfAllowed());
      unawaited(ensureLocalUserId().then((uid) => RealtimeService.instance.connect(uid)));
      unawaited(_maybePromptNotificationPermission());
      RemoteConfigService.invalidateCache();
      AppConfigService.invalidateCache();
      unawaited(_fetchAppConfig(forceRefresh: true));
      unawaited(_fetchRemoteConfig(forceRefresh: true));
      if (_splashDone && _appConfigChecked && _appConfig?.shouldBlockAccess != true) {
        unawaited(_loadPromotions());
      }
      final home = _homeKey.currentState;
      if (home != null &&
          DateTime.now().difference(_appStartedAt) > const Duration(seconds: 60)) {
        unawaited(home.reloadRemoteData());
      }
    }
  }

  Future<void> _initConnectivity() async {
    if (kIsWeb) return;
    final connectivity = Connectivity();
    final initial = await connectivity.checkConnectivity();
    _applyConnectivity(initial);
    _connectivitySub = connectivity.onConnectivityChanged.listen(_applyConnectivity);
  }

  bool _hasNetwork(List<ConnectivityResult> results) {
    if (results.isEmpty) return false;
    return results.any((r) => r != ConnectivityResult.none);
  }

  void _applyConnectivity(List<ConnectivityResult> results) {
    if (!mounted || kIsWeb) return;
    final online = _hasNetwork(results);
    if (online) {
      if (_offlineModalVisible) {
        setState(() => _offlineModalVisible = false);
        unawaited(_onConnectivityRestored());
      }
    } else {
      setState(() => _offlineModalVisible = true);
    }
  }

  /// After Wi‑Fi/mobile data is available: reload admin settings, channels, and user so badges match the server.
  Future<void> _onConnectivityRestored() async {
    await _homeKey.currentState?.reloadRemoteData();
    if (_isFirstOpenSession == true && _welcomeOfferChecked != true) {
      final uid = await getLocalUserId();
      if (uid != null && uid.isNotEmpty) {
        await _tryClaimWelcomeOffer(uid);
      }
    }
    await _refreshUser();
    await _syncFcmIfAllowed();
    await _checkPendingPayment();
    if (_splashDone && _appConfigChecked && _appConfig?.shouldBlockAccess != true) {
      await _loadPromotions();
    }
  }

  Future<void> _retryConnectionTap() async {
    if (_retryingConnection) return;
    setState(() => _retryingConnection = true);
    try {
      final r = await Connectivity().checkConnectivity();
      if (!mounted) return;
      if (_hasNetwork(r)) {
        setState(() => _offlineModalVisible = false);
        await _onConnectivityRestored();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Bado hakuna muunganisho. Washa data ya simu au Wi‑Fi.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _retryingConnection = false);
    }
  }

  Future<void> _fetchRemoteConfig({bool forceRefresh = false}) async {
    try {
      await RemoteConfigService.fetch(forceRefresh: forceRefresh);
      if (mounted) {
        await refreshChannelsPremiumOnlySetting();
        final bundle = RemoteConfigService.cached;
        if (bundle != null) {
          setState(() => _appConfig = bundle.appVersion);
        } else {
          setState(() {});
        }
      }
    } catch (_) {}
  }

  Future<void> _fetchAppConfig({bool forceRefresh = false}) async {
    try {
      final config = await AppConfigService.fetch(forceRefresh: forceRefresh);
      if (mounted) {
        setState(() {
          _appConfig = config;
          if (_maintenanceRetrying) _maintenanceRetrying = false;
        });
      }
    } catch (_) {}
  }

  Future<void> _retryAfterMaintenance() async {
    if (_maintenanceRetrying) return;
    setState(() => _maintenanceRetrying = true);
    AppConfigService.invalidateCache();
    RemoteConfigService.invalidateCache();
    await _fetchAppConfig(forceRefresh: true);
    await _fetchRemoteConfig(forceRefresh: true);
  }

  void _onGlobalUpdateStateChanged() {
    if (!mounted) return;
    final blockAccess = appUpdateState.config?.shouldBlockAccess == true;
    setState(() {
      _appConfig = appUpdateState.config;
      if (blockAccess) {
        _points = 0;
        _premium = false;
        _congratsOpen = false;
        _offlineModalVisible = false;
      }
    });
    if (!blockAccess) {
      unawaited(_refreshUser());
    }
  }

  Future<void> _bootstrap() async {
    final cached = AppConfigService.cached;
    if (cached != null && mounted) {
      setState(() => _appConfig = cached);
    }

    final configFuture = _fetchAppConfig(forceRefresh: true);
    final remoteFuture = _fetchRemoteConfig(forceRefresh: true);
    await Future.any([
      Future.wait([configFuture, remoteFuture]).then((_) {}),
      Future<void>.delayed(const Duration(milliseconds: 1200)),
    ]);

    if (!mounted) return;
    setState(() {
      _appConfigChecked = true;
      _appConfig ??= AppConfigService.cached;
    });

    if (_appConfig?.shouldBlockAccess == true) {
      return;
    }

    unawaited(_finishBootstrap());
  }

  Future<void> _prefetchHomeCatalog() async {
    try {
      final all = await channelsApi.getChannels();
      if (all.isEmpty) return;
      final rows = all.map((raw) => Map<String, dynamic>.from(raw as Map)).toList();
      await HomeDataCache.saveChannels(rows);
    } catch (_) {}
  }

  Future<void> _tryClaimWelcomeOffer(String uid) async {
    if (_welcomeOfferChecked == true || _isFirstOpenSession != true) return;
    try {
      final res = await userApi.claimWelcomeOffer(uid);
      _welcomeOfferChecked = true;
      if (res['claimed'] == true && res['offer'] is Map) {
        final grant = WelcomeOfferGrant.fromJson(
          Map<String, dynamic>.from(res['offer'] as Map),
        );
        final exp = grant.expiresAt ?? DateTime.now().add(Duration(minutes: grant.durationMinutes));
        _welcomeOfferExpiresAt = exp;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('welcome_offer_exp_$uid', exp.toIso8601String());
        if (mounted) {
          setState(() => _welcomeOffer = grant);
        }
        if (res['user'] is Map) {
          await _applyUserPremiumData(
            Map<String, dynamic>.from(res['user'] as Map),
            uid: uid,
            protectExistingPremium: true,
            suppressGenericCongrats: true,
          );
        }
      }
    } catch (e) {
      debugPrint('[WelcomeOffer] Claim attempt skipped/deferred: $e');
    }
  }

  Future<void> _finishBootstrap() async {
    // Detect genuine first-ever app open before identity creation runs.
    final prefs = await SharedPreferences.getInstance();
    final hadLocalUser = (await getLocalUserId()) != null;
    final hasLaunchedBefore = prefs.getBool(_firstLaunchDoneKey) == true;
    _isFirstOpenSession = !hadLocalUser && !hasLaunchedBefore;
    if (!hasLaunchedBefore) {
      await prefs.setBool(_firstLaunchDoneKey, true);
    }

    // One identity path — avoid parallel register/getOrCreate storms that ANR the UI.
    final uid = await ensureLocalUserId(registerInDatabase: false);
    final regFuture = ensureUserRegisteredOnce(uid);
    unawaited(regFuture);
    await _hydratePremiumFromCache();
    if (mounted) setState(() => _bootstrapReady = true);

    // Heavy work after first UI is ready.
    unawaited(() async {
      await refreshChannelsPremiumOnlySetting();
      await _prefetchHomeCatalog();
      if (_isFirstOpenSession == true) {
        await regFuture.catchError((_) {});
        await _tryClaimWelcomeOffer(uid);
      }
      await _refreshUser(protectExistingPremium: true);
      await _loadPromotions();
      await setupFcmLocalNotifications();
      await _checkPendingPayment();
      _startPendingPaymentWatcher();
      _startPremiumRefreshWatcher();
      _registrationRetryTimer?.cancel();
      _registrationRetryTimer = Timer.periodic(const Duration(minutes: 2), (_) {
        unawaited(retryPendingRegistrations());
      });
      _configRefreshTimer?.cancel();
      _configRefreshTimer = Timer.periodic(const Duration(minutes: 5), (_) {
        unawaited(_fetchAppConfig(forceRefresh: true));
        unawaited(_fetchRemoteConfig(forceRefresh: true));
      });
      await _setupRealtime(uid);
    }());
  }

  /// Shows the system "Allow EaMax to send you notifications?" prompt directly.
  /// The prompt itself pauses and resumes the app, so it is asked once per launch;
  /// otherwise "Don't allow" would bring it straight back.
  Future<void> _maybePromptNotificationPermission() async {
    if (kIsWeb || !_splashDone || _notifPermissionAsked) return;
    if (await isEamaxNotificationPermissionGranted()) {
      await _syncFcmIfAllowed();
      return;
    }
    _notifPermissionAsked = true;
    if (await requestEamaxNotificationPermission()) {
      await _syncFcmIfAllowed();
    }
  }

  Future<void> _loadPromotions() async {
    try {
      promotionService.invalidateCache();
      final allEligible = await promotionService.fetchEligible(forceRefresh: true);
      final popups = (await promotionService.fetchForLaunch(forceRefresh: false))
          .where((p) => !p.isOfa || (!_premium && p.isOfferStillOpen))
          .toList();

      Promotion? bestOpenOffer;
      if (!_premium) {
        for (final p in allEligible) {
          if (p.isOfa && p.isOfferStillOpen) {
            bestOpenOffer = p;
            break;
          }
        }
      }

      if (!mounted) return;
      setState(() {
        if (popups.isNotEmpty || _promotionQueue.isEmpty) {
          _promotionQueue = popups;
          _promotionIndex = 0;
        }
        // Keep floating "Daka Ofa" badge synced with live server state (remaining slots / expiry)
        _floatingOffer = bestOpenOffer;
        _promotionsLoaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _promotionsLoaded = true);
    }
  }

  void _dismissCurrentPromotion() {
    final dismissed = _activePromotion;
    if (_promotionIndex + 1 < _promotionQueue.length) {
      setState(() {
        if (dismissed != null && dismissed.isOfa && !_premium && dismissed.isOfferStillOpen) {
          _floatingOffer = dismissed;
        }
        _promotionIndex += 1;
      });
    } else {
      setState(() {
        if (dismissed != null && dismissed.isOfa && !_premium && dismissed.isOfferStillOpen) {
          _floatingOffer = dismissed;
        }
        _promotionQueue = [];
        _promotionIndex = 0;
      });
    }
  }

  void _onOfferClosed(int offerId) {
    promotionService.invalidateCache();
    setState(() {
      if (_floatingOffer?.id == offerId) {
        _floatingOffer = null;
      }
      _promotionQueue = _promotionQueue.where((p) => p.id != offerId).toList();
      if (_promotionIndex >= _promotionQueue.length) {
        _promotionIndex = 0;
      }
    });
    unawaited(_loadPromotions());
  }

  Future<bool> _onOfferClaimed({Map<String, dynamic>? userPayload}) async {
    promotionService.invalidateCache();
    final uid = await getLocalUserId();
    if (userPayload != null && uid != null && uid.isNotEmpty) {
      await _applyUserPremiumData(
        userPayload,
        uid: uid,
        protectExistingPremium: true,
        suppressGenericCongrats: true,
      );
    } else {
      await _refreshUserForUi();
    }
    if (!mounted) return true;
    setState(() {
      _floatingOffer = null;
      _promotionQueue = _promotionQueue.where((p) => !p.isOfa).toList();
      _promotionIndex = 0;
    });
    unawaited(_homeKey.currentState?.reloadRemoteData(force: true));
    return true;
  }

  Future<void> _reopenFloatingOffer() async {
    final offer = _floatingOffer;
    if (offer == null || _premium || !offer.isOfferStillOpen) {
      setState(() => _floatingOffer = null);
      return;
    }
    // Open immediately for snappy UX, then refresh remaining count & expiry from server.
    setState(() {
      _promotionQueue = [offer];
      _promotionIndex = 0;
    });
    try {
      final fresh = await promotionService.fetchEligible(forceRefresh: true);
      if (!mounted) return;
      Promotion? updated;
      for (final p in fresh) {
        if (p.id == offer.id && p.isOfa && p.isOfferStillOpen) {
          updated = p;
          break;
        }
      }
      if (updated == null) {
        _onOfferClosed(offer.id);
      } else {
        setState(() {
          _floatingOffer = updated;
          if (_promotionQueue.isNotEmpty && _promotionQueue[_promotionIndex].id == offer.id) {
            _promotionQueue = [updated!];
            _promotionIndex = 0;
          }
        });
      }
    } catch (_) {}
  }

  Promotion? get _activePromotion {
    if (_promotionQueue.isEmpty || _promotionIndex >= _promotionQueue.length) {
      return null;
    }
    return _promotionQueue[_promotionIndex];
  }

  Future<void> _syncFcmIfAllowed() async {
    if (kIsWeb) return;
    final now = DateTime.now();
    if (_lastFcmSyncAt != null &&
        now.difference(_lastFcmSyncAt!) < _fcmSyncCooldown) {
      return;
    }
    _lastFcmSyncAt = now;
    final uid = await getLocalUserId();
    if (uid == null) return;
    if (!await isEamaxNotificationPermissionGranted()) return;
    await ensureEamaxPushReady(uid, isPremium: _premium);
  }

  void _startPendingPaymentWatcher() {
    _pendingPaymentWatcher?.cancel();
    _pendingPaymentWatcher = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_checkPendingPayment());
    });
  }

  /// Keep premium state aligned with the server and revoke only when expiry passes.
  void _startPremiumRefreshWatcher() {
    _premiumRefreshTimer?.cancel();
    _premiumRefreshTimer = Timer.periodic(
      Duration(seconds: _premium ? 60 : 10),
      (_) => unawaited(_refreshUser(maxAttempts: 2)),
    );
  }

  Future<bool> _onPaymentSuccess({
    Map<String, dynamic>? userPayload,
  }) async {
    var uid = await ensureLocalUserId();
    _welcomeOfferExpiresAt = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('welcome_offer_exp_$uid');
    } catch (_) {}

    // If the server upgraded a different external_id (identity split after reinstall /
    // storage loss), adopt the paid account so channels unlock on this device.
    final paidExternal = (userPayload?['externalId'] ??
            userPayload?['external_id'] ??
            userPayload?['userId'] ??
            userPayload?['user_id'])
        ?.toString()
        .trim();
    final serverPremium = userPayload != null &&
        PremiumSnapshot.fromDynamic(userPayload)?.isPremium == true;
    final grantFlag = userPayload?['premiumGranted'] == true ||
        userPayload?['premium_granted'] == true;
    if (paidExternal != null &&
        paidExternal.isNotEmpty &&
        paidExternal != uid &&
        (paidExternal.startsWith('User-') || grantFlag || serverPremium)) {
      debugPrint('[Premium] Adopting paid account $paidExternal (was $uid)');
      await adoptUserId(paidExternal);
      uid = paidExternal;
      unawaited(RealtimeService.instance.connect(uid));
    }

    if (grantFlag && !serverPremium) {
      debugPrint('[Premium] Payment flag set but account is not premium yet — confirming with server');
    }

    // Apply only a server snapshot that is already premium. Never invent an
    // expiry or flip isPremium locally — that opened channels without a debit.
    if (serverPremium) {
      await _applyUserPremiumData(
        userPayload,
        uid: uid,
        protectExistingPremium: true,
      );
    }
    await retryPendingRegistrations();

    if (!_premium) {
      // The payment response can arrive a moment before getUser sees the grant.
      // Keep asking the server. Stay locked until it says premium.
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(Duration(seconds: i < 3 ? 1 : 2));
        await _refreshUser(maxAttempts: 2, protectExistingPremium: false);
        if (_premium) break;
      }
    } else {
      unawaited(_refreshUser(maxAttempts: 2, protectExistingPremium: true));
    }

    if (!_premium) return false;

    await _homeKey.currentState?.reloadRemoteData();
    if (mounted) setState(() {});
    return true;
  }

  Future<void> _checkPendingPayment() async {
    if (_checkingPendingPayment || PaymentCheckout.isRunning) return;
    _checkingPendingPayment = true;
    final prefs = await SharedPreferences.getInstance();
    final pending = prefs.getString('pendingPaymentOrderId')?.trim();
    if (pending == null || pending.isEmpty) {
      _checkingPendingPayment = false;
      return;
    }
    try {
      final res = await PaymentPendingSession.checkBestPaymentStatus();
      if (shouldKeepPaymentUnlockPolling(res)) {
        // Money may be confirmed, but premium is not live yet. Do not open channels.
        unawaited(_refreshUser(maxAttempts: 2, protectExistingPremium: false));
        return;
      }
      if (isPaymentSuccessResponse(res)) {
        final userPayload = userPayloadFromPaymentResponse(res);
        final unlocked = await _onPaymentSuccess(
          userPayload: userPayload,
        );
        if (unlocked) {
          await PaymentPendingSession.clear();
        }
      } else if (isPaymentTerminalFailure(
        res['status'] ?? res['raw']?['data']?[0]?['payment_status'],
      )) {
        await PaymentPendingSession.clear();
      }
    } catch (_) {
      // Keep silent here; watcher will retry automatically.
    } finally {
      _checkingPendingPayment = false;
    }
  }

  void _openAd() {
    if (_premium || !RemoteConfigService.adsEnabled) return;
    final pts = RemoteConfigService.adRewardPoints;
    setState(() {
      _adOverlayVisible = true;
      _adPhase = AdRewardPhase.prompt;
      _lastPointsEarned = pts;
    });
  }

  void _closeAdOverlay() {
    setState(() {
      _adOverlayVisible = false;
      _adPhase = AdRewardPhase.prompt;
    });
  }

  Future<void> _onWatchPressed() async {
    if (kIsWeb) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Matangazo hayapatikani kwenye web. Tumia app ya simu.')),
        );
      }
      _closeAdOverlay();
      return;
    }
    setState(() => _adPhase = AdRewardPhase.loading);
    _tryLoadRewarded(attempt: 0);
  }

  void _tryLoadRewarded({required int attempt}) {
    RewardedAd.load(
      adUnitId: rewardedAdUnitIdAndroid,
      request: const AdRequest(),
      rewardedAdLoadCallback: RewardedAdLoadCallback(
        onAdLoaded: (ad) {
          _rewardEarnedThisSession = false;
          ad.fullScreenContentCallback = FullScreenContentCallback(
            onAdDismissedFullScreenContent: (a) {
              a.dispose();
              if (!mounted) return;
              final gotReward = _rewardEarnedThisSession;
              _rewardEarnedThisSession = false;
              setState(() {
                if (gotReward) {
                  _adOverlayVisible = true;
                  _adPhase = AdRewardPhase.success;
                } else {
                  _adOverlayVisible = false;
                  _adPhase = AdRewardPhase.prompt;
                }
              });
              _refreshUser();
            },
          );
          if (!mounted) return;
          setState(() => _adOverlayVisible = false);
          ad.show(
            onUserEarnedReward: (a, r) async {
              _rewardEarnedThisSession = true;
              final rewardPts = RemoteConfigService.adRewardPoints;
              var earned = rewardPts;
              final uid = await getOrCreateUserId();
              if (uid != null) {
                try {
                  final res = await userApi.recordAdWatched(uid, points: rewardPts);
                  earned = (res['pointsAdded'] as num?)?.toInt() ?? rewardPts;
                } catch (_) {}
              }
              await _refreshUser();
              if (mounted) {
                setState(() => _lastPointsEarned = earned);
              }
            },
          );
        },
        onAdFailedToLoad: (e) {
          if (attempt + 1 < _maxAdLoadAttempts) {
            _tryLoadRewarded(attempt: attempt + 1);
          } else if (mounted) {
            setState(() => _adPhase = AdRewardPhase.error);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Imeshindwa kupakia tangazo: ${e.message}',
                  style: const TextStyle(fontSize: 14),
                ),
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
        },
      ),
    );
  }

  Future<void> _onWatchAgain() async {
    setState(() => _adPhase = AdRewardPhase.loading);
    _tryLoadRewarded(attempt: 0);
  }

  @override
  Widget build(BuildContext context) {
    if (!_splashDone) {
      return LoaderScreen(
        canProceed: _appConfigChecked && (_bootstrapReady || _appConfig?.shouldBlockAccess == true),
        onDone: () {
          setState(() => _splashDone = true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_appConfig?.shouldBlockAccess != true &&
                (!_promotionsLoaded || _promotionQueue.isEmpty)) {
              unawaited(_loadPromotions());
            }
            unawaited(_maybePromptNotificationPermission());
          });
        },
      );
    }

    // ── Maintenance mode ──────────────────────────────────────────────────
    if (_appConfig?.maintenanceMode == true) {
      return MaintenanceScreen(
        config: _appConfig!,
        onRetry: _retryAfterMaintenance,
        isRetrying: _maintenanceRetrying,
      );
    }

    // ── Force update / version gate ───────────────────────────────────────
    if (_appConfig != null && _appConfig!.shouldBlockAccess) {
      return ForceUpdateScreen(config: _appConfig!);
    }

    final activePromo = _promotionsLoaded ? _activePromotion : null;

    return Stack(
      fit: StackFit.expand,
      children: [
        MainShell(
          homeKey: _homeKey,
          isPremium: _premium,
          subscriptionEndDate: _premiumExpiresAt,
          channelsPremiumOnly: _channelsPremiumOnly,
          userPoints: _points,
          onWatchAd: _openAd,
          onPointsRefresh: _refreshUserForUi,
          onPaymentSuccess: _onPaymentSuccess,
          syncPremiumSetting: refreshChannelsPremiumOnlySetting,
          refreshing: _homeRefreshing,
          onRefreshingChange: (v) {
            if (_homeRefreshing != v && mounted) setState(() => _homeRefreshing = v);
          },
        ),
        if (_adOverlayVisible)
          Positioned.fill(
            child: AdRewardModal(
              phase: _adPhase,
              pointsEarned: _lastPointsEarned,
              rewardPoints: RemoteConfigService.adRewardPoints,
              isWeb: kIsWeb,
              onWatch: _onWatchPressed,
              onClose: _closeAdOverlay,
              onRetry: () {
                setState(() => _adPhase = AdRewardPhase.loading);
                _tryLoadRewarded(attempt: 0);
              },
              onWatchAgain: _onWatchAgain,
            ),
          ),
        if (_congratsOpen)
          Positioned.fill(
            child: GestureDetector(
              onTap: () => setState(() => _congratsOpen = false),
              child: Container(
                color: Colors.black87,
                alignment: Alignment.center,
                padding: const EdgeInsets.all(24),
                child: GestureDetector(
                  onTap: () {},
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 360),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(20),
                      gradient: const LinearGradient(colors: [Color(0xFFEAB308), Color(0xFFCA8A04), Color(0xFFA16207)]),
                      border: Border.all(color: const Color(0x80EAB308)),
                    ),
                    padding: const EdgeInsets.all(28),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.star, size: 48, color: Colors.white),
                        const SizedBox(height: 16),
                        const Text('Hongera! Umefanikiwa', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: Colors.white)),
                        const SizedBox(height: 12),
                        Text(
                          'Umajiunga nasi kama mwanachama wa Premium. Channels zote sasa ni bure kwako – hakuna matangazo, hakuna vikwazo hadi muda wako utakapokwisha.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 15, color: Colors.white.withValues(alpha: 0.95), height: 1.45),
                        ),
                        const SizedBox(height: 24),
                        FilledButton(
                          style: FilledButton.styleFrom(backgroundColor: Colors.white),
                          onPressed: () => setState(() => _congratsOpen = false),
                          child: const Text('Sawa', style: TextStyle(color: Color(0xFFA16207), fontWeight: FontWeight.bold)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (!kIsWeb && _offlineModalVisible)
          Positioned.fill(
            child: OfflineRequiredModal(
              isRetrying: _retryingConnection,
              onRetry: _retryConnectionTap,
            ),
          ),
        if (!_premium &&
            _welcomeOffer == null &&
            activePromo == null &&
            !_adOverlayVisible &&
            !_congratsOpen &&
            _floatingOffer != null &&
            _floatingOffer!.isOfferStillOpen)
          AnimatedBuilder(
            animation: RadioPlayerController.instance,
            builder: (context, child) {
              final safeBottom = MediaQuery.paddingOf(context).bottom;
              final navOffset = (safeBottom < 12 ? 12.0 : safeBottom) + 64.0;
              final radioOffset = RadioPlayerController.instance.hasActiveStation
                  ? kRadioMiniPlayerHeight + 6.0
                  : 0.0;
              return Positioned(
                right: 14,
                bottom: navOffset + radioOffset + 10,
                child: child!,
              );
            },
            child: FloatingDakaOfferBadge(
              offer: _floatingOffer!,
              onTap: () => unawaited(_reopenFloatingOffer()),
              onExpired: () {
                final id = _floatingOffer?.id;
                if (id != null) _onOfferClosed(id);
              },
            ),
          ),
        if (_welcomeOffer == null && activePromo != null)
          Positioned.fill(
            child: PromotionPopupOverlay(
              key: ValueKey<int>(activePromo.id),
              promotion: activePromo,
              onDismiss: _dismissCurrentPromotion,
              onPaymentSuccess: ({userPayload}) => _onPaymentSuccess(userPayload: userPayload),
              onOfferClaimed: ({userPayload}) => _onOfferClaimed(userPayload: userPayload),
              onOfferClosed: () => _onOfferClosed(activePromo.id),
            ),
          ),
        if (_welcomeOffer != null)
          Positioned.fill(
            child: WelcomeOfferModal(
              offer: _welcomeOffer!,
              onDismiss: () {
                setState(() => _welcomeOffer = null);
                unawaited(_homeKey.currentState?.reloadRemoteData());
              },
            ),
          ),
      ],
    );
  }
}
