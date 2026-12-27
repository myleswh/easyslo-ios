# EasySLO for iOS

Measure the success rate of operations such as checkout and sign-in in native Swift apps. EasySLO queues outcomes in SQLite and retries delivery automatically. Supports iOS 13+ and Swift 5.9+.

## Install

In Xcode, choose **File → Add Package Dependencies**, enter `https://github.com/myleswh/easyslo-ios.git`, select version **0.1.3** or later in the 0.1 series, and add the **EasySLO** product to your app target. In a Swift package manifest, add the dependency and link its product to the target that uses it.

```swift
.package(url: "https://github.com/myleswh/easyslo-ios.git", .upToNextMinor(from: "0.1.3"))
```

```swift
.product(name: "EasySLO", package: "easyslo-ios")
```

## Start EasySLO asynchronously

Create an ingestion key in [EasySLO Setup](https://easyslo.com/?view=setup&sdk=ios) and supply it through your app configuration. Call `EasySlo.initialize` once in your existing app delegate or SwiftUI app initializer, then continue rendering the app immediately. The method returns after scheduling local setup on the SDK worker. App launch, splash screens, and first-screen loading can proceed independently of SDK readiness or network availability.

```swift
import EasySLO

// In your existing app delegate or SwiftUI App initializer.
EasySlo.initialize("YOUR_SDK_KEY")
// Continue the existing launch flow immediately.
```

Reports submitted after initialization is scheduled are processed in order on the worker. Calls made before a session is active appear in `callsBeforeInitialization`. Inspect `initializationErrors` through `await EasySlo.diagnostics()` from a debug action or test after startup.

## Report outcomes

Add one call to the existing terminal paths for each completed attempt. The first valid upload for a new event key creates a monitor with a 95% target you can change in the dashboard.

```swift
do {
    try await completeCheckout()
    EasySlo.success("checkout")
} catch {
    EasySlo.failure("checkout", error)
    throw error
}
```

Preserve any cancellation handling already in the app. If your HTTP client returns a failed response as a value, report it with `EasySlo.failure("checkout", statusCode: response.statusCode)`. When you have both a thrown error and its status code, pass both. HTTP 4xx and 5xx status codes take precedence over network, timeout, and other error classification.

Use stable event keys containing 1–128 ASCII letters, digits, or `_.:-`. Failure reports include the error type and up to 200 Unicode scalars from the first line of `String(describing: error)`, with whitespace normalized. Pass a non-sensitive `message:` to override that text. When URLSession already returned a buffered body approved for telemetry, use `EasySlo.failure("checkout", response: response, body: data)` to extract a message from JSON or single-line plain text. Keep secrets and personal information out of event keys and messages.

Each queue has a persisted random customer ID. Supply an opaque account ID through `initialize(_:customerId:queueNamespace:)` or `EasySlo.setCustomerId(id)`. Pass `nil` on sign-out to restore the generated ID. IDs accept 1–128 ASCII letters, digits, or `_.:@-`. Queued events retain their original IDs. Use the same queue namespace from the first release to retain queued events across SDK key rotation within one project and environment.

## Delivery and diagnostics

- The local queue survives restarts and keeps up to 10,000 events or 10 MiB for seven days. A burst can drop new reports when 1,000 reports are waiting for the worker. Reports that are still in memory when the process terminates can be lost.
- The SDK tries delivery at initialization, when the queue reaches 50 events, every 15 seconds while the app is running, and on foreground and background transitions. iOS can suspend the app before a background upload finishes.
- The SDK sends up to 50 events or 60 KiB per request to EasySLO over HTTPS, with a 15-second timeout and at most ten requests per drain. Retries respect backoff and `Retry-After`. A complete, matching acknowledgement is required to remove the delivered events.
- Call `EasySlo.flush()` to request delivery. It returns immediately. Check `await EasySlo.diagnostics()` later for accepted, pending, and retry counts, and verify the outcome in the dashboard.
- Call `EasySlo.dispose()` for explicit shutdown or test cleanup. It closes the session after previously scheduled writes and preserves queued events.

The package bundles an Apple privacy manifest. The SDK sends the reported operation outcome, timestamps, failure details, app/OS/SDK versions, and a generated or app-supplied customer ID for reliability monitoring.

## Build from source

Run `swift test` on macOS for the protocol, persistent queue, and simulated HTTP delivery tests. Build for iOS from Xcode or run `xcodebuild -scheme EasySLO -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build` from the package root.

The ingestion protocol and delivery behavior follow the EasySLO Flutter SDK. This package uses the system SQLite and URLSession libraries.
