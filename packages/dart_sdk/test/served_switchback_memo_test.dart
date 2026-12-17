// A switchback served through a getExperiment override keeps its derived
// definition while every input of it is unchanged, and follows each edit.
// VM-only: compiled to JavaScript, equal strings are identical, so the rule
// comparison counters read differently.
@TestOn('vm')
library served_switchback_memo_test;

import 'dart:async';
import 'dart:convert';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/internal/context_counters.dart';
import 'package:absmartly_dart/src/internal/hashing/hashing.dart';
import 'package:absmartly_dart/src/internal/variant_assigner.dart';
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

void main() {
  // Rules equal but not identical (a per-lookup JSON decode) reuse the memo.
  test('a served switchback decoded per lookup builds nothing on warm reads',
      () async {
    final h = await make();
    final c = h.c, clock = h.clock;
    final rules = '{"rules":[{"type":"assign","variant":1,"environments":[],'
        '"conditions":{"eq":[{"var":"never"},{"value":"${'x' * 1024}"}]}}]}';
    c.serve = () => decode(sb(rules: rules));
    c.getTreatment('exp_sb');
    ContextCounters.reset();
    for (int i = 0; i < 10; ++i) {
      clock.now += 7;
      c.getTreatment('exp_sb');
    }
    expect(ContextCounters.servedGridBuilds, 0);
    expect(ContextCounters.ruleKeyBuilds, 0);
  });

  // A seed edit of the served definition re-resolves its split rule, whose
  // arm is drawn over the serving unit with the edited seed.
  test('a served switchback follows an edit of its seed (split rule)',
      () async {
    final VariantAssigner assigner =
        VariantAssigner(Hashing.hashUnitValue('u1'));
    final arms = <int>{};
    for (final seed in [-5, 1, 2, 3, 4, 5, 6, 7, 8, 9]) {
      final h = await make();
      final c = h.c, clock = h.clock;
      final e = decode(sb(rules: splitRule));
      c.serve = () => e;
      c.getTreatment('exp_sb');
      e.seedHi = seed;
      clock.now += 7;
      final int expected = assigner.assign([0.5, 0.5], seed, -7);
      arms.add(expected);
      expect(c.getTreatment('exp_sb'), expected, reason: 'seed $seed');
      await c.publish();
      expect(h.pub.exposures.last.variant, expected, reason: 'seed $seed');
      expect(h.pub.exposures.every((x) => x.ruleOverride), isTrue);
    }
    expect(arms, {0, 1});
  });

  // Adding a variant to the served definition is seen at once.
  test('a served switchback follows an edit of its variants', () async {
    final h = await make();
    final c = h.c, clock = h.clock;
    final e = decode(sb(rules: splitRule3));
    c.serve = () => e;
    c.getTreatment('exp_sb');
    e.variants = [
      ...e.variants,
      ExperimentVariant(name: 'C', config: '{"sb.arm":2}')
    ];
    e.split = [0.34, 0.33, 0.33];
    // split length changed too; isolate the variant count with a 2nd edit
    clock.now += 7;
    c.getTreatment('exp_sb');
    ContextCounters.reset();
    e.variants = [
      ...e.variants,
      ExperimentVariant(name: 'D', config: '{"sb.arm":3}')
    ];
    clock.now += 7;
    c.getTreatment('exp_sb');
    expect(ContextCounters.servedGridBuilds, 1);
  });

  // An id edit starts a new switchback (new exposure under the new id).
  test('a served switchback follows an edit of its id', () async {
    final h = await make();
    final c = h.c, pub = h.pub, clock = h.clock;
    final e = decode(sb());
    c.serve = () => e;
    c.getTreatment('exp_sb');
    e.id = 2;
    clock.now += 7;
    ContextCounters.reset();
    c.getTreatment('exp_sb');
    expect(ContextCounters.servedGridBuilds, 1);
    await c.publish();
    expect([for (final x in pub.exposures) x.id], [1, 2]);
  });

  test('a served switchback follows an edit of its unitType', () async {
    final h = await make();
    final c = h.c, clock = h.clock;
    final e = decode(sb());
    c.serve = () => e;
    c.getTreatment('exp_sb');
    ContextCounters.reset();
    e.unitType = 'device_id';
    clock.now += 7;
    c.getTreatment('exp_sb');
    expect(ContextCounters.servedGridBuilds, 1);
  });

  // Reordering the cluster map in place changes which linked unit keys
  // the cluster.
  for (final paths in [
    ['store_key', 'city'],
    ['store_key', 'store_key'],
  ]) {
    test(
        'a served switchback follows an in-place reorder of its clusters '
        '(${paths.join(', ')})', () async {
      final h = await make();
      final c = h.c, clock = h.clock;
      final e = decode(sb());
      e.switchbackClusters = <String, String?>{
        'store_id': paths[0],
        'device_id': paths[1]
      };
      c.serve = () => e;
      c.getTreatment('exp_sb');
      final m = e.switchbackClusters!;
      final entries = m.entries.toList().reversed.toList();
      m
        ..clear()
        ..addEntries(entries);
      ContextCounters.reset();
      clock.now += 7;
      c.getTreatment('exp_sb');
      expect(ContextCounters.servedGridBuilds, 1);
      if (paths[0] == paths[1]) {
        // Both units read the same cluster; the first linked one serves it.
        await c.publish();
        expect([for (final x in h.pub.exposures) x.unit],
            ['store_id', 'device_id']);
      }
    });
  }

  // A served (not installed) switchback whose rules change to ones that
  // do not match keeps its period slot, so it is not exposed again.
  test('a non-identity edit of a served switchback keeps its exposed slot',
      () async {
    final h = await make();
    final c = h.c, pub = h.pub, clock = h.clock;
    final e = decode(sb());
    c.serve = () => e;
    final a = c.getTreatment('exp_sb');
    e.assignmentRules =
        '{"rules":[{"type":"assign","variant":1,"environments":[],'
        '"conditions":{"eq":[{"var":"never"},{"value":"x"}]}}]}';
    clock.now += 7;
    ContextCounters.reset();
    expect(c.getTreatment('exp_sb'), a);
    expect(ContextCounters.servedGridBuilds, 1);
    await c.publish();
    expect(pub.exposures, hasLength(1));
  });

  // As a unit experiment an override serves in 2.x, an unchanged served
  // switchback is exposed again whenever the installed definition changes.
  for (final installs in [
    ['s1', 's2', 's1'],
    ['s2', 's1', 's2'],
  ]) {
    test('a served switchback across installs ${installs.join('->')}',
        () async {
      final h = await make();
      final c = h.c, pub = h.pub, clock = h.clock;
      Map<String, dynamic> def(String v) {
        final m = sb();
        if (v == 's2') m['iteration'] = 2;
        return m;
      }

      final served = decode(def('s1'));
      c.serve = () => decode(served.toMap());
      c.setData(ContextData.fromMap({
        'experiments': [def(installs[0])]
      }));
      c.getTreatment('exp_sb');
      for (final v in installs.skip(1)) {
        c.setData(ContextData.fromMap({
          'experiments': [def(v)]
        }));
        clock.now += 7;
        c.getTreatment('exp_sb');
      }
      await c.publish();
      expect(pub.exposures, hasLength(3));
    });
  }

  // After a refresh delivers an equal definition, the served rules are
  // compared by content once, then by identity.
  test('served rules are compared once after a refresh', () async {
    final h = await make();
    final c = h.c, clock = h.clock;
    final rules = '{"rules":[{"type":"assign","variant":1,"environments":[],'
        '"conditions":{"eq":[{"var":"never"},{"value":"${'x' * 1024}"}]}}]}';
    Experiment served = decode(sb(rules: rules));
    c.serve = () => served;
    c.getTreatment('exp_sb');
    served = decode(sb(rules: rules));
    ContextCounters.reset();
    for (int i = 0; i < 10; ++i) {
      clock.now += 7;
      c.getTreatment('exp_sb');
    }
    expect(ContextCounters.servedRuleComparisons, 1);
    expect(ContextCounters.servedGridBuilds, 0);
  });
}
