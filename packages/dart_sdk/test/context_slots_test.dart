// Slots across refreshes, late units, failed publishes, and reads made while
// another read or publish runs.
import 'dart:async';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/internal/context_counters.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/context_holdout.dart';
import 'package:absmartly_dart/src/json/experiment.dart';
import 'package:absmartly_dart/src/json/experiment_variant.dart';
import 'package:test/test.dart';

import 'support/controlled_publisher.dart';
import 'switchback_test_support.dart';

class _Hooked extends DefaultAudienceDeserializer {
  final List<void Function()> hooks = [];
  @override
  Map<String, dynamic>? deserialize(List<int> bytes, int offset, int length) {
    if (hooks.isNotEmpty) hooks.removeAt(0)();
    return super.deserialize(bytes, offset, length);
  }
}

class _Provider implements ContextDataProvider {
  Completer<ContextData> next = Completer<ContextData>.sync();
  @override
  Completer<ContextData> getContextData() => next;
}

const String anyone = '{"filter":[{"value":true}]}';

// A traffic seed that keeps the test's unit out of [of]'s split, or lets it in.
Future<int> _trafficSeed(Future<Context> Function(List<Experiment>) create,
    Experiment Function(int seed) of,
    {required bool eligible}) async {
  for (int seed = 1;; ++seed) {
    final context = await create([of(seed)]);
    context.setCustomAssignment('exp_sb', 1);
    if ((context.peekTreatment('exp_sb') == 1) == eligible) {
      return seed;
    }
  }
}

