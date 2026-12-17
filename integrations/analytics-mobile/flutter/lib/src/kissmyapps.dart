import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'attribution.dart';
import 'client.dart';
import 'options.dart';
import 'platform/platform.dart' as platform;

/// KissMyApps analytics for Flutter: sessions, installs, updates, opens, screens and your own
/// events, sent to your KissMyApps project, plus install attribution and deep links.
///
/// Call [start] once at launch, then [track], [screen] and [identify] from anywhere. Every
/// call returns at once; calls made before [start] are kept and run once it has started.
/// It records on Android and iOS, and does nothing on other platforms.
abstract final class KissMyApps {
  static const MethodChannel _channel = MethodChannel('kissmyapps');
  static const EventChannel _links = EventChannel('kissmyapps/links');
  static KmaClient? _client;
  static StreamSubscription<Object?>? _linkSubscription;
  static void Function(KissMyAppsDeepLink link)? _deepLinkHandler;
  static Future<void>? _starting;
  static _Lifecycle? _lifecycle;
  static KmaDevice? _device;
  // Calls made before start run once it is called.
  static final List<void Function(KmaClient client)> _early = [];

  /// Starts the SDK with the project's client key, from Settings > API keys in the console.
  ///
  /// Call it once, as early as possible, for example in `main` before `runApp`. There is no
  /// need to wait for it: calls made in the meantime are kept.
  static Future<void> start(String key, {KissMyAppsOptions options = const KissMyAppsOptions()}) {
    return _starting ??= _start(key, options);
  }

  /// Records something a person did, such as `lesson_completed`, with optional properties.
  ///
  /// Names start with a letter and use letters, numbers and `_ . : -`, up to 80
  /// characters; other names are ignored.
  static void track(String name, {Map<String, Object?> properties = const {}}) {
    _call((client) => client.track(name, properties));
  }

  /// Records a payment: the amount in major units (9.99, not 999), negative for a refund, and
  /// its ISO 4217 currency code. Sent as a `purchase` (or `refund`) event with the reserved
  /// properties `kma_revenue` and `kma_currency`.
  ///
  /// Pass the store's [transactionId] so the same payment reported by a RevenueCat or Adapty
  /// webhook counts once. An amount that is 0 or over 1,000,000,000 either way, or a currency
  /// that is not three letters, sends nothing (with a warning when `debug` is on).
  static void revenue(
    double amount,
    String currency, {
    String? productId,
    String? transactionId,
    String? event,
    Map<String, Object?>? properties,
  }) {
    _call((client) => client.revenue(
          amount,
          currency,
          productId: productId,
          transactionId: transactionId,
          event: event,
          properties: properties,
        ));
  }

  /// Records a screen view; later events carry the screen's name. [KissMyAppsObserver] calls
  /// this for every route.
  static void screen(String name, {Map<String, Object?> properties = const {}}) {
    _call((client) => client.screen(name, properties));
  }

  /// Ties this install to your own user ID, with optional traits such as email, name or plan.
  static void identify(String userId, {Map<String, Object?>? traits}) {
    _call((client) => client.identify(userId, traits));
  }

  /// Updates traits for the current person without changing who they are.
  static void setTraits(Map<String, Object?> traits) {
    _call((client) => client.setTraits(traits));
  }

  /// Forgets the user, for example on sign out: what follows is a new person and session.
  static void reset() {
    _call((client) => client.reset());
  }

  /// Stops recording and drops anything not sent yet, until [optIn]. Remembered across
  /// launches.
  static void optOut() {
    _call((client) => client.optOut());
  }

  /// Starts recording again after [optOut].
  static void optIn() {
    _call((client) => client.optIn());
  }

  /// Sends everything queued now.
  static Future<void> flush() async {
    if (_client == null) await _starting;
    await _client?.flush();
  }

