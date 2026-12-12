import 'dart:async';

import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:absmartly_sdk/absmartly.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _experiment(int id, String name, int price) => {
      'id': id,
      'name': name,
      'unitType': 'user_id',
      'iteration': 1,
      'seedHi': 0,
      'seedLo': 0,
      'split': [0.5, 0.5],
      'trafficSeedHi': 0,
      'trafficSeedLo': 0,
      'trafficSplit': [0.0, 1.0],
      'fullOnVariant': 1,
      'applications': [
        {'name': 'test-app'}
      ],
      'variants': [
        {'name': 'A', 'config': null},
        {'name': 'B', 'config': '{"price":$price}'},
      ],
    };

class _BoundaryClock extends Clock {
  static const int anchor = 1767225600000;
  static const int hour = 3600000;
  int now = anchor;
  int? nextRead;
  // Readings returned, in order, before [nextRead] and [now].
  final List<int> reads = [];

  @override
  int millis() {
    if (reads.isNotEmpty) {
      return reads.removeAt(0);
    }
    final next = nextRead;
    nextRead = null;
    return next ?? now;
  }
}

class _Publisher implements ContextPublisher {
  final events = <PublishEvent>[];
  @override
  Completer<void> publish(Context context, PublishEvent event) {
    events.add(event);
    return Completer<void>()..complete();
  }
}

class _DataProvider implements ContextDataProvider {
  @override
  Completer<ContextData> getContextData() => Completer<ContextData>();
}

// A customer subclass that inherits the SDK's read methods.
class _InheritingContext extends Context {
  _InheritingContext(Clock clock, ContextConfig config, ContextData data,
      ContextPublisher publisher)
      : super(
            clock,
            config,
            Completer<ContextData>()..complete(data),
            _DataProvider(),
            publisher,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);
}

// Reads another experiment through the SDK, then its own one twice; the
// test's clock crosses a period boundary between its two own reads.
class _TwoReadContext extends _InheritingContext {
  _TwoReadContext(Clock clock, ContextConfig config, ContextData data,
      ContextPublisher publisher)
      : super(clock, config, data, publisher);

  @override
  int getTreatment(String experimentName) {
    super.getTreatment('other');
    final int variant = super.getTreatment(experimentName);
    super.getTreatment(experimentName);
    return variant;
  }
}

// Reads its own experiment through the SDK twice and returns the second
// read; the test's clock crosses a period boundary between them.
class _SecondReadContext extends _InheritingContext {
  _SecondReadContext(Clock clock, ContextConfig config, ContextData data,
      ContextPublisher publisher)
      : super(clock, config, data, publisher);

  @override
  int getTreatment(String experimentName) {
    super.getTreatment(experimentName);
    return super.getTreatment(experimentName);
  }
}

// A customer subclass that overrides getTreatment.
class _OverridingContext extends Context {
  _OverridingContext(ContextData data)
      : super(
            Clock.fixed(1620000000000),
            ContextConfig.create(publishDelay: -1)..setUnit('user_id', '12345'),
            Completer<ContextData>()..complete(data),
            _DataProvider(),
            _Publisher(),
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);

  @override
  int getTreatment(String experimentName) => 7;
}

// A class that implements Context and answers every other member with null.
// The SDK's library-private capture fields are never forwarded to its
// noSuchMethod, so TreatmentBuilder falls back to its public reads.
class _LenientContext implements Context {
  @override
  bool isReady() => true;

  @override
  bool isFailed() => false;

  @override
  int getTreatment(String experimentName) => 1;

