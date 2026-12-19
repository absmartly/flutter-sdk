// Served switchbacks: removed rules stop applying at once, rule strings
// are compared by identity once seen, wrappers keep their own variables and
// the installed generation, and an injected switchback parses its rules once.
// A wrapped unit experiment is served as in 2.x while a switchback is
// installed.
import 'dart:async';
import 'dart:convert';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/internal/context_counters.dart';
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
  final List<PublishEvent> events = [];
  @override
  Completer<void> publish(Context context, PublishEvent event) {
    events.add(event);
    return Completer<void>()..complete();
  }

  List<Exposure> get exposures => [for (final e in events) ...e.exposures];
}

class NoProvider implements ContextDataProvider {
  @override
  Completer<ContextData> getContextData() => Completer<ContextData>();
}

Map<String, dynamic> sb({String? rules, Map<String, String>? clusters}) => {
      'id': 1,
      'name': 'exp_sb',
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
      if (rules != null) 'assignmentRules': rules,
      'randomizationType': 'switchback',
      'switchbackClusters': clusters ?? {'store_id': 'store_key'},
      'switchbackStartAt': anchor,
      'switchbackPeriodMs': hour,
      'switchbackDesignType': 'balanced_block',
    };

Experiment decode(Map<String, dynamic> m) =>
    Experiment.fromMap(jsonDecode(jsonEncode(m)));

class Injecting extends Context {
  Injecting(Clock c, ContextConfig cfg, Pub p)
      : super(
            c,
            cfg,
            Completer<ContextData>()..complete(ContextData()),
            NoProvider(),
            p,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);
  Experiment Function()? serve;
  @override
  ExperimentVariables? getExperiment(String n) {
    final s = serve;
    if (s != null && n == 'exp_sb') {
      final e = s();
      return ExperimentVariables()
        ..data = e
        ..variables = [
          for (final v in e.variants)
            jsonDecode(v.config ?? '{}') as Map<String, dynamic>
        ];
    }
    return super.getExperiment(n);
  }
}

class H {
  H(this.c, this.pub, this.clock);
  final Injecting c;
  final Pub pub;
  final MClock clock;
}

Future<H> make() async {
  final clock = MClock(anchor + 2 * hour + 1000);
  final cfg = ContextConfig.create()..setPublishDelay(-1);
  cfg.setUnit('store_id', 'u1');
  cfg.setUnit('device_id', 'd1');
  final pub = Pub();
  final c = Injecting(clock, cfg, pub);
  c.setAttribute('store_key', 'store-42');
  c.setAttribute('city', 'porto');
  await c.waitUntilReady();
  return H(c, pub, clock);
}

// A split rule over the serving unit: its variant depends on the seed and on
// the variant count.
const String splitRule =
    '{"rules":[{"type":"split","percentages":"50/50","environments":[],"conditions":{"value":true}}]}';
const String splitRule3 =
    '{"rules":[{"type":"split","percentages":"34/33/33","environments":[],"conditions":{"value":true}}]}';

const String always1 =
    '{"rules":[{"type":"assign","variant":1,"environments":[],"conditions":{"value":true}}]}';

// Serves exp_u through a wrapper of its installed definition's own
// Experiment, with variables of its own.
class WrappingUnit extends Context {
  WrappingUnit(Clock c, ContextConfig cfg, ContextData d, Pub p)
      : super(
            c,
            cfg,
            Completer<ContextData>()..complete(d),
            NoProvider(),
            p,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);
  @override
  ExperimentVariables? getExperiment(String n) {
    final e = super.getExperiment(n);
    if (n != 'exp_u' || e == null) return e;
    return ExperimentVariables()
      ..data = e.data
      ..variables = [
        for (int i = 0; i < e.variables.length; ++i) {'u.arm': 100 + i}
      ];
  }
}

Map<String, dynamic> unitWithRule() => {
      ...sb(rules: always1),
      'id': 9,
      'name': 'exp_u',
      'unitType': 'session_id',
      'variants': [
        {'name': 'A', 'config': '{"u.arm":0}'},
        {'name': 'B', 'config': '{"u.arm":1}'}
      ],
      'randomizationType': null,
      'switchbackClusters': null,
      'switchbackStartAt': null,
      'switchbackPeriodMs': null,
      'switchbackDesignType': null,
    };

