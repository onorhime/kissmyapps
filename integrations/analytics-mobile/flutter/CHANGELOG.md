## 1.1.1

An app that iOS starts in the background no longer counts as open.

- iOS can launch an app straight into the background (a location update, a push) while Flutter
  reports it as inactive. The SDK took that as the app being on screen, so an app that keeps
  running in the background (for example with background location) sent a heartbeat every
  minute and showed as online for days. The plugin now tells the Dart side whether the app is
  on screen, as the iOS and Android SDKs decide it, and the SDK only counts the launch when
  it is.
- Before each heartbeat the SDK asks the plugin again. If the app has left the screen without
  Flutter saying so, it records `app_backgrounded` and stops the heartbeat until the app
  comes back.
- The plugin's new `onScreen` method, also in `info`. With an older plugin the SDK behaves as
  before.
- The SDK string is now `kma-flutter/1.1.1`.

## 1.1.0

Install attribution, deep links and revenue.

- On the first launch, right after `app_installed`, the SDK calls `/v1/attribution/install`
  once to match the install to the smart link that brought it. Offline, it tries again on the
  next three launches with the same details.
- Links that open the app are reported to `/v1/attribution/open`; the first launch's opening
  link goes with the install call instead.
- `KissMyApps.onDeepLink(handler)` receives the deferred deep link after an install and the
  deep link of each link that opens the app, once each, as a `KissMyAppsDeepLink`; one that
  arrives before a handler is set waits for it.
- `KissMyApps.handleDeepLink(uri)` reports a link that reached the app another way.
- New options `attribution`, `deepLinks` and `clipboardHandoff`.
- The plugin's new `attributionInfo` and `initialLink` methods and `kissmyapps/links` event
  channel: the device key (a SHA-256 hash of `identifierForVendor` or `ANDROID_ID`), the
  Google Play install referrer (Install Referrer 2.2), the Apple Ads token, the iPhone
  clipboard handoff, and the App Links and Universal Links that open the app.
- The iOS plugin brings a privacy manifest.
- `KissMyApps.revenue(amount, currency, productId:, transactionId:, event:, properties:)`
  records a payment in major units (negative for a refund) as a `purchase` (or `refund`)
  event with the reserved properties `kma_revenue`, `kma_currency`, `kma_product_id` and
  `kma_transaction_id`. A transaction ID makes the app's call and a RevenueCat or Adapty
  webhook for the same payment count once. An amount that is 0 or over 1,000,000,000
  either way, or a currency that is not three letters, sends nothing.
- The SDK string is now `kma-flutter/1.1.0`.

## 1.0.0

The first release.

- Android 5.0+ (API 21) and iOS 12+. On other platforms the SDK does nothing, so apps that
  also build for the web or desktop keep working.
- Automatic `session_started`, `app_installed`, `app_updated`, `app_opened`,
  `app_backgrounded` and `screen_viewed` events.
- `KissMyAppsObserver` records each page of a `Navigator`, `MaterialApp` or go_router.
- `track`, `screen`, `identify`, `setTraits`, `reset`, `optOut`, `optIn` and `flush`.
- An offline queue on disk (up to 1,000 events) with batching and retries with backoff.
- No dependencies besides Flutter.