  /// Reports a link that opened the app, such as a Universal Link or App Link, when it
  /// reaches the app some way the plugin does not see. With `deepLinks` on (the default) the
  /// plugin already reports links that open the app.
  ///
  /// Any https link is sent and KissMyApps decides whether it is one of the project's links;
  /// its deep link then goes to [onDeepLink]. Returns false when nothing is sent (not an
  /// https link, attribution off, opted out).
  static bool handleDeepLink(Uri uri) {
    final url = uri.toString();
    final client = _client;
    if (client != null) return client.handleDeepLink(url);
    if (httpsLink(url) == null) return false;
    _call((client) => client.handleDeepLink(url));
    return true;
  }

  /// Where deep links go: the deferred one after an install, and one each time a link opens
  /// the app. Each is handed over once; one that arrives before a handler is set waits for
  /// it. Returns a function that removes the handler.
  ///
  /// ```dart
  /// KissMyApps.onDeepLink((link) {
  ///   if (link.value == 'lesson') router.go('/lesson/${link.params['id']}');
  /// });
  /// ```
  static void Function() onDeepLink(void Function(KissMyAppsDeepLink link) handler) {
    _deepLinkHandler = handler;
    _client?.onDeepLink(handler);
    return () {
      if (!identical(_deepLinkHandler, handler)) return;
      _deepLinkHandler = null;
      _client?.onDeepLink(null);
    };
  }

  /// This install's random ID, for support tickets. Null until [start] has finished.
  static String? get anonymousId => _client?.anonymousId;

  /// The current session's ID. Null until [start] has finished.
  static String? get sessionId => _client?.sessionId;

  static void _call(void Function(KmaClient client) run) {
    final client = _client;
    if (client != null) {
      run(client);
    } else if (_early.length < 100) {
      _early.add(run);
    }
  }

  static Future<void> _start(String key, KissMyAppsOptions options) async {
    final supported = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS);
    if (!supported) {
      if (options.debug) {
        debugPrint('KissMyApps: nothing is recorded on this platform; it runs on Android and iOS.');
      }
      return;
    }
    if (!KmaClient.isClientKey(key)) {
      const message = 'KissMyApps: start needs a client key that starts with kma_pk_, '
          'from Settings > API keys in the console.';
      debugPrint(message);
      assert(false, message);
      return;
    }
    WidgetsFlutterBinding.ensureInitialized();
    final Map<String, Object?> info;
    try {
      info = await _channel.invokeMapMethod<String, Object?>('info') ?? const {};
    } catch (error) {
      debugPrint('KissMyApps: could not read the device, so nothing is recorded ($error).');
      return;
    }
    _device = _deviceFrom(info);
    final links = options.deepLinks && options.attribution;
    final KmaClient client;
    try {
      client = KmaClient(
        key,
        options.withVersion(_text(info['appVersion']), _text(info['build'])),
        KmaEnvironment(
          storage: debugStorage ?? _storageFrom(info),
          device: () => _device!,
          post: debugTransport ?? platform.httpPost,
          sdk: 'kma-flutter/$sdkVersion',
          log: debugPrint,
          initialLink: links ? _initialLink : null,
          attributionInfo: _attributionInfo,
          onScreen: _onScreen,
        ),
      );
    } on ArgumentError catch (error) {
      debugPrint('KissMyApps: ${error.message}');
      assert(false, '${error.message}');
      return;
    }
    _client = client;
    final handler = _deepLinkHandler;
    if (handler != null) client.onDeepLink(handler);
    if (links) {
      _linkSubscription = _links.receiveBroadcastStream().listen(
        (url) {
          if (url is String) client.handleDeepLink(url);
        },
        onError: (Object _) {},
      );
    }
    _lifecycle = _Lifecycle(
      client,
      onScreen: info['onScreen'] is bool ? info['onScreen'] as bool : null,
      onResume: _refreshDevice,
      onBackground: _releaseBackground,
    );
    final early = List.of(_early);
    _early.clear();
    for (final run in early) {
      run(client);
    }
  }

  /// The link that opened the app, kept by the plugin until asked once.
  static Future<String?> _initialLink() async {
    try {
      return await _channel.invokeMethod<String>('initialLink');
    } catch (_) {
      return null;
    }
  }

  /// The device key, and on the first launch the install referrer or Apple Ads token, if any.
  static Future<KmaAttributionInfo?> _attributionInfo({
    required bool install,
    required bool clipboard,
  }) async {
    try {
      final info = await _channel.invokeMapMethod<String, Object?>(
        'attributionInfo',
        {'install': install, 'clipboard': clipboard},
      );
      return info == null ? null : KmaAttributionInfo.fromMap(info);
    } catch (_) {
      // An app built before the plugin had attribution, or the platform said no.
      return null;
    }
  }

  static KmaStorage? _storageFrom(Map<String, Object?> info) {
    final directory = _text(info['storageDirectory']);
    return directory == null ? null : platform.fileStorage(directory);
  }

  /// The screen size, language and time zone can change while the app is away.
  static Future<void> _refreshDevice() async {
    try {
      final info = await _channel.invokeMapMethod<String, Object?>('info');
      if (info != null) _device = _deviceFrom(info);
    } catch (_) {
      // Keep the last known device.
    }
  }

  /// Whether the operating system has the app on screen, or null when the plugin cannot say
  /// (an app built with an older plugin).
  static Future<bool?> _onScreen() async {
    try {
      return await _channel.invokeMethod<bool>('onScreen');
    } catch (_) {
      return null;
    }
  }

  /// iOS keeps the app awake after it leaves the screen until the queue is sent.
  static Future<void> _releaseBackground() async {
    try {
      await _channel.invokeMethod<void>('releaseBackground');
    } catch (_) {
      // Nothing was held.
    }
  }

  static KmaDevice _deviceFrom(Map<String, Object?> info) {
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    return KmaDevice(
      platform: ios ? 'ios' : 'android',
      osName: _text(info['osName']) ?? (ios ? 'iOS' : 'Android'),
      osVersion: _text(info['osVersion']) ?? '',
      deviceType: info['deviceType'] == 'tablet' ? 'tablet' : 'mobile',
      deviceModel: _text(info['deviceModel']),
      screenWidth: _whole(info['screenWidth']),
      screenHeight: _whole(info['screenHeight']),
      timezone: _text(info['timezone']) ?? 'UTC',
      language: _text(info['language']) ??
          WidgetsBinding.instance.platformDispatcher.locale.toLanguageTag(),
    );
  }

  static String? _text(Object? value) => value is String && value.isNotEmpty ? value : null;

  static int _whole(Object? value) => value is num ? value.round() : 0;
}

