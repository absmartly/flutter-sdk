// The exact-context shortcuts keep the readiness and lifecycle errors of
// the full read, and a hidden lookup that reinstalls keeps 2.x caching.
import 'dart:async';
import 'dart:convert';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:test/test.dart';

const int hour = 3600000;
const int anchor = 1767225600000;

class MClock extends Clock {
  MClock(this.now);
  int now;
  @override
  int millis() => now;
}

class Pub implements ContextPublisher {
  bool hang = false;
  final List<PublishEvent> events = [];
  @override
  Completer<void> publish(Context context, PublishEvent event) {
    events.add(event);
    return hang ? Completer<void>() : (Completer<void>()..complete());
  }
}

class NoProvider implements ContextDataProvider {
  @override
  Completer<ContextData> getContextData() => Completer<ContextData>();
}

Map<String, dynamic> exp(int id, String name,
        {bool switchback = true, int period = hour}) =>
    {
      'id': id,
      'name': name,
      'unitType': 'store_id',
      'iteration': 1,
      'seedHi': -5,
      'seedLo': -7,
      'split': [0.5, 0.5],
      'trafficSeedHi': 1,
      'trafficSeedLo': 2,
      'trafficSplit': [0.0, 1.0],
      'fullOnVariant': 0,
      'applications': [
        {'name': 'website'}
      ],
      'variants': [
        {'name': 'A', 'config': '{"sb.arm":0}'},
        {'name': 'B', 'config': '{"sb.arm":1}'}
      ],
      'audienceStrict': false,
      'audience': null,
      if (switchback) ...{
        'randomizationType': 'switchback',
        'switchbackClusters': {'store_id': 'store_key'},
        'switchbackStartAt': anchor,
        'switchbackPeriodMs': period,
        'switchbackDesignType': 'balanced_block',
      }
    };

ContextData dataOf(List<Map<String, dynamic>> e) =>
    ContextData.fromMap({'experiments': e});

ExperimentVariables evOf(Experiment e) => ExperimentVariables()
  ..data = e
  ..variables = [
    for (final v in e.variants) jsonDecode(v.config!) as Map<String, dynamic>
  ];

class Hooked extends Context {
  Hooked(Clock c, ContextConfig cfg, ContextData d, Pub pub)
      : super(
            c,
            cfg,
            Completer<ContextData>()..complete(d),
            NoProvider(),
            pub,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);
  ExperimentVariables? Function(String, ExperimentVariables? Function())? hook;
  @override
  ExperimentVariables? getExperiment(String n) {
    final h = hook;
    return h == null
        ? super.getExperiment(n)
        : h(n, () => super.getExperiment(n));
  }
}

void main() {
  for (final state in ['closed', 'closing']) {
    for (final api in ['getTreatment', 'peekTreatment']) {
      test('a warm exposed slot of a factory context: $api throws when $state',
          () async {
        final config = ContextConfig.create()..setPublishDelay(-1);
        config.setUnit('store_id', 'u1');
        final pub = Pub();
        final ctx = Context.create(
            MClock(anchor),
            config,
            Completer<ContextData>()
              ..complete(dataOf([exp(9, 'exp_unit', switchback: false)])),
            NoProvider(),
            pub,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);
        await ctx.waitUntilReady();
        ctx.getTreatment('exp_unit');
        if (state == 'closed') {
          await ctx.close();
        } else {
          pub.hang = true;
          ctx.track('g', null);
          unawaited(ctx.close());
        }
        final read =
            api == 'getTreatment' ? ctx.getTreatment : ctx.peekTreatment;
        expect(
            () => read('exp_unit'),
            throwsA(predicate(
                (e) => '$e' == 'Exception: ABSmartly Context is $state')));
      });
    }
  }

  // 2.2 caches the read a hidden lookup returned when a nested read reinstalled
  // meanwhile, so the next read through a served unit definition is not exposed again.
  test('a hidden lookup that reinstalls keeps its unit fallback slot',
      () async {
    final clock = MClock(anchor + 2 * hour + 1000);
    final config = ContextConfig.create()..setPublishDelay(-1);
    config.setUnit('store_id', 'u1');
    final pub = Pub();
    final ctx = Hooked(clock, config, dataOf([exp(1, 'exp_sb')]), pub);
    ctx.setAttribute('store_key', 'store-42');
    await ctx.waitUntilReady();
    ctx.setOverride('exp_sb', 1);
    final unit = Experiment.fromMap(exp(1, 'exp_sb', switchback: false));
    bool once = true;
    bool serveUnit = false;
    ctx.hook = (n, sup) {
      if (n != 'exp_sb') return sup();
      if (serveUnit) return evOf(unit);
      if (once) {
        once = false;
        ctx.overrides_.remove('exp_sb');
        ctx.peekTreatment('exp_sb');
        ctx.setData(dataOf([exp(1, 'exp_sb')]));
      }
      return null;
    };
    expect(ctx.getTreatment('exp_sb'), 1);
    ctx.setOverride('exp_sb', 1);
    serveUnit = true;
    clock.now += 7;
    expect(ctx.getTreatment('exp_sb'), 1);
    await ctx.publish();
    expect([for (final e in pub.events) ...e.exposures], hasLength(1));
  });
  for (final api in ['getTreatment', 'peekTreatment']) {
    test(
        'a warm slot of a factory context: $api throws not ready once data_ is cleared',
        () async {
      final config = ContextConfig.create()..setPublishDelay(-1);
      config.setUnit('store_id', 'u1');
      final ctx = Context.create(
          MClock(anchor),
          config,
          Completer<ContextData>()
            ..complete(dataOf([exp(9, 'exp_unit', switchback: false)])),
          NoProvider(),
          Pub(),
          DefaultVariableParser(),
          AudienceMatcher(DefaultAudienceDeserializer()),
          null);
      await ctx.waitUntilReady();
      ctx.getTreatment('exp_unit');
      ctx.data_ = null;
      final read = api == 'getTreatment' ? ctx.getTreatment : ctx.peekTreatment;
      expect(
          () => read('exp_unit'),
          throwsA(predicate(
              (e) => '$e' == 'Exception: ABSmartly Context is not yet ready')));
    });
  }
}
