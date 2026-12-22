# ABsmartly Flutter SDK

A/B Smartly SDK for Flutter and Dart. This repository contains two packages: a pure Dart SDK (`absmartly_dart`) for any Dart environment, and a Flutter SDK (`absmartly_sdk`) that wraps the Dart SDK with Flutter-specific widgets and providers.

## Packages

| Package | Description | Pub |
|---------|-------------|-----|
| [dart_sdk](packages/dart_sdk/) | Pure Dart SDK - works in any Dart environment | [![pub](https://img.shields.io/pub/v/absmartly_dart.svg)](https://pub.dev/packages/absmartly_dart) |
| [flutter_sdk](packages/flutter_sdk/) | Flutter SDK - includes Flutter-specific widgets and providers | [![pub](https://img.shields.io/pub/v/absmartly_sdk.svg)](https://pub.dev/packages/absmartly_sdk) |

### Which Package Should I Use?

- **Flutter apps**: Use `absmartly_sdk` (the Flutter package) for widgets and provider support
- **Dart CLI/Server**: Use `absmartly_dart` (the pure Dart package)
- **Package authors**: Depend on `absmartly_dart` for maximum compatibility

## Compatibility

The A/B Smartly Flutter SDK is compatible with:

- **Dart**: Version 3.4.0 and later (the package constraint says 2.18.6, but its dependencies, such as `crypto ^3.0.6`, need Dart 3.4)
- **Flutter**: Version 3.22.0 and later

## Installation

### Flutter SDK

Add the following to your `pubspec.yaml`:

```yaml
dependencies:
  absmartly_sdk: ^3.0.0
```

### Dart SDK (pure Dart, no Flutter dependency)

```yaml
dependencies:
  absmartly_dart: ^3.0.0
```

Then run:

```bash
flutter pub get
# or for pure Dart:
dart pub get
```

### Upgrading from 2.1

2.2.0 keeps the 2.1 API: code written for `absmartly_sdk` 2.1 compiles unchanged, including deep imports such as `package:absmartly_sdk/context.dart`; `absmartly_sdk.dart` exports the same names as in 2.1. New code imports `package:absmartly_sdk/absmartly.dart`, which exports the whole API (`ClientConfig`, `ContextConfig`, `Treatment`, …). A few observable behaviours follow the cross-SDK contract now; see the [CHANGELOG](CHANGELOG.md) under **Changed** for who is affected (the versioned `X-Agent`, `ruleOverride` in exposures, `application`/`environment` in audiences, headers on the context fetch, audience re-evaluation after `setAttribute`).

**Flutter Web:** 2.2.0 assigns web units the same variants as native apps and the other ABsmartly SDKs (numeric UIDs above 2^53 can still differ because the web rounds them through a double; see the CHANGELOG). 2.1 computed a different variant for most units on the web, so most existing web users move to a new variant once and are exposed again. See **Breaking for Flutter Web** in the [CHANGELOG](CHANGELOG.md).

To use a numeric unit UID, pass the number to `setUnit`; `getUnit`/`getUnits` still return strings, and `getUnitValue`/`getUnitValues` return the value as set (a `ContextConfig.getUnits` override that returns a copy reports it as a string).

## Getting Started

### Initialization (Dart SDK)

This example assumes an API Key, an Application, and an Environment have been created in the A/B Smartly web console.

```dart
import 'package:absmartly_dart/absmartly_dart.dart';

void main() async {
  final clientConfig = ClientConfig()
    ..setEndpoint("https://your-company.absmartly.io/v1")
    ..setAPIKey("YOUR_API_KEY")
    ..setApplication("website")
    ..setEnvironment("development");

  final sdkConfig = ABSmartlyConfig.create()
    ..setClient(Client.create(clientConfig));

  final sdk = ABSmartly(sdkConfig);
}
```

### Initialization (Flutter SDK with ABSmartlyProvider)

The recommended approach for Flutter apps is to wrap your application with `ABSmartlyProvider`, which manages the SDK lifecycle and makes the context available throughout the widget tree.

#### Simple Setup with ABSmartlyProvider.create

```dart
import 'package:flutter/material.dart';
import 'package:absmartly_sdk/absmartly.dart';

void main() {
  runApp(
    ABSmartlyProvider.create(
      endpoint: "https://your-company.absmartly.io/v1",
      apiKey: "YOUR_API_KEY",
      environment: "production",
      application: "my_flutter_app",
      units: {"user_id": "12345"},
      child: const MyApp(),
    ),
  );
}
```

#### Alternative: Setup with Pre-created SDK and Context

```dart
import 'package:flutter/material.dart';
import 'package:absmartly_sdk/absmartly.dart';

void main() async {
  final clientConfig = ClientConfig()
    ..setEndpoint("https://your-company.absmartly.io/v1")
    ..setAPIKey("YOUR_API_KEY")
    ..setApplication("my_flutter_app")
    ..setEnvironment("production");

  final sdkConfig = ABSmartlyConfig.create()
    ..setClient(Client.create(clientConfig));

  final sdk = ABSmartly(sdkConfig);

  final contextConfig = ContextConfig.create()
    ..setUnit("user_id", "12345");

  final context = sdk.createContext(contextConfig);

  runApp(
    ABSmartlyProvider(
      sdk: sdk,
      context: context,
      child: const MyApp(),
    ),
  );
}
```

**SDK Options**

| Config      | Type     | Required? |   Default   | Description                                                                                                                                                                 |
| :---------- | :------- | :-------: | :---------: | :-------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| endpoint    | `String` |  &#9989;  | `undefined` | The URL to your API endpoint. Most commonly `"your-company.absmartly.io"`                                                                                                   |
| apiKey      | `String` |  &#9989;  | `undefined` | Your API key which can be found on the Web Console.                                                                                                                         |
| environment | `String` |  &#9989;  | `undefined` | The environment of the platform where the SDK is installed. Environments are created on the Web Console and should match the available environments in your infrastructure. |
| application | `String` |  &#9989;  | `undefined` | The name of the application where the SDK is installed. Applications are created on the Web Console and should match the applications where your experiments will be running.|

**ABSmartlyProvider Options**

| Config                 | Type               | Required? | Default                        | Description                                                     |
| :--------------------- | :----------------- | :-------: | :----------------------------- | :-------------------------------------------------------------- |
| defaultLoadingBehavior | `LoadingBehavior`  | &#10060;  | `LoadingBehavior.placeholder`  | How Treatment widgets behave while the context is loading.      |
| readyTimeout           | `Duration`         | &#10060;  | `Duration(seconds: 3)`         | Timeout before falling back to control variant.                 |

**LoadingBehavior Values**

| Value         | Description                                                                                   |
| :------------ | :-------------------------------------------------------------------------------------------- |
| `placeholder` | Show empty SizedBox while loading, fall back to control variant after the readyTimeout elapses. |
| `control`     | Show the control variant (0) immediately while loading.                                        |

## Creating a New Context

### Synchronously

```dart
final contextConfig = ContextConfig.create()
  ..setUnit("session_id", "5ebf06d8cb5d8137290c4abb64155584fbdb64d8");

final context = sdk.createContext(contextConfig);
context.waitUntilReady();
```

### Asynchronously

```dart
final contextConfig = ContextConfig.create()
  ..setUnit("session_id", "5ebf06d8cb5d8137290c4abb64155584fbdb64d8");

final context = await sdk.createContext(contextConfig).waitUntilReady();
```

### With Pre-fetched Data

When doing full-stack experimentation with A/B Smartly, we recommend creating a context only once on the server-side. Creating a context involves a round-trip to the A/B Smartly event collector. You can avoid repeating the round-trip on the client-side by passing the pre-fetched data directly.

```dart
final contextConfig = ContextConfig.create()
  ..setUnit("session_id", "5ebf06d8cb5d8137290c4abb64155584fbdb64d8");

final context = await sdk.createContext(contextConfig).waitUntilReady();

final anotherContextConfig = ContextConfig.create()
  ..setUnit("session_id", "another_user_session_id");

final anotherContext = sdk.createContextWith(anotherContextConfig, context.getData());
assert(anotherContext.isReady()); // no need to wait
```

### Refreshing the Context with Fresh Experiment Data

For long-running contexts, the context is usually created once when the application is first started. However, any experiments being tracked in your production code, but started after the context was created, will not be triggered. To mitigate this, use the `setRefreshInterval()` method on the context config.

```dart
final contextConfig = ContextConfig.create()
  ..setUnit("session_id", "5ebf06d8cb5d8137290c4abb64155584fbdb64d8")
  ..setRefreshInterval(4 * 60 * 60 * 1000); // every 4 hours
```

Alternatively, the `refresh()` method can be called manually. The `refresh()` method pulls updated experiment data from the A/B Smartly collector and will trigger recently started experiments when `getTreatment()` is called again.

```dart
await context.refresh();
```

### Setting Extra Units

You can add additional units to a context by calling the `setUnit()` or `setUnits()` methods. These methods may be used, for example, when a user logs in to your application and you want to use the new unit type in the context.

Please note, you cannot override an already set unit type as that would be a change of identity and would throw an exception. In this case, you must create a new context instead. The `setUnit()` and `setUnits()` methods can be called before the context is ready. A unit linked by a switchback experiment's cluster map must be set before that experiment is first read; see the caller constraint under **Switchback Experiments**.

```dart
context.setUnit("db_user_id", "1000013");

context.setUnits({
  "db_user_id": "1000013",
});
```

## Basic Usage

### Selecting a Treatment

```dart
final treatment = context.getTreatment("exp_test_experiment");
if (treatment == 0) {
  // user is in control group (variant 0)
} else {
  // user is in treatment group
}
```

### Treatment Variables

```dart
final buttonColor = context.getVariableValue("button_color", "red");
```

### Peek at Treatment Variants

Although generally not recommended, it is sometimes necessary to peek at a treatment or variable without triggering an exposure. The A/B Smartly SDK provides `peekTreatment()` and `peekVariableValue()` methods for that.

```dart
final variant = context.peekTreatment("exp_test_experiment");
```

#### Peeking at Variables

```dart
final value = context.peekVariableValue("button_color", "red");
```

### Overriding Treatment Variants

During development, for example, it is useful to force a treatment for an experiment. This can be achieved with the `setOverride()` and/or `setOverrides()` methods. These methods can be called before the context is ready.

```dart
context.setOverride("exp_test_experiment", 1);

context.setOverrides({
  "exp_test_experiment": 1,
  "exp_another_experiment": 0,
});
```

## Advanced

### Context Attributes

Attributes are used to pass meta-data about the user and/or the request. They can be used later in the Web Console to create segments or audiences. They can be set using the `setAttribute()` or `setAttributes()` methods, before or after the context is ready.

```dart
context.setAttribute("user_agent", "flutter");

context.setAttributes({
  "customer_age": "new_customer",
  "app_version": "2.1.0",
});
```

### Holdouts

A holdout keeps a share of units out of a group of experiments. The context payload lists the holdouts, and each experiment names the ones that cover it. The SDK resolves them for you; there is no API to call.

- A covered unit is hashed into one of the holdout's arms, using the covered experiment's unit type.
- In a 2-arm holdout, arm 0 holds the unit out. In a 3-arm holdout, arm 0 holds the unit out of every covered experiment, and arm 1 holds it out of covered experiments that are not full-on. The arm count comes from the holdout's split.
- A held-out unit gets variant 0 (control values, including variable values) for the experiment, and the experiment publishes no exposure of its own. When a unit is covered by several holdouts, any one of them holding it out is enough.
- Each holdout publishes its own exposure, once per unit type, the first time a covered experiment is read with `getTreatment` or `getVariableValue`. Peek methods publish nothing.
- `setOverride` and a matching assignment rule win over a holdout. The holdout's exposure is still published.
- A unit's arm is kept until the holdout's iteration changes.

### Switchback Experiments

A switchback experiment (`randomizationType: "switchback"` in the context payload) is randomized over *clusters* and time instead of over units. The cluster is the value of a context attribute, for example a store's region, and the cluster's variant changes on a fixed time grid. Every unit in the same cluster sees the same variant within a period. The SDK serves it the way the ABsmartly Collector does; there is no API to call.

- `switchbackClusters` maps unit types to attribute paths, in the order the payload lists them. For each linked unit type set on the context, the SDK reads the attribute at its path (`geo/city`, `items/0/city`, a quoted segment `'a/b'` is a literal key; a `.` makes the path unreadable). The first unit with a value serves the experiment, and that value is the cluster key. Exposures are published under that unit.
- A cluster value is a non-empty string as-is, or a whole-number integer as its decimal text (`17` keys the cluster `"17"`). Floating-point numbers (including `3.0`), booleans, maps, lists, empty strings and `null` give no value. **On the web** (Flutter web, `dart2js`) `3.0` and `3` are the same number, so `3.0` keys the cluster `"3"` there. The key is the number as it is published, so on the web a number published in float form (`-0.0`, `1e+21`) gives no value.
- Only attributes you set with `setAttribute` are read, and only those set at or before the moment of the call. The configured application and environment names are not cluster sources. The Collector, though, fills a missing or null `application`, `application_version` or `environment` attribute from the request, so if a cluster path reads one of them, set it explicitly with its value (do not leave it unset or null).
- No linked unit set: the experiment does not apply. No value, two units with different values, or a value outside `switchbackClusterValues`: control (variant 0), and nothing is published. Only `setOverride` still applies.
- Otherwise the usual order applies: `setOverride`, assignment rules (a `split` rule hashes the serving unit), a strict audience mismatch, full-on, then traffic (on the serving unit) and `setCustomAssignment`, then the period's draw. Before `switchbackStartAt`, or when the schedule cannot be served, the draw gives control and publishes nothing. Holdouts never apply to a switchback.
- Each retained period slot is exposed once, the first time it is read with `getTreatment` or `getVariableValue`. Revalidation (for example a changed audience or traffic) can replace a slot and expose again, and re-entering an evicted period can expose again. At most two periods plus a pre-start slot are kept. The cluster is read once per period slot, so a `setAttribute` later in the period takes effect in the next one. The exposure is stamped with the time of the exposing read, as in the Java SDK, unless an attribute set since the slot read its cluster would make the Collector re-read another cluster at that time; then it carries the time the cluster was read, so the Collector records it under the cluster that was served. This cannot help when the change is a newly set unit (units carry no timestamp) or an attribute set in the same millisecond as the read.
- **Caller constraint:** set every unit a switchback's `switchbackClusters` links, and its cluster attribute, before the first read of the experiment, and keep them stable; keep the device clock monotonic within a period. The Collector re-reads the cluster from the units and attributes in the publish request, at the exposure's time, and the request carries the context's units when it is published, not when the exposure was queued (as in the Java SDK). A linked unit added later (for example a `user_id` set at login), a cluster attribute changed during a period, or a clock that goes back to before the cluster was read can leave an exposure the Collector records under another cluster or does not record at all. If a unit only becomes known at login, create a new context for the logged-in user (in Flutter, `resetContext`, which first waits for the old context to close and so fails if its final publish fails) instead of adding the unit. Waiting for `publish()` before `setUnit` is not enough on its own: it covers the batch it sent, not reads made while that batch was being delivered, and a failed batch is resent with the units set by then.
- The serving unit's UID is hashed for the traffic draw and a `split` rule like any unit UID, so the numeric-UID caveat under **Flutter Web** above applies: pass an integer UID above 2^53 as a string when it must bucket the same in every SDK.
- **Serial reads with a custom lookup in the Flutter and Dart SDKs:** once a name has been served as a switchback, its unit, pre-anchor, per-period and hidden (`getExperiment` returned `null`) results are kept apart. Alternating between them exposes each once while the installed definition stays the same; installing an equivalent definition, even inside the lookup, counts as the same. Each kind holds one definition at a time, so a lookup that alternates two different switchbacks, or two different unit experiments, under one name exposes them again. A hidden fallback lasts until the next visible read and never serves as a unit decision. Replacing the installed definition allows fresh exposures.
- **Re-entrant reads from app callbacks:** a read your code makes while another read is still running (for example a `peekTreatment` from inside a `getExperiment`, `getAssignment` or `getUnitHash` override, or from an event logger) is served, but the read that follows it has no consistency guarantee: it may return either definition's decision, and may or may not queue an exposure, but never exposes a decision already exposed again. Read outside the callback when the result matters. This extends the treatment/variable pairing scope under **TreatmentBuilder Widget**, which already excludes such reads.
- Exposures and the publish payload have no new fields. Attributes are published with their timestamps as before, because the Collector re-reads the cluster from them.

The switchback fields are available on `Experiment` (`randomizationType`, `switchbackClusters`, `switchbackStartAt`, `switchbackPeriodMs`, ...). Releases before this one ignore them and serve a switchback experiment as a sticky unit experiment, so upgrade every SDK that serves switchback experiments.

### Custom Assignments

Sometimes it may be necessary to override the automatic selection of a variant. For example, if you wish to have your variant chosen based on data from an API call. This can be accomplished using the `setCustomAssignment()` method.

```dart
context.setCustomAssignment("exp_test_experiment", 1);

context.setCustomAssignments({
  "exp_test_experiment": 1,
});
```

### Tracking Goals

Goals are created in the A/B Smartly web console.

```dart
context.track("payment", {
  "item_count": 1,
  "total_amount": 1999.99,
});
```

### Publishing Pending Data

Sometimes it is necessary to ensure all events have been published to the A/B Smartly collector, before proceeding. You can explicitly call the `publish()` method.

```dart
await context.publish();
```

### Finalizing

The `close()` method will ensure all events have been published to the A/B Smartly collector, like `publish()`, and will also "seal" the context, throwing an error if any method that could generate an event is called.

```dart
await context.close();
```

### Using a Custom Event Logger

The A/B Smartly SDK can be instantiated with an event logger used for all contexts. In addition, an event logger can be specified when creating a particular context, in the `ContextConfig`.

```dart
class CustomEventLogger implements ContextEventLogger {
  @override
  void handleEvent(Context context, EventType event, dynamic data) {
    switch (event) {
      case EventType.exposure:
        final Exposure exposure = data;
        print("exposed to experiment ${exposure.name}");
        break;
      case EventType.goal:
        final GoalAchievement goal = data;
        print("goal tracked: ${goal.name}");
        break;
      case EventType.error:
        print("error: $data");
        break;
      case EventType.publish:
      case EventType.ready:
      case EventType.refresh:
      case EventType.close:
        break;
    }
  }
}
```

```dart
final contextConfig = ContextConfig.create()
  ..setUnit("session_id", "5ebf06d8cb5d8137290c4abb64155584fbdb64d8")
  ..setContextEventLogger(CustomEventLogger());
```

**Event Types**

| Event      | When                                                     | Data                                          |
| ---------- | -------------------------------------------------------- | --------------------------------------------- |
| `error`    | `Context` receives an error                              | Error object thrown                           |
| `ready`    | `Context` turns ready                                    | Data used to initialize the context           |
| `refresh`  | `Context.refresh()` method succeeds                      | Data used to refresh the context              |
| `publish`  | `Context.publish()` method succeeds                      | Data sent to the A/B Smartly event collector  |
| `exposure` | `Context.getTreatment()` method succeeds on first exposure | Exposure data enqueued for publishing       |
| `goal`     | `Context.track()` method succeeds                        | Goal data enqueued for publishing             |
| `close`    | `Context.close()` method succeeds the first time         | undefined                                     |

## Flutter Widgets

The Flutter SDK provides declarative widgets for working with experiments in your widget tree.

### Treatment Widget

The `Treatment` widget renders different widgets based on the assigned variant. Pass a map of variant indices to widgets.

```dart
Treatment(
  name: "exp_checkout_button",
  variants: {
    0: const OldCheckoutButton(),
    1: const NewCheckoutButton(),
  },
)
```

You can provide an optional loading widget to show while the context is being fetched:

```dart
Treatment(
  name: "exp_checkout_button",
  loading: const CircularProgressIndicator(),
  variants: {
    0: const OldCheckoutButton(),
    1: const NewCheckoutButton(),
  },
)
```

### TreatmentBuilder Widget

The `TreatmentBuilder` widget provides the variant number and all experiment variables to a builder callback, giving you more flexibility than `Treatment`.

```dart
TreatmentBuilder(
  name: "exp_price_experiment",
  builder: (context, variant, variables) {
    final price = variables["price"] ?? 9.99;
    return PriceTag(
      price: price,
      highlighted: variant == 1,
    );
  },
)
```

`variant` and `variables` come from the same resolution, so they never span a switchback period boundary. On a custom `Context` whose `getTreatment` override reads more than once, the pair comes from one of the override's own direct reads, never from a read made in the SDK's callbacks or the context's own overridden methods (event logger, publisher, data provider, overridden `Context` methods). Code inside objects your app passes to public SDK methods (`Assignment` getters, overridden field accessors, `experimentMatches` arguments) is outside that guarantee; the Java SDK makes no pairing guarantee at all.

### TreatmentSwitch Widget

The `TreatmentSwitch` widget works with `TreatmentVariant` children, similar to a switch statement. Variants can be specified as integers or letters (`'A'`, `'B'`, `'C'`).

```dart
TreatmentSwitch(
  name: "exp_hero_experiment",
  children: [
    TreatmentVariant(variant: 0, child: const ClassicHero()),
    TreatmentVariant(variant: 1, child: const ModernHero()),
    TreatmentVariant(variant: "C", child: const MinimalHero()),
  ],
)
```

### VariableValue Widget

The `VariableValue` widget provides a type-safe way to access experiment variable values and build UI from them.

```dart
VariableValue<String>(
  name: "button_text",
  defaultValue: "Click me",
  builder: (value) => ElevatedButton(
    onPressed: () {},
    child: Text(value),
  ),
)
```

### Accessing the Context from Widgets

Use `ABSmartlyProvider.of(context)` to access the SDK and context from anywhere in the widget tree.

```dart
class MyWidget extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final absmartly = ABSmartlyProvider.of(context);
    final ctx = absmartly.context;

    return ElevatedButton(
      onPressed: () {
        ctx.track("button_clicked", {"page": "home"});
      },
      child: const Text("Track Event"),
    );
  }
}
```

### Resetting the Context

When a user's identity changes (for example, after login), reset the context with new units:

```dart
final absmartly = ABSmartlyProvider.of(context, listen: false);

await absmartly.resetContext(units: {"user_id": "new_user_id"});
```

## About A/B Smartly

**A/B Smartly** is the leading provider of state-of-the-art, on-premises, full-stack experimentation platforms for engineering and product teams that want to confidently deploy features as fast as they can develop them. A/B Smartly's real-time analytics helps engineering and product teams ensure that new features will improve the customer experience without breaking or degrading performance and/or business metrics.

### Have a look at our growing list of clients and SDKs:
- [JavaScript SDK](https://www.github.com/absmartly/javascript-sdk)
- [React SDK](https://www.github.com/absmartly/react-sdk)
- [Vue2 SDK](https://www.github.com/absmartly/vue2-sdk)
- [Vue3 SDK](https://www.github.com/absmartly/vue3-sdk)
- [Java SDK](https://www.github.com/absmartly/java-sdk)
- [Android SDK](https://www.github.com/absmartly/android-sdk)
- [Swift SDK](https://www.github.com/absmartly/swift-sdk)
- [Dart SDK](https://www.github.com/absmartly/dart-sdk)
- [Flutter SDK](https://www.github.com/absmartly/flutter-sdk) (this package)
- [PHP SDK](https://www.github.com/absmartly/php-sdk)
- [Python3 SDK](https://www.github.com/absmartly/python3-sdk)
- [Go SDK](https://www.github.com/absmartly/go-sdk)
- [Ruby SDK](https://www.github.com/absmartly/ruby-sdk)
- [.NET SDK](https://www.github.com/absmartly/dotnet-sdk)
- [Rust SDK](https://www.github.com/absmartly/rust-sdk)