void main() {
  // 2.x does not evaluate the rules of a unit experiment an override serves,
  // and serves the override's variables, whether or not a switchback is
  // installed.
  for (final withSwitchback in [false, true]) {
    test(
        'a wrapped installed unit experiment is read as in 2.x '
        '(switchback installed: $withSwitchback)', () async {
      final cfg = ContextConfig.create()..setPublishDelay(-1);
      cfg.setUnit('store_id', 'u1');
      cfg.setUnit('session_id', 'e791e240fcd3df7d238cfc285f475e8152fcc0ec');
      final pub = Pub();
      final c = WrappingUnit(
          MClock(anchor + 2 * hour + 1000),
          cfg,
          ContextData.fromMap(jsonDecode(jsonEncode({
            'experiments': [unitWithRule(), if (withSwitchback) sb()]
          }))),
          pub);
      c.setAttribute('store_key', 'store-42');
      await c.waitUntilReady();
      expect(c.getTreatment('exp_u'), 0);
      expect(c.getVariableValue('u.arm', -1), 100);
      await c.publish();
      expect([for (final e in pub.exposures) e.ruleOverride], [false]);
    });
  }

  test('a served copy with another unit type builds once', () async {
    final h = await make();
    h.c.setData(ContextData.fromMap({
      'experiments': [sb()]
    }));
    final e = decode(sb()..['unitType'] = 'device_id');
    h.c.serve = () => e;
    h.c.getTreatment('exp_sb');
    ContextCounters.reset();
    for (int i = 0; i < 5; ++i) {
      h.clock.now += 7;
      h.c.getTreatment('exp_sb');
    }
    expect(ContextCounters.servedGridBuilds, 0);
    await h.c.publish();
    expect(h.pub.exposures, hasLength(1));
  });

  test('a served switchback follows an edit of its start', () async {
    final h = await make();
    final e = decode(sb());
    h.c.serve = () => e;
    h.c.getTreatment('exp_sb');
    e.switchbackStartAt = anchor + 3 * hour;
    h.clock.now += 7;
    ContextCounters.reset();
    expect(h.c.getTreatment('exp_sb'), 0);
    expect(ContextCounters.servedGridBuilds, 1);
    await h.c.publish();
    expect(h.pub.exposures, hasLength(1));
  });

  test('a served switchback follows an edit of its design', () async {
    final h = await make();
    final e = decode(sb());
    h.c.serve = () => e;
    h.c.getTreatment('exp_sb');
    e.switchbackDesignType = 'unknown_design';
    h.clock.now += 7;
    ContextCounters.reset();
    h.c.getTreatment('exp_sb');
    expect(ContextCounters.servedGridBuilds, 1);
  });

  // The served allow-list is compared in order, with null apart from empty
  // (Q10): an edit of it rebuilds, an equal copy builds nothing.
  for (final edit in ['in place', 'reorder', 'null to empty', 'equal copy']) {
    test('a served switchback follows its allow-list ($edit)', () async {
      final h = await make();
      final e = decode(sb());
      e.switchbackClusterValues =
          edit == 'null to empty' ? null : ['store-42', 'store-7'];
      h.c.serve = () => e;
      expect(h.c.getTreatment('exp_sb'), isNotNull);
      switch (edit) {
        case 'in place':
          e.switchbackClusterValues![1] = 'store-8';
          break;
        case 'reorder':
          e.switchbackClusterValues = ['store-7', 'store-42'];
          break;
        case 'null to empty':
          e.switchbackClusterValues = [];
          break;
        case 'equal copy':
          e.switchbackClusterValues = ['store-42', 'store-7'];
          break;
      }
      h.clock.now += 7;
      ContextCounters.reset();
      h.c.getTreatment('exp_sb');
      expect(ContextCounters.servedGridBuilds, edit == 'equal copy' ? 0 : 1);
    });
  }

  test('an injected switchback parses its rules once', () async {
    final h = await make();
    final c = h.c, clock = h.clock;
    final served = decode(sb(rules: always1));
    c.serve = () => served;
    expect(c.getTreatment('exp_sb'), 1);
    ContextCounters.reset();
    for (int i = 0; i < 10; ++i) {
      c.setAttribute('unrelated', i);
      clock.now += 7;
      expect(c.getTreatment('exp_sb'), 1);
    }
    expect(ContextCounters.ruleParses, 0);
  });

  for (final how in ['decode', 'inPlace']) {
    test('removing served rules ($how) stops the rule win', () async {
      final h = await make();
      Experiment e = decode(sb(rules: always1));
      h.c.serve = () => e;
      expect(h.c.getTreatment('exp_sb'), 1);
      if (how == 'decode') {
        e = decode(sb());
      } else {
        e.assignmentRules = null;
      }
      h.clock.now += 7;
      expect(h.c.getTreatment('exp_sb'), 0);
      expect(h.c.peekTreatment('exp_sb'), 0);
      await h.c.publish();
      expect([for (final x in h.pub.exposures) x.ruleOverride], [true, false]);
    });
  }

  test('four alternating equal served copies compare by identity', () async {
    final h = await make();
    final rules = '{"rules":[{"type":"assign","variant":1,"environments":[],'
        '"conditions":{"eq":[{"var":"never"},{"value":"x"}]}}]}';
    final pool = [for (int i = 0; i < 4; ++i) decode(sb(rules: rules))];
    int turn = 0;
    h.c.serve = () => pool[(turn++) % 4];
    for (int i = 0; i < 8; ++i) {
      h.c.getTreatment('exp_sb');
    }
    ContextCounters.reset();
    for (int i = 0; i < 20; ++i) {
      h.clock.now += 1;
      h.c.getTreatment('exp_sb');
    }
    expect(ContextCounters.servedRuleComparisons, 0);
  });

  test('a cluster edit with identical rules rebuilds', () async {
    final h = await make();
    final e = decode(sb(rules: always1));
    final m = <String, String?>{'store_id': 'store_key'};
    e.switchbackClusters = m;
    h.c.serve = () => e;
    h.c.getTreatment('exp_sb');
    m['store_id'] = 'city';
    ContextCounters.reset();
    h.clock.now += 7;
    h.c.getTreatment('exp_sb');
    expect(ContextCounters.servedGridBuilds, 1);
  });

  test('alternating wrapped/unwrapped reads expose once', () async {
    final clock = MClock(anchor + 2 * hour + 1000);
    final cfg = ContextConfig.create()..setPublishDelay(-1);
    cfg.setUnit('store_id', 'u1');
    final pub = Pub();
    final c = Alternating(
        clock,
        cfg,
        pub,
        ContextData.fromMap({
          'experiments': [sb()]
        }));
    c.setAttribute('store_key', 'store-42');
    await c.waitUntilReady();
    ContextCounters.reset();
    for (int i = 0; i < 6; ++i) {
      clock.now += 3;
      c.getTreatment('exp_sb');
    }
    await c.publish();
    expect(pub.exposures, hasLength(1));
    expect(ContextCounters.slotViews, 0);
  });

  test('a wrapper serves its own variables', () async {
    final clock = MClock(anchor + 2 * hour + 1000);
    final cfg = ContextConfig.create()..setPublishDelay(-1);
    cfg.setUnit('store_id', 'u1');
    final c = Alternating(
        clock,
        cfg,
        Pub(),
        ContextData.fromMap({
          'experiments': [sb()]
        }))
      ..ownVariables = true;
    c.setAttribute('store_key', 'store-42');
    await c.waitUntilReady();
    final int t = c.getTreatment('exp_sb');
    expect(c.getVariableValue('sb.arm', -1), 10 + t);
  });
}

class Alternating extends Context {
  Alternating(Clock c, ContextConfig cfg, Pub p, ContextData d)
      : super(
            c,
            cfg,
            Completer<ContextData>()..complete(d),
            NoProvider(),
            p,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);
  int k = 0;
  bool ownVariables = false;
  @override
  ExperimentVariables? getExperiment(String n) {
    final e = super.getExperiment(n);
    if (e == null) return null;
    if (ownVariables) {
      return ExperimentVariables()
        ..data = e.data
        ..variables = [
          {'sb.arm': 10},
          {'sb.arm': 11}
        ];
    }
    return (k++).isEven
        ? e
        : (ExperimentVariables()
          ..data = e.data
          ..variables = e.variables);
  }
}
