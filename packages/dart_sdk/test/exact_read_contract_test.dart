// The exact-context shortcuts keep the readiness and lifecycle errors of
// the full read.
import 'dart:async';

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