  @override
  Assignment getAssignment(String experimentName) =>
      Assignment()..variables = {'price': 20};

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  testWidgets('TreatmentBuilder reads variables from the named experiment',
      (tester) async {
    final client = Client.create(ClientConfig()
      ..setEndpoint('https://test.absmartly.io/v1')
      ..setAPIKey('test-api-key')
      ..setApplication('test-app')
      ..setEnvironment('development'));
    final sdk = ABSmartly(ABSmartlyConfig.create()..setClient(client));
    final context = sdk.createContextWith(
        ContextConfig.create(publishDelay: -1)..setUnit('user_id', '12345'),
        ContextData.fromMap({
          'experiments': [
            _experiment(1, 'exp_a', 10),
            _experiment(2, 'exp_b', 20),
          ]
        }));

    Map<String, dynamic>? captured;
    await tester.pumpWidget(ABSmartlyProvider(
      sdk: sdk,
      context: context,
      child: TreatmentBuilder(
        name: 'exp_b',
        builder: (context, variant, variables) {
          captured = variables;
          return Text('$variant', textDirection: TextDirection.ltr);
        },
      ),
    ));
    await tester.pump();

    expect(find.text('1'), findsOneWidget);
    expect(captured, equals({'price': 20}));
  });
  for (final kind in ['base', 'inheriting', 'two reads', 'second read']) {
    testWidgets(
        'TreatmentBuilder pairs variant and variables at a period boundary'
        '${kind == 'base' ? '' : ' for a $kind Context subclass'}',
        (tester) async {
      final clock = _BoundaryClock();
      final publisher = _Publisher();
      final map = _experiment(1, 'sb', 1)
        ..addAll({
          'seedHi': -5,
          'seedLo': -7,
          'fullOnVariant': 0,
          'randomizationType': 'switchback',
          'switchbackClusters': {'user_id': 'city'},
          'switchbackStartAt': _BoundaryClock.anchor,
          'switchbackPeriodMs': _BoundaryClock.hour,
          'variants': [
            {'name': 'A', 'config': '{"price":0}'},
            {'name': 'B', 'config': '{"price":1}'},
          ],
        });
      final config = ContextConfig.create(publishDelay: -1)
        ..setUnit('user_id', 'u1');
      final data = ContextData.fromMap({
        'experiments': [map]
      });
      final Context context = kind == 'inheriting'
          ? _InheritingContext(clock, config, data, publisher)
          : kind == 'two reads'
              ? _TwoReadContext(clock, config, data, publisher)
              : kind == 'second read'
                  ? _SecondReadContext(clock, config, data, publisher)
                  : Context.create(
                      clock,
                      config,
                      Completer<ContextData>()..complete(data),
                      _DataProvider(),
                      publisher,
                      DefaultVariableParser(),
                      AudienceMatcher(DefaultAudienceDeserializer()),
                      null);
      context.setAttribute('city', 'store-42');
      await context.waitUntilReady();
      clock.now = _BoundaryClock.anchor + _BoundaryClock.hour;
      if (kind == 'two reads') {
        clock.reads.addAll([clock.now - 1, clock.now - 1]);
      } else if (kind == 'second read') {
        clock.reads.add(clock.now - 1);
      } else {
        clock.nextRead = clock.now - 1;
      }
      final sdk = ABSmartly(ABSmartlyConfig.create()
        ..setClient(Client.create(ClientConfig()
          ..setEndpoint('https://test.absmartly.io/v1')
          ..setAPIKey('test-api-key')
          ..setApplication('test-app')
          ..setEnvironment('development'))));
      int? renderedVariant;
      Map<String, dynamic>? renderedVariables;
      await tester.pumpWidget(ABSmartlyProvider(
        sdk: sdk,
        context: context,
        child: TreatmentBuilder(
          name: 'sb',
          builder: (_, variant, variables) {
            renderedVariant = variant;
            renderedVariables = variables;
            return const SizedBox();
          },
        ),
      ));
      await tester.pump();
      // The second read lands in the next period, whose variant is 1.
      expect(renderedVariant, kind == 'second read' ? 1 : 0);
      expect(renderedVariables, {'price': renderedVariant});
      await context.publish();
      expect(
          publisher.events.single.exposures
              .where((exposure) => exposure.name == 'sb')
              .map((exposure) => exposure.variant),
          contains(renderedVariant));
    });
  }
  testWidgets(
      'TreatmentBuilder reads a customer Context subclass through its API',
      (tester) async {
    final sdk = ABSmartly(ABSmartlyConfig.create()
      ..setClient(Client.create(ClientConfig()
        ..setEndpoint('https://test.absmartly.io/v1')
        ..setAPIKey('test-api-key')
        ..setApplication('test-app')
        ..setEnvironment('development'))));
    final context = _OverridingContext(ContextData.fromMap({
      'experiments': [_experiment(2, 'exp_b', 20)]
    }));
    await context.waitUntilReady();
    int? renderedVariant;
    Map<String, dynamic>? renderedVariables;
    await tester.pumpWidget(ABSmartlyProvider(
      sdk: sdk,
      context: context,
      child: TreatmentBuilder(
        name: 'exp_b',
        builder: (_, variant, variables) {
          renderedVariant = variant;
          renderedVariables = variables;
          return const SizedBox();
        },
      ),
    ));
    await tester.pump();
    expect(renderedVariant, 7);
    expect(renderedVariables, {'price': 20});
  });

  testWidgets(
      'TreatmentBuilder reads a Context whose noSuchMethod returns null '
      'through its API', (tester) async {
    final sdk = ABSmartly(ABSmartlyConfig.create()
      ..setClient(Client.create(ClientConfig()
        ..setEndpoint('https://test.absmartly.io/v1')
        ..setAPIKey('test-api-key')
        ..setApplication('test-app')
        ..setEnvironment('development'))));
    int? renderedVariant;
    Map<String, dynamic>? renderedVariables;
    await tester.pumpWidget(ABSmartlyProvider(
      sdk: sdk,
      context: _LenientContext(),
      child: TreatmentBuilder(
        name: 'exp_b',
        builder: (_, variant, variables) {
          renderedVariant = variant;
          renderedVariables = variables;
          return const SizedBox();
        },
      ),
    ));
    await tester.pump();
    expect(renderedVariant, 1);
    expect(renderedVariables, {'price': 20});
  });
}