/// Replaces the file storage in tests.
@visibleForTesting
KmaStorage? debugStorage;

/// Replaces the network in tests.
@visibleForTesting
KmaTransport? debugTransport;

/// Stops the running client and forgets it, so a test can start another.
@visibleForTesting
void debugResetKissMyApps() {
  KissMyApps._client?.shutdown();
  KissMyApps._lifecycle?.dispose();
  unawaited(KissMyApps._linkSubscription?.cancel());
  KissMyApps._linkSubscription = null;
  KissMyApps._deepLinkHandler = null;
  KissMyApps._client = null;
  KissMyApps._lifecycle = null;
  KissMyApps._starting = null;
  KissMyApps._device = null;
  KissMyApps._early.clear();
}

/// The running client, for tests.
@visibleForTesting
KmaClient? get debugClient => KissMyApps._client;

/// Follows the app between foreground and background.
class _Lifecycle with WidgetsBindingObserver {
  _Lifecycle(
    this._client, {
    required bool? onScreen,
    required this.onResume,
    required this.onBackground,
  }) {
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    // Started while the app is on screen. Otherwise the first resume is the launch. When iOS
    // starts the app in the background (location, a push), Flutter can still report inactive,
    // so the platform's own answer wins when it has one.
    final state = binding.lifecycleState;
    if (onScreen != false &&
        (state == AppLifecycleState.resumed || state == AppLifecycleState.inactive)) {
      _client.foreground();
    }
  }

  final KmaClient _client;
  final Future<void> Function() onResume;
  final Future<void> Function() onBackground;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(onResume());
      _client.foreground();
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_client.background().whenComplete(onBackground));
    }
  }

  void dispose() => WidgetsBinding.instance.removeObserver(this);
}