void main() {
  late MutableClock clock;
  late ControlledPublisher publisher;
  late ExposureCapture capture;
  late _Hooked hooked;
  late _Provider provider;
  setUp(() {
    clock = MutableClock(anchor + 10);
    publisher = ControlledPublisher();
    capture = ExposureCapture();
    hooked = _Hooked();
    provider = _Provider();
  });
  Future<Context> create(List<Experiment> experiments,
      {Map<String, Object> units = const {unitType: uid},
      ControlledPublisher? to}) async {
    final context = Context.create(
        clock,
        ContextConfig.create()
          ..setPublishDelay(-1)
          ..setUnitValues(units),
        Completer()..complete(dataOf(experiments)),
        provider,
        to ?? publisher,
        DefaultVariableParser(),
        AudienceMatcher(hooked),
        capture);
    context.setAttributes({clusterPath: clusterKey, 'user_store': 'Faro'});
    await context.waitUntilReady();
    return context;
  }

  // Installs [experiments] synchronously when the returned function is called.
  void Function() pendingRefresh(
      Context context, List<Experiment> experiments) {
    provider.next = Completer<ContextData>.sync();
    context.refresh();
    return () => provider.next.complete(dataOf(experiments));
  }

  Future<void> refresh(Context context, List<Experiment> experiments) async {
    provider.next = Completer<ContextData>()..complete(dataOf(experiments));
    await context.refresh();
  }

  List<int> ids() => [for (final e in capture.exposures) e.id];
  Experiment linked(int id, String name) => switchback(id, name, 2, hour)
    ..switchbackClusters = {'user_id': 'user_store', unitType: clusterPath};

  // As in java-sdk and javascript-sdk, for a switchback and a unit experiment.
  for (final kind in ['switchback', 'unit']) {
    test('a decision keeps its variables until it is made again ($kind)',
        () async {
      Experiment of(String value) {
        final experiment = sb(2, hour)
          ..fullOnVariant = 1
          ..variants = [
            for (final name in ['A', 'B', 'C'])
              ExperimentVariant(name: name, config: '{"sb.arm":"$value$name"}')
          ];
        return kind == 'unit' ? asUnit(experiment) : experiment;
      }

      final context = await create([of('old')]);
      String read() => context.getVariableValue('sb.arm', 'none') as String;
      expect(read(), 'oldB');
      await refresh(context, [of('new')]);
      expect(context.peekVariableValue('sb.arm', 'none'), 'oldB');
      expect(read(), 'oldB');
      expect(ids(), [1]);

      clock.now += hour;
      expect(read(), kind == 'unit' ? 'oldB' : 'newB');
      await refresh(context, [of('newer')..fullOnVariant = 2]);
      expect(read(), 'newerC');
      await refresh(context, [of('newest')..fullOnVariant = 2]);
      expect(read(), 'newerC');
      await refresh(context, [
        of('last')
          ..fullOnVariant = 2
          ..iteration = 2
      ]);
      expect(read(), 'lastC');
      expect(ids(), List.filled(kind == 'unit' ? 3 : 4, 1));
    });
  }

  // Java: a custom assignment is compared with the one the decision was made
  // with, not with its variant, which something else may have decided.
  test('a custom assignment that does not decide the variant exposes once',
      () async {
    final Map<String, Experiment Function(Experiment)> deciders = {
      'full-on': (e) => e..fullOnVariant = 1,
      'traffic': (e) => e..trafficSplit = [1.0, 0.0],
      'audience': (e) => e
        ..audienceStrict = true
        ..audience = '{"filter":[{"value":false}]}',
    };
    for (final decide in deciders.values) {
      capture.exposures.clear();
      final context = await create([decide(asUnit(sb(2, hour)))]);
      final int variant = context.peekTreatment('exp_sb');
      context.setCustomAssignment('exp_sb', 1 - variant);
      for (int i = 0; i < 3; ++i) {
        expect(context.getTreatment('exp_sb'), variant);
      }
      expect(ids(), [1]);
    }
  });

  test('setting a custom assignment makes the decision again', () async {
    final context = await create([asUnit(sb(2, hour))]);
    final int variant = context.getTreatment('exp_sb');
    context.setCustomAssignment('exp_sb', variant);
    expect(context.getTreatment('exp_sb'), variant);
    expect([for (final e in capture.exposures) e.custom], [false, true]);
  });

  // As in 2.2 and javascript-sdk; java-sdk keeps the decision made without the
  // unit.
  for (final read in ['get', 'peek', 'variable']) {
    for (final covered in [false, true]) {
      test(
          'a custom assignment applies once its unit is set '
          '($read before${covered ? ', holdout' : ''})', () async {
        final experiment = asUnit(sb(2, hour));
        final context = await create([], units: {'other': 'o'});
        provider.next = Completer<ContextData>()
          ..complete(ContextData(experiments: [
            experiment..holdoutIds = covered ? [11] : null
          ], holdouts: [
            ContextHoldout(
                id: 11,
                name: 'holdout',
                iteration: 1,
                unitType: unitType,
                seedHi: 1,
                seedLo: 2,
                split: const [0.0, 1.0])
          ]));
        await context.refresh();
        context.setCustomAssignment('exp_sb', 1);
        switch (read) {
          case 'get':
            expect(context.getTreatment('exp_sb'), 0);
            break;
          case 'peek':
            expect(context.peekTreatment('exp_sb'), 0);
            break;
          default:
            expect(context.getVariableValue('sb.arm', 'none'), 'none');
        }
        context.setUnit(unitType, uid);
        for (int i = 0; i < 3; ++i) {
          expect(context.getTreatment('exp_sb'), 1);
          expect(context.getVariableValue('sb.arm', 'none'), 1);
        }
        expect(
            [
              for (final e in capture.exposures) [e.id, e.variant, e.custom]
            ],
            unorderedEquals([
              if (read == 'get') [1, 0, false],
              [1, 1, true],
              if (covered) [11, 1, false]
            ]));
      });
    }
  }

  test('a custom assignment waiting for its unit exposes one control',
      () async {
    for (final custom in [0, 1]) {
      capture.exposures.clear();
      final context =
          await create([asUnit(sb(2, hour))], units: {'other': 'o'});
      context.setCustomAssignment('exp_sb', custom);
      for (int i = 0; i < 3; ++i) {
        expect(context.getTreatment('exp_sb'), 0);
      }
      expect(ids(), [1]);
      context.setUnit(unitType, uid);
      for (int i = 0; i < 3; ++i) {
        expect(context.getTreatment('exp_sb'), custom);
      }
      // Control was already served and exposed, so nothing is decided again.
      expect(ids(), custom == 0 ? [1] : [1, 1]);
    }
  });

  // As in 2.2 and javascript-sdk; java-sdk keeps the decision made while the
  // audience, full-on or traffic decided instead.
  const String adults = '{"filter":[{"gte":[{"var":"age"},{"value":20}]}]}';
  final Map<String, Experiment Function(Experiment)> blocks = {
    'audience': (e) => e
      ..audienceStrict = true
      ..audience = adults,
    'full-on': (e) => e..fullOnVariant = 2,
    'traffic': (e) => e..trafficSplit = [1.0, 0.0],
  };
  final Map<String, Experiment Function(Experiment)> releases = {
    'null': (e) => e..audience = null,
    'empty': (e) => e..audience = '',
    '{}': (e) => e..audience = '{}',
    'not strict': (e) => e
      ..audienceStrict = false
      ..audience = adults,
  };
  Experiment threeArms() => asUnit(switchback(1, 'exp_sb', 3, hour));

  void readOnce(Context context, String read, int variant) {
    switch (read) {
      case 'get':
        expect(context.getTreatment('exp_sb'), variant);
        break;
      case 'peek':
        expect(context.peekTreatment('exp_sb'), variant);
        break;
      default:
        // An experiment a strict audience blocks does not serve its variables.
        expect(context.getVariableValue('sb.arm', 0), variant);
    }
  }

  for (final read in ['get', 'peek', 'variable']) {
    for (final release in releases.entries) {
      for (final attribute in [false, true]) {
        test(
            'a custom assignment applies once its strict audience is gone '
            '(${release.key}, $read${attribute ? ', attribute' : ''})',
            () async {
          for (final int? custom in [1, 0, null]) {
            capture.exposures.clear();
            final context = await create([blocks['audience']!(threeArms())]);
            context.setAttribute('age', 10);
            if (custom != null) {
              context.setCustomAssignment('exp_sb', custom);
            }
            expect(context.getTreatment('exp_sb'), 0);
            readOnce(context, read, 0);
            await refresh(context, [release.value(threeArms())]);
            if (attribute) {
              context.setAttribute('page', 'home');
            }
            if (custom == 1) {
              for (int i = 0; i < 3; ++i) {
                readOnce(context, read, 1);
              }
              expect(context.getTreatment('exp_sb'), 1);
              expect(context.getVariableValue('sb.arm', 'none'), 1);
              expect([
                for (final e in capture.exposures) [e.variant, e.custom]
              ], [
                [0, false],
                [1, true]
              ]);
            } else if (release.key != '{}' || !attribute) {
              // Kept: nothing was left out that the refresh lets apply.
              expect(context.getTreatment('exp_sb'), 0);
              expect(ids(), [1]);
            }
          }
        });
      }
    }
  }

  for (final block in blocks.entries) {
    test(
        'an overruled custom assignment is not exposed again while '
        '${block.key} decides', () async {
      final context = await create([block.value(threeArms())]);
      context.setAttribute('age', 10);
      context.setCustomAssignment('exp_sb', 1);
      final int variant = context.getTreatment('exp_sb');
      for (int i = 0; i < 3; ++i) {
        await refresh(context, [block.value(threeArms())]);
        context.setAttribute('page', i);
        expect(context.getTreatment('exp_sb'), variant);
        context.getVariableValue('sb.arm', 'none');
      }
      expect(ids(), [1]);
      expect(capture.exposures.single.custom, isFalse);
    });
  }

  test('an overruled custom assignment is checked once per refresh and unit',
      () async {
    final context =
        await create([threeArms()..fullOnVariant = 2], units: {'other': 'o'});
    context.setCustomAssignment('exp_sb', 1);
    context.getTreatment('exp_sb');
    int decisions() {
      ContextCounters.reset();
      for (int i = 0; i < 3; ++i) {
        context.getTreatment('exp_sb');
      }
      return ContextCounters.slowAssignmentLookups;
    }

    expect(decisions(), 0);
    await refresh(context, [threeArms()..fullOnVariant = 2]);
    expect(decisions(), 1);
    context.setUnit('another', 'a');
    expect(decisions(), 0);
    context.setUnit(unitType, uid);
    expect(decisions(), 1);
    expect(ids(), [1]);
  });

  test('checking an overruled custom assignment does not lose its exposure',
      () async {
    final context =
        await create([threeArms()..fullOnVariant = 2], units: {'other': 'o'});
    context.setCustomAssignment('exp_sb', 1);
    context.getTreatment('exp_sb');
    for (int i = 0; i < 2; ++i) {
      await refresh(context, [threeArms()..fullOnVariant = 2]);
      context.peekTreatment('exp_sb');
    }
    context.getTreatment('exp_sb');
    expect(ids(), [1]);
  });

  test('a custom assignment applies when a new traffic seed admits the unit',
      () async {
    Experiment of(int seed) => threeArms()
      ..trafficSplit = [0.5, 0.5]
      ..trafficSeedHi = seed;
    final int out = await _trafficSeed(create, of, eligible: false);
    final int into = await _trafficSeed(create, of, eligible: true);
    capture.exposures.clear();
    final context = await create([of(out)]);
    context.setCustomAssignment('exp_sb', 1);
    expect(context.getTreatment('exp_sb'), 0);
    await refresh(context, [of(into)]);
    for (int i = 0; i < 2; ++i) {
      expect(context.getTreatment('exp_sb'), 1);
    }
    expect([
      for (final e in capture.exposures) [e.variant, e.eligible]
    ], [
      [0, false],
      [1, true]
    ]);
  });

  test('a traffic limit left by a removed strict audience is exposed',
      () async {
    final context =
        await create([blocks['traffic']!(blocks['audience']!(threeArms()))]);
    context.setAttribute('age', 10);
    context.setCustomAssignment('exp_sb', 1);
    context.getTreatment('exp_sb');
    await refresh(context, [blocks['traffic']!(threeArms())]);
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect([
      for (final e in capture.exposures) [e.variant, e.assigned, e.eligible]
    ], [
      [0, false, true],
      [0, true, false]
    ]);
  });

  for (final kind in ['overridden', 'held out']) {
    test(
        'a decision that is $kind keeps its variables with a custom assignment',
        () async {
      Future<void> install(Context context, String value) async {
        provider.next = Completer<ContextData>()
          ..complete(ContextData(experiments: [
            asUnit(sb(2, hour))
              ..holdoutIds = kind == 'held out' ? [11] : null
              ..variants = [
                for (final name in ['A', 'B'])
                  ExperimentVariant(name: name, config: '{"sb.arm":"$value"}')
              ]
          ], holdouts: [
            ContextHoldout(
                id: 11,
                name: 'holdout',
                iteration: 1,
                unitType: unitType,
                seedHi: 1,
                seedLo: 2,
                split: const [1.0, 0.0])
          ]));
        await context.refresh();
      }

      final context = await create([]);
      await install(context, 'old');
      context.setCustomAssignment('exp_sb', 1);
      if (kind == 'overridden') {
        context.setOverride('exp_sb', 0);
      }
      expect(context.getVariableValue('sb.arm', 'none'), 'old');
      await install(context, 'new');
      expect(context.getVariableValue('sb.arm', 'none'), 'old');
      expect(capture.exposures, hasLength(1));
    });
  }

  for (final read in ['peek', 'variable']) {
    test(
        'an overruled custom assignment keeps its exposure when its experiment '
        'is removed after a $read', () async {
      ContextData of(List<Experiment> experiments) =>
          ContextData(experiments: experiments, holdouts: [
            ContextHoldout(
                id: 11,
                name: 'holdout',
                iteration: 1,
                unitType: unitType,
                seedHi: 1,
                seedLo: 2,
                split: const [0.0, 1.0])
          ]);
      final context = await create([]);
      context.setAttribute('age', 10);
      context.setCustomAssignment('exp_sb', 1);
      for (final experiments in [
        [
          blocks['audience']!(threeArms())..holdoutIds = [11]
        ],
        <Experiment>[]
      ]) {
        provider.next = Completer<ContextData>()..complete(of(experiments));
        await context.refresh();
        if (experiments.isNotEmpty) {
          readOnce(context, read, 0);
        }
      }
      expect(context.getTreatment('exp_sb'), 0);
      expect({
        for (final e in capture.exposures)
          e.id: [e.unit, e.variant, e.audienceMismatch]
      }, {
        1: [unitType, 0, true],
        11: [unitType, 1, false]
      });
    });
  }

  test('an overruled custom assignment is exposed once when it comes and goes',
      () async {
    final context = await create([blocks['audience']!(threeArms())]);
    context.setAttribute('age', 10);
    context.setCustomAssignment('exp_sb', 1);
    context.getTreatment('exp_sb');
    for (int i = 0; i < 2; ++i) {
      await refresh(context, []);
      expect(context.getTreatment('exp_sb'), 0);
      await refresh(context, [blocks['audience']!(threeArms())]);
      expect(context.getTreatment('exp_sb'), 0);
    }
    expect(ids(), [1]);
    await refresh(context, []);
    await refresh(context, [threeArms()]);
    expect(context.getTreatment('exp_sb'), 1);
    expect(ids(), [1, 1]);
  });

  for (final block in ['full-on', 'traffic']) {
    test('an audience result that $block overrules does not expose again',
        () async {
      Experiment of(String? audience) =>
          blocks[block]!(threeArms())..audience = audience;
      final context = await create([of(null)]);
      context.setAttribute('age', 10);
      context.setCustomAssignment('exp_sb', 1);
      final int variant = context.getTreatment('exp_sb');
      await refresh(context, [of(adults)]);
      expect(context.getTreatment('exp_sb'), variant);
      context.setAttribute('age', 30);
      expect(context.getTreatment('exp_sb'), variant);
      expect(ids(), [1]);
    });
  }

  test('an audience result that decides nothing is reported when first exposed',
      () async {
    final context = await create([threeArms()..fullOnVariant = 2]);
    context.setAttribute('age', 10);
    context.setCustomAssignment('exp_sb', 1);
    context.peekTreatment('exp_sb');
    await refresh(context, [
      threeArms()
        ..fullOnVariant = 2
        ..audience = adults
    ]);
    expect(context.getTreatment('exp_sb'), 2);
    expect(capture.exposures.single.audienceMismatch, isTrue);
  });

  test('a strict audience that starts to fail before the unit is noticed',
      () async {
    final context = await create([threeArms()], units: {'other': 'o'});
    context.setAttribute('age', 10);
    context.setCustomAssignment('exp_sb', 1);
    context.getTreatment('exp_sb');
    await refresh(context, [blocks['audience']!(threeArms())]);
    context.getTreatment('exp_sb');
    context.setUnit(unitType, uid);
    expect(context.getTreatment('exp_sb'), 0);
    context.setAttribute('age', 30);
    for (int i = 0; i < 2; ++i) {
      expect(context.getTreatment('exp_sb'), 1);
    }
    expect([
      for (final e in capture.exposures) [e.variant, e.audienceMismatch]
    ], [
      [0, false],
      [0, true],
      [1, false]
    ]);
  });

  test('a warmed variable read scans holdouts only of losing candidates',
      () async {
    final context = await create([]);
    provider.next = Completer<ContextData>()
      ..complete(ContextData(experiments: [
        for (final id in [1, 2])
          asUnit(switchback(id, 'exp_$id', 2, hour))
            ..holdoutIds = [10 + id]
            ..audienceStrict = id == 1
            ..audience = id == 1 ? '{"filter":[{"value":false}]}' : null
      ], holdouts: [
        for (final id in [11, 12])
          ContextHoldout(
              id: id,
              name: 'holdout_$id',
              iteration: 1,
              unitType: unitType,
              seedHi: 1,
              seedLo: 2,
              split: const [0.0, 1.0])
      ]));
    await context.refresh();
    // The losing candidate is exposed too, by its own treatment read.
    context.getTreatment('exp_1');
    context.getVariableValue('sb.arm', 'none');
    expect(ids(), unorderedEquals([1, 11, 2, 12]));
    ContextCounters.reset();
    for (int i = 0; i < 3; ++i) {
      context.getVariableValue('sb.arm', 'none');
    }
    expect(ContextCounters.holdoutExposureScans, 3);
    expect(ids(), hasLength(4));
  });

  test('an overruled custom assignment serves refreshed variables', () async {
    Experiment of(String value) => asUnit(sb(2, hour))
      ..fullOnVariant = 1
      ..variants = [
        for (final name in ['A', 'B'])
          ExperimentVariant(name: name, config: '{"sb.arm":"$value"}')
      ];
    final context = await create([of('old')]);
    context.setCustomAssignment('exp_sb', 0);
    expect(context.getVariableValue('sb.arm', 'none'), 'old');
    await refresh(context, [of('new')]);
    expect(context.getVariableValue('sb.arm', 'none'), 'new');
    expect(ids(), [1]);
  });

  test('a strict audience that starts to fail replaces a full-on decision',
      () async {
    final context = await create([threeArms()..fullOnVariant = 2]);
    context.setAttribute('age', 10);
    context.setCustomAssignment('exp_sb', 1);
    expect(context.getTreatment('exp_sb'), 2);
    await refresh(
        context, [blocks['audience']!(threeArms()..fullOnVariant = 2)]);
    for (int i = 0; i < 2; ++i) {
      expect(context.getTreatment('exp_sb'), 0);
    }
    expect(
        [for (final e in capture.exposures) e.audienceMismatch], [false, true]);
  });

  for (final held in [false, true]) {
    test(
        'a unit set after an overruled custom assignment exposes its holdout '
        '(${held ? 'held out' : 'not held out'})', () async {
      final context = await create([], units: {'other': 'o'});
      provider.next = Completer<ContextData>()
        ..complete(ContextData(experiments: [
          threeArms()
            ..fullOnVariant = 2
            ..holdoutIds = [11]
        ], holdouts: [
          ContextHoldout(
              id: 11,
              name: 'holdout',
              iteration: 1,
              unitType: unitType,
              seedHi: 1,
              seedLo: 2,
              split: held ? const [1.0, 0.0] : const [0.0, 1.0])
        ]));
      await context.refresh();
      context.setCustomAssignment('exp_sb', 1);
      expect(context.getTreatment('exp_sb'), 2);
      await context.refresh();
      context.peekTreatment('exp_sb');
      context.setUnit(unitType, uid);
      for (int i = 0; i < 3; ++i) {
        expect(context.getTreatment('exp_sb'), held ? 0 : 2);
        context.getVariableValue('sb.arm', 'none');
      }
      expect([
        for (final e in capture.exposures) [e.id, e.variant]
      ], [
        [1, 2],
        [11, held ? 0 : 1]
      ]);
    });
  }

  test('a unit a custom assignment does not wait for changes nothing',
      () async {
    final waiting = await create([asUnit(sb(2, hour))], units: {'other': 'o'});
    waiting.setCustomAssignment('exp_sb', 1);
    waiting.getTreatment('exp_sb');
    waiting.setUnit('another', 'a');
    expect(waiting.getTreatment('exp_sb'), 0);
    expect(ids(), [1]);

    // Full-on decided this one, with or without the unit.
    capture.exposures.clear();
    final decided = await create([asUnit(sb(2, hour))..fullOnVariant = 1],
        units: {'other': 'o'});
    decided.setCustomAssignment('exp_sb', 0);
    decided.getTreatment('exp_sb');
    decided.setUnit(unitType, uid);
    expect(decided.getTreatment('exp_sb'), 1);
    expect(ids(), [1]);
  });

  test('without a custom assignment a read before its unit keeps control',
      () async {
    final experiment = asUnit(sb(2, hour))..split = [0.0, 1.0];
    final context = await create([experiment], units: {'other': 'o'});
    expect(context.getTreatment('exp_sb'), 0);
    context.setUnit(unitType, uid);
    expect(context.getTreatment('exp_sb'), 0);
    expect(ids(), [1]);
  });

  test('a custom assignment its unit is not in traffic for exposes once more',
      () async {
    final experiment = asUnit(sb(2, hour))..trafficSplit = [1.0, 0.0];
    final context = await create([experiment], units: {'other': 'o'});
    context.setCustomAssignment('exp_sb', 1);
    context.getTreatment('exp_sb');
    context.setUnit(unitType, uid);
    for (int i = 0; i < 3; ++i) {
      expect(context.getTreatment('exp_sb'), 0);
    }
    expect([for (final e in capture.exposures) e.eligible], [true, false]);
  });

  test('a warm switchback read compares no grid after an equal refresh',
      () async {
    Experiment of(String cluster) => sb(2, hour)
      ..fullOnVariant = 1
      ..switchbackClusterValues = [clusterKey, cluster];
    final context = await create([of('Faro')]);
    int comparisons() {
      ContextCounters.reset();
      for (int i = 0; i < 3; ++i) {
        context.getTreatment('exp_sb');
      }
      return ContextCounters.switchbackGridComparisons;
    }

    expect(comparisons(), 0);
    await refresh(context, [of('Faro')..audience = anyone]);
    expect(comparisons(), 0);
    expect(ids(), [1]);
    await refresh(context, [of('Porto')]);
    expect(comparisons(), 0);
    expect(ids(), [1, 1]);
  });

  test('the period just read is kept, whatever period is dropped', () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    int exposuresAt(int period) {
      clock.now = anchor + period * hour + 10;
      capture.exposures.clear();
      context.getTreatment('exp_sb');
      return capture.exposures.length;
    }

    expect([1, 2].map(exposuresAt), [1, 1]);
    // An older period takes the place of the older one kept.
    expect([0, 0, 2, 1].map(exposuresAt), [1, 0, 0, 1]);
    // A newer one too.
    expect([3, 3, 2, 1].map(exposuresAt), [1, 0, 0, 1]);
  });

  test('a unit set before the anchor resolves the slot again', () async {
    clock.now = anchor - 1;
    final context =
        await create([sb(2, hour)..fullOnVariant = 1], units: {'other': 'o'});
    expect(context.getTreatment('exp_sb'), 0);
    context.setUnit(unitType, uid);
    expect(context.getTreatment('exp_sb'), 1);
    expect(ids(), [1]);
  });

  test('a unit experiment changed and restored between reads exposes once',
      () async {
    final context = await create([asUnit(sb(2, hour))]);
    context.getTreatment('exp_sb');
    for (final changed in [
      <Experiment>[],
      [asUnit(sb(2, hour))..fullOnVariant = 1],
      [asUnit(sb(2, hour))..iteration = 2]
    ]) {
      await refresh(context, changed);
      await refresh(context, [asUnit(sb(2, hour))]);
      context.getTreatment('exp_sb');
      expect(ids(), [1]);
    }
    await refresh(context, []);
    context.getTreatment('exp_sb');
    await refresh(context, [asUnit(sb(2, hour))]);
    context.getTreatment('exp_sb');
    expect(ids(), [1, 0, 1]);
  });

  test('events queued during a failed publish follow it', () async {
    final held = ControlledPublisher(held: 1);
    final context = await create([], to: held);
    context.track('first', null);
    final publishing = context.publish();
    context.track('second', null);
    held.deliveries.single.completeError(Exception('down'));
    await expectLater(publishing, throwsException);
    context.getTreatment('a');
    await context.publish();
    expect(held.sent.last, ['a', 'first', 'second']);
  });

  test('exposures queued during a failed publish follow its exposures',
      () async {
    final held = ControlledPublisher(held: 1);
    final context = await create([], to: held);
    context.getTreatment('first');
    final publishing = context.publish();
    context.getTreatment('second');
    held.deliveries.single.completeError(Exception('down'));
    await expectLater(publishing, throwsException);
    await context.publish();
    expect(held.sent.last, ['first', 'second']);
  });

  test('an exposure a publisher queues does not join a planned batch',
      () async {
    final context = await create(
        [linked(1, 'exp_a'), linked(2, 'exp_b'), linked(3, 'exp_late')]);
    context.getTreatment('exp_a');
    context.setUnit('x', 'x');
    context.getTreatment('exp_b');
    context.peekTreatment('exp_late');
    context.setUnit('y', 'y');
    publisher.onPublish = (call) {
      if (call == 1) context.getTreatment('exp_late');
      return null;
    };
    await context.publish();
    expect(publisher.sent, [
      ['exp_a'],
      ['exp_b']
    ]);
    expect(context.getPendingCount(), 1);
  });

  test('a unit added since the read does not move the exposure instant',
      () async {
    final context = await create([linked(1, 'exp_sb')]);
    context.peekTreatment('exp_sb');
    clock.now = anchor + 100;
    context.setUnit('user_id', 'u1');
    context.setAttribute(clusterPath, 'elsewhere');
    clock.now = anchor + 500;
    context.getTreatment('exp_sb');
    expect(capture.exposures.single.exposedAt, anchor + 10);
  });

  test('a nested failure after an earlier batch fails the outer publish',
      () async {
    final context = await create([linked(1, 'exp_a')]);
    context.peekTreatment('exp_a');
    context.setUnit('user_id', 'u1');
    context.track('g0', null);
    final failure = Exception('down');
    publisher.onPublish = (call) {
      if (call == 1) {
        context.getTreatment('exp_a');
        context.track('g1', null);
        unawaited(context.publish());
      }
      return call == 3 ? Future<void>.error(failure) : null;
    };
    await expectLater(context.publish(), throwsA(failure));
    expect(publisher.sent, [
      ['g0'],
      ['exp_a'],
      ['g1']
    ]);
    expect(context.getPendingCount(), 1);
  });

  test('a unit read over newly installed data keeps its decision', () async {
    Experiment unit(int id) =>
        asUnit(switchback(id, 'exp_sb', 2, hour))..audience = anyone;
    final context = await create([unit(1)]);
    final install = pendingRefresh(context, [unit(2)]);
    hooked.hooks.add(() {
      install();
      context.getTreatment('exp_sb');
    });
    context.peekTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(ids(), [2]);
  });

  test('a switchback read over newly installed data leaves no slot', () async {
    Experiment of(int id) =>
        switchback(id, 'exp_sb', 2, hour)..audience = anyone;
    final context = await create([of(1)]);
    hooked.hooks.add(pendingRefresh(context, [of(2)]));
    context.peekTreatment('exp_sb');
    context.getTreatment('exp_sb');
    await refresh(context, [of(2)]);
    context.getTreatment('exp_sb');
    expect(ids(), [2]);
  });

  test('a switchback read while it resolves is exposed once', () async {
    final context = await create([sb(2, hour)..audience = anyone]);
    hooked.hooks.add(() => context.getTreatment('exp_sb'));
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(ids(), [1]);
  });

  test('a slot a nested read made is exposed at the instant of the outer read',
      () async {
    final context = await create([sb(2, hour)..audience = anyone]);
    final int instant = clock.now;
    hooked.hooks.add(() {
      clock.now += 5;
      context.peekTreatment('exp_sb');
    });
    context.getTreatment('exp_sb');
    expect(capture.exposures.single.exposedAt, instant);
  });

  test('an exposed nested read is not replaced', () async {
    final context = await create([sb(2, hour)..audience = anyone]);
    hooked.hooks.add(() {
      context.setCustomAssignment('exp_sb', 1);
      context.getTreatment('exp_sb');
    });
    context.peekTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(ids(), [1]);
  });

  test('data installed while a nested slot is checked wins', () async {
    Experiment of(int id) => switchback(id, 'exp_sb', 2, hour)
      ..audience = '{"filter":[{"eq":[{"var":"tier"},{"value":"gold"}]}]}';
    final context = await create([of(1)]);
    final install = pendingRefresh(context, [of(2)]);
    hooked.hooks.addAll([
      () {
        context.peekTreatment('exp_sb');
        context.setAttribute('tier', 'gold');
      },
      () {},
      () {
        install();
        context.getTreatment('exp_sb');
      },
    ]);
    context.peekTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(ids(), [2]);
  });

  test("a unit experiment named like a period's key has its own decision",
      () async {
    final context = await create(
        [sb(2, hour), asUnit(switchback(2, 'exp_sb\u001f0', 2, hour))]);
    context.setOverrides({'exp_sb': 1, 'exp_sb\u001f0': 1});
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb\u001f0');
    expect(ids(), [1, 2]);
  });

  test('a NaN unit does not split a publish', () async {
    final context = await create([sb(2, hour)], units: {unitType: double.nan});
    context.getTreatment('exp_sb');
    context.track('goal', null);
    await context.publish();
    expect(publisher.sent, [
      ['exp_sb', 'goal']
    ]);
  });

  test('data installed while a warm slot is checked does not repeat it',
      () async {
    Experiment of(int id) => switchback(id, 'exp_sb', 2, hour)
      ..audience = '{"filter":[{"eq":[{"var":"tier"},{"value":"gold"}]}]}';
    final context = await create([of(1)]);
    context.peekTreatment('exp_sb');
    context.setAttribute('tier', 'gold');
    hooked.hooks.add(pendingRefresh(context, [of(2)]));
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    await refresh(context, [of(2)]);
    context.getTreatment('exp_sb');
    expect(ids(), [1, 2]);
  });

  group('a read whose exposure logger refreshes', () {
    Experiment of(Object value) => sb(2, hour)
      ..fullOnVariant = 1
      ..variants = [
        ExperimentVariant(name: 'A', config: null),
        ExperimentVariant(name: 'B', config: '{"sb.arm":"$value"}')
      ];
    late Context context;
    dynamic nested;
    setUp(() async {
      context = await create([of('old')]);
      context.peekTreatment('exp_sb');
      final install = pendingRefresh(context, [of('new')]);
      capture.onExposure = (context, _) {
        install();
        nested = context.peekVariableValue('sb.arm', null);
      };
    });

    test('keeps the variables of its treatment', () {
      final treatment = exposedTreatmentWithVariables(context, 'exp_sb');
      expect(nested, 'old');
      expect(treatment.key, 1);
      expect(treatment.value, {'sb.arm': 'old'});
      expect(context.getVariableValue('sb.arm', null), 'old');
    });

    test('keeps its variable', () {
      expect(context.getVariableValue('sb.arm', null), 'old');
      expect(nested, 'old');
      expect(context.getVariableValue('sb.arm', null), 'old');
    });
  });

  test('a covered variable keeps its value when the logger refreshes',
      () async {
    ContextData of(String value) => ContextData(experiments: [
          asUnit(sb(2, hour))
            ..id = 9
            ..name = 'exp_unit'
            ..audienceStrict = true
            ..audience = '{"filter":[{"value":false}]}'
            ..holdoutIds = [11]
            ..variants = [
              ExperimentVariant(name: 'A', config: '{"k":"unit"}'),
              ExperimentVariant(name: 'B', config: null)
            ],
          switchback(10, 'exp_sb', 2, hour)
            ..fullOnVariant = 1
            ..variants = [
              ExperimentVariant(name: 'A', config: null),
              ExperimentVariant(name: 'B', config: '{"k":"$value"}')
            ]
        ], holdouts: [
          ContextHoldout(
              id: 11,
              name: 'holdout',
              iteration: 1,
              unitType: unitType,
              seedHi: 1,
              seedLo: 2,
              split: const [0.0, 1.0])
        ]);
    final context = await create([]);
    provider.next = Completer<ContextData>()..complete(of('old'));
    await context.refresh();
    context.peekTreatment('exp_sb');
    provider.next = Completer<ContextData>.sync();
    unawaited(context.refresh());
    capture.onExposure = (context, exposure) {
      if (exposure.name == 'exp_sb') {
        provider.next.complete(of('new'));
        context.peekVariableValue('k', null);
      }
    };
    expect(context.getVariableValue('k', null), 'old');
    expect(context.getVariableValue('k', null), 'old');
  });

  for (final kind in ['switchback', 'unit']) {
    test(
        'a strict audience a refresh clears is a match, as on a fresh read ($kind)',
        () async {
      Experiment of(String audience) {
        final experiment = sb(2, hour)
          ..fullOnVariant = 1
          ..audienceStrict = true
          ..audience = audience;
        return kind == 'unit' ? asUnit(experiment) : experiment;
      }

      final context = await create(
          [of('{"filter":[{"gte":[{"var":"age"},{"value":20}]}]}')]);
      context.setAttribute('age', 10);
      expect(context.getTreatment('exp_sb'), 0);
      pendingRefresh(context, [of('{}')])();
      context.setAttribute('page', 'home');
      expect(context.getTreatment('exp_sb'), 1);
      expect([for (final e in capture.exposures) e.audienceMismatch],
          [true, false]);
    });
  }

  test(
      'an override without an eligible cluster is exposed under the first unit',
      () async {
    final context = await create([
      sb(2, hour)
        ..switchbackClusters = {'user_id': 'missing', unitType: clusterPath}
        ..switchbackClusterValues = ['elsewhere']
    ], units: {
      'user_id': 'u1',
      unitType: uid
    });
    context.setOverride('exp_sb', 1);
    expect(context.getTreatment('exp_sb'), 1);
    expect(capture.exposures.single.unit, 'user_id');
  });

  test('cluster maps are equal only with the same units, paths and order', () {
    const map = {'a': 'x', 'b': 'y'};
    bool same(Map<String, String?> other) =>
        Experiment.switchbackClustersEqual(map, other);
    expect(same({'a': 'x', 'b': 'y'}), isTrue);
    expect(same({'a': 'x', 'c': 'y'}), isFalse);
    expect(same({'a': 'x', 'b': 'z'}), isFalse);
    expect(same({'b': 'y', 'a': 'x'}), isFalse);
  });

  // Reference behaviour: java-sdk 1.x and javascript-sdk expose [1, 1, 2] too.
  test('a read whose nested read is followed by a replacement exposes both',
      () async {
    Experiment of(int id) =>
        switchback(id, 'exp_sb', 2, hour)..audience = anyone;
    final context = await create([of(1)]);
    final install = pendingRefresh(context, [of(2)]);
    hooked.hooks.add(() {
      context.getTreatment('exp_sb');
      install();
    });
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(ids(), [1, 1, 2]);
  });
}
