// Switchbacks read through getExperiment overrides: views of a shared slot,
// hidden and reentrant reinstalls, filtered intervals and installed identity.
// No test here asserts the result of a read that follows one an app callback
// made re-entrantly: that has no consistency guarantee.
import 'dart:async';

import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_event_logger.dart';
import 'package:absmartly_dart/src/context_publisher.dart';
import 'package:absmartly_dart/src/internal/context_counters.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/context_holdout.dart';
import 'package:absmartly_dart/src/json/experiment.dart';
import 'package:absmartly_dart/src/json/experiment_variant.dart';
import 'package:absmartly_dart/src/json/exposure.dart';
import 'package:test/test.dart';

import 'switchback_test_support.dart';

class _Lookup extends Context {
  _Lookup(
      Clock clock,
      ContextConfig config,
      ContextData data,
      ContextDataProvider provider,
      ContextPublisher publisher,
      ContextEventLogger logger)
      : super(
            clock,
            config,
            Completer<ContextData>()..complete(data),
            provider,
            publisher,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            logger);

  ExperimentVariables? Function(
      String name, ExperimentVariables? Function() lookUp)? lookup;

  @override
  ExperimentVariables? getExperiment(String experimentName) {
    final l = lookup;
    return l == null
        ? super.getExperiment(experimentName)
        : l(experimentName, () => super.getExperiment(experimentName));
  }
}

// Runs [onEvaluate] once, from the next audience evaluation.
class _InstallingMatcher extends AudienceMatcher {
  _InstallingMatcher() : super(DefaultAudienceDeserializer());

  void Function()? onEvaluate;

  @override
  Result? evaluate(String audience, Map<String, dynamic>? attributes) {
    final hook = onEvaluate;
    onEvaluate = null;
    hook?.call();
    return super.evaluate(audience, attributes);
  }
}

void main() {
  late Harness h;
  setUp(() => h = Harness());

  final List<Map<String, dynamic>?> ownVariables = [
    {'sb.arm': 10},
    {'sb.arm': 11}
  ];
  ExperimentVariables? withOwnVariables(
      String name, ExperimentVariables? Function() lookUp) {
    final ExperimentVariables? installed = lookUp();
    return installed == null
        ? null
        : (ExperimentVariables()
          ..data = installed.data
          ..variables = ownVariables);
  }

  Future<_Lookup> create(List<Experiment> experiments,
      {Map<String, dynamic>? attributes}) async {
    late _Lookup context;
    await h.create(dataOf(experiments),
        attributes: attributes,
        subclass: (clock, config, data, provider, publisher, logger) =>
            context =
                _Lookup(clock, config, data, provider, publisher, logger));
    return context;
  }

  test('a wrapper read of a warm overridden slot is published as overridden',
      () async {
    final context = await create([sb(2, hour)]);
    context.setOverride('exp_sb', 1);
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context), [
      exposure(1, 'exp_sb', 1, anchor + 10, assigned: false, overridden: true)
    ]);
  });

  test('a wrapper read of a warm custom slot is published as custom', () async {
    final context = await create([sb(2, hour)]);
    context.setCustomAssignment('exp_sb', 1);
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor + 10, custom: true)]);
  });

  test('a wrapper read of a warm audience-mismatch slot keeps the flag',
      () async {
    final context = await create([
      sb(2, hour)
        ..fullOnVariant = 1
        ..audience = '{"filter":[{"eq":[{"var":"tier"},{"value":"gold"}]}]}'
    ], attributes: {
      'tier': 'silver'
    });
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context), [
      exposure(1, 'exp_sb', 1, anchor + 10,
          fullOn: true, audienceMismatch: true)
    ]);
  });

  // The holdout-key path skips a candidate without variables.
  test('a wrapper read of a holdout-covered key takes the view\'s variables',
      () async {
    late _Lookup context;
    await h.create(
        ContextData(experiments: [
          sb(2, hour)..fullOnVariant = 1,
          asUnit(switchback(2, 'exp_unit', 2, hour))
            ..fullOnVariant = 1
            ..holdoutIds = [11]
        ], holdouts: [
          ContextHoldout(
              id: 11,
              name: 'holdout_a',
              unitType: unitType,
              iteration: 1,
              seedHi: 13,
              seedLo: 111,
              split: const [0.0, 1.0])
        ]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context =
                _Lookup(clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = (name, lookUp) =>
        name == 'exp_sb' ? withOwnVariables(name, lookUp) : lookUp();
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(context.peekVariableValue('sb.arm', -1), 11);
  });

  for (final shape in ['short list', 'null entry']) {
    test('a warm wrapper read with a $shape serves no variables', () async {
      final context = await create([sb(2, hour)..fullOnVariant = 1]);
      ExperimentVariables? sparse(
          String name, ExperimentVariables? Function() lookUp) {
        final ExperimentVariables installed = lookUp()!;
        return ExperimentVariables()
          ..data = installed.data
          ..variables = shape == 'short list'
              ? [
                  {'sb.arm': 10}
                ]
              : [
                  {'sb.arm': 10},
                  null
                ];
      }

      h.clock.now = anchor + 10;
      expect(context.getVariableValue('sb.arm', -1), 1);
      context.lookup = sparse;
      expect(context.getAssignment('exp_sb').variables, isEmpty);
      expect(context.getVariableValue('sb.arm', -1), -1);
      expect(context.peekVariableValue('sb.arm', -1), -1);
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  test('a wrapper\'s Assignment of a warm slot keeps its identity fields',
      () async {
    final context = await create([
      sb(2, hour)
        ..iteration = 3
        ..fullOnVariant = 1
        ..trafficSplit = [0.25, 0.75]
    ]);
    h.clock.now = anchor + 10;
    final Assignment slot = context.getAssignment('exp_sb');
    context.lookup = withOwnVariables;
    final Assignment wrapped = context.getAssignment('exp_sb');
    expect(wrapped.variables['sb.arm'], 11);
    expect(wrapped.iteration, slot.iteration);
    expect(wrapped.iteration, 3);
    expect(wrapped.fullOnVariant, 1);
    expect(wrapped.trafficSplit, [0.25, 0.75]);
  });

  test('a reentrant reinstall of an overridden unit over a switchback',
      () async {
    final context = await create([asUnit(sb(2, hour))]);
    context.setOverride('exp_sb', 0);
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), hasLength(1));
    await h.refreshTo(context, [sb(2, hour)..iteration = 2]);
    ContextData? reentrant = dataOf([asUnit(sb(2, hour))]);
    context.lookup = (name, lookUp) {
      lookUp();
      final ContextData? data = reentrant;
      reentrant = null;
      if (data != null) {
        context.setData(data);
      }
      return lookUp();
    };
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), isEmpty);
  });
  test('a view carries every public field of its slot', () async {
    final context = await create([
      sb(2, hour)
        ..iteration = 3
        ..fullOnVariant = 1
        ..trafficSplit = [0.25, 0.75]
    ]);
    context.setCustomAssignment('exp_sb', 1);
    h.clock.now = anchor + 10;
    final Assignment slot = context.getAssignment('exp_sb');
    context.lookup = withOwnVariables;
    final Assignment view = context.getAssignment('exp_sb');
    expect(view, isNot(same(slot)));
    List<Object?> fields(Assignment a) => [
          a.id,
          a.iteration,
          a.fullOnVariant,
          a.name,
          a.unitType,
          a.trafficSplit,
          a.variant,
          a.assigned,
          a.overridden,
          a.eligible,
          a.fullOn,
          a.custom,
          a.audienceMismatch,
          a.exposed,
        ];
    expect(fields(view), fields(slot));
    expect(view.variables, {'sb.arm': 11});
  });

  test('a wrapper with no variables for an arm with none builds no view',
      () async {
    final context = await create([
      sb(2, hour)
        ..fullOnVariant = 1
        ..variants = [
          for (final variant in sb(2, hour).variants)
            ExperimentVariant(name: variant.name, config: null)
        ]
    ]);
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 1);
    context.lookup = (name, lookUp) => ExperimentVariables()
      ..data = lookUp()!.data
      ..variables = [null, null];
    ContextCounters.reset();
    for (int i = 0; i < 3; ++i) {
      expect(context.getVariableValue('sb.arm', -1), -1);
      expect(context.getTreatment('exp_sb'), 1);
    }
    expect(ContextCounters.slotViews, 0);
  });
  test('a view returned earlier reads its slot\'s exposure', () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    h.clock.now = anchor + 10;
    context.lookup = withOwnVariables;
    final Assignment first = context.getAssignment('exp_sb');
    context.lookup = (name, lookUp) => ExperimentVariables()
      ..data = lookUp()!.data
      ..variables = [
        {'sb.arm': 20},
        {'sb.arm': 21}
      ];
    final Assignment second = context.getAssignment('exp_sb');
    expect(second.variables['sb.arm'], 21);
    expect(first.exposed, isFalse);
    context.lookup = null;
    expect(context.getTreatment('exp_sb'), 1);
    expect(first.exposed, isTrue);
    expect(second.exposed, isTrue);
    expect(await h.publishExposures(context), hasLength(1));
  });
  // A lookup that hides the switchback installed before it and reinstalls
  // the unit experiment is read under the hidden switchback: its filtered
  // fallback, not the unit decision cached before the switchback.
  test('a hiding lookup that reinstalls a unit reads the filtered fallback',
      () async {
    final context = await create([asUnit(sb(2, hour))]);
    context.setOverride('exp_sb', 0);
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), hasLength(1));
    await h.refreshTo(context, [sb(2, hour)]);
    ContextData? reentrant = dataOf([asUnit(sb(2, hour))]);
    context.lookup = (name, lookUp) {
      final ContextData? data = reentrant;
      reentrant = null;
      if (data != null) {
        context.setData(data);
      }
      return null;
    };
    h.clock.now = anchor + 20;
    expect(context.getTreatment('exp_sb'), 0);
    // As a hidden override in 2.x: no id or unit.
    final published = await h.publishExposures(context);
    expect(published, hasLength(1));
    expect([
      published.single.id,
      published.single.unit,
      published.single.overridden
    ], [
      0,
      null,
      true
    ]);
  });

  for (final shape in ['short list', 'null entry']) {
    test('a cold wrapper read with a $shape serves no variables', () async {
      final context = await create([sb(2, hour)..fullOnVariant = 1]);
      context.lookup = (name, lookUp) => ExperimentVariables()
        ..data = lookUp()!.data
        ..variables = shape == 'short list'
            ? [
                {'sb.arm': 10}
              ]
            : [
                {'sb.arm': 10},
                null
              ];
      h.clock.now = anchor + 10;
      expect(context.getVariableValue('sb.arm', -1), -1);
      expect(context.getTreatment('exp_sb'), 1);
      expect(context.getAssignment('exp_sb').variables, isEmpty);
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  test('a hidden reinstall of a unit keeps its fallback out of the unit slot',
      () async {
    final context = await create([sb(2, hour)]);
    context.setOverride('exp_sb', 1);
    ContextData? reentrant = dataOf([asUnit(sb(2, hour))]);
    context.lookup = (name, lookUp) {
      final ContextData? data = reentrant;
      reentrant = null;
      if (data != null) {
        context.setData(data);
      }
      return null;
    };
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 1);
    final hidden = await h.publishExposures(context);
    expect([for (final e in hidden) e.id], [0]);
    context.lookup = null;
    final Assignment visible = context.getAssignment('exp_sb');
    expect([visible.id, visible.unitType], [1, unitType]);
    expect(context.getVariableValue('sb.arm', -1), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [1]);
  });

  test('a visible read ends a filtered interval', () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    h.clock.now = anchor + 10;
    List<int> ids(List<Exposure> e) => [for (final x in e) x.id];
    context.lookup = (_, __) => null;
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getTreatment('exp_sb'), 0);
    expect(ids(await h.publishExposures(context)), [0]);
    context.lookup = null;
    expect(context.getTreatment('exp_sb'), 1);
    expect(ids(await h.publishExposures(context)), [1]);
    context.lookup = (_, __) => null;
    expect(context.getTreatment('exp_sb'), 0);
    h.clock.now = anchor + hour + 10;
    expect(context.getTreatment('exp_sb'), 0);
    expect(ids(await h.publishExposures(context)), [0]);
    context.lookup = null;
    h.clock.now = anchor + 20;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);
  });

  for (final reuse in [true, false]) {
    test('a served switchback after a unit id edit (reused object: $reuse)',
        () async {
      final Experiment served = sb(2, 2 * hour)..fullOnVariant = 1;
      final Experiment unit = asUnit(sb(2, hour))..id = 7;
      final context = await create([unit]);
      context.lookup = (name, lookUp) {
        lookUp();
        return ExperimentVariables()
          ..data = served
          ..variables = [
            {'sb.arm': 0},
            {'sb.arm': 1}
          ];
      };
      h.clock.now = anchor + 10;
      expect(context.getTreatment('exp_sb'), 1);
      expect(await h.publishExposures(context), hasLength(1));
      final Experiment next =
          reuse ? (unit..id = 8) : (asUnit(sb(2, hour))..id = 8);
      context.setData(dataOf([next]));
      h.clock.now = anchor + 20;
      expect(context.getTreatment('exp_sb'), 1);
      expect(context.getTreatment('exp_sb'), 1);
      expect(await h.publishExposures(context), hasLength(1));
    });
  }
  test('a served grid does not borrow another grid\'s cluster', () async {
    final context = await create([sb(2, hour)]);
    final Experiment b = sb(2, hour)
      ..fullOnVariant = 1
      ..switchbackClusters = {unitType: 'no_such_path'};
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), draw(clusterKey, 0, 2));
    context.lookup = (name, lookUp) => ExperimentVariables()
      ..data = b
      ..variables = [
        {'sb.arm': 0},
        {'sb.arm': 1}
      ];
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), isEmpty);
  });

  // A unit experiment's variables are indexed as in 2.x: a short list in a
  // wrapper over a unit experiment still throws, cold.
  test('a unit wrapper with a short list throws as in 2.x', () async {
    final context = await create([asUnit(sb(2, hour))..fullOnVariant = 1]);
    context.lookup = (name, lookUp) => ExperimentVariables()
      ..data = lookUp()!.data
      ..variables = [
        {'sb.arm': 10}
      ];
    expect(() => context.getTreatment('exp_sb'), throwsA(anything));
  });

  test('a served switchback after an in-place traffic edit of the unit',
      () async {
    final Experiment served = sb(2, 2 * hour)..fullOnVariant = 1;
    final Experiment unit = asUnit(sb(2, hour))..id = 7;
    final context = await create([unit]);
    context.lookup = (name, lookUp) {
      lookUp();
      return ExperimentVariables()
        ..data = served
        ..variables = [
          {'sb.arm': 0},
          {'sb.arm': 1}
        ];
    };
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(1));
    unit.trafficSplit[0] = 0.5;
    unit.trafficSplit[1] = 0.5;
    context.setData(dataOf([unit]));
    h.clock.now = anchor + 20;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(1));
  });

  test('a hidden read serves and keeps a caller override at the bare name',
      () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    h.clock.now = anchor + 10;
    context.setOverride('exp_sb', 1);
    final Assignment own = Assignment()
      ..name = 'exp_sb'
      ..variant = 1
      ..overridden = true
      ..exposed = true;
    context.assignmentCache_['exp_sb'] = own;
    context.lookup = (_, __) => null;
    expect(context.getAssignment('exp_sb'), same(own));
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);
    context.lookup = null;
    context.getTreatment('exp_sb');
    expect(context.assignmentCache_['exp_sb'], same(own));
  });
  test('a served unit read ends a filtered interval', () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    final Experiment unit = asUnit(sb(2, hour));
    h.clock.now = anchor + 10;
    final counts = <int>[];
    for (final mode in ['hidden', 'unit', 'hidden']) {
      context.lookup = mode == 'hidden'
          ? (_, __) => null
          : (_, __) => ExperimentVariables()
            ..data = unit
            ..variables = [
              {'sb.arm': 0},
              {'sb.arm': 1}
            ];
      context.getTreatment('exp_sb');
      counts.add((await h.publishExposures(context)).length);
    }
    expect(counts, [1, 1, 1]);
  });

  for (final shape in ['short list', 'null entry']) {
    test('a cold wrapper read with a $shape resolves a slot without variables',
        () async {
      final context = await create([sb(2, hour)..fullOnVariant = 1]);
      context.lookup = (name, lookUp) => ExperimentVariables()
        ..data = lookUp()!.data
        ..variables = shape == 'short list'
            ? [
                {'sb.arm': 10}
              ]
            : [
                {'sb.arm': 10},
                null
              ];
      h.clock.now = anchor + 10;
      final Assignment cold = context.getAssignment('exp_sb');
      expect(cold.variant, 1);
      expect(cold.variables, isEmpty);
    });
  }

  // A later install ends the hidden interval even if no lookup became visible.
  test('a hidden lookup that removes the switchback', () async {
    final context = await create([sb(2, hour)]);
    context.setOverride('exp_sb', 1);
    bool once = true;
    context.lookup = (name, lookUp) {
      if (!once) {
        return lookUp();
      }
      once = false;
      context.setData(dataOf([]));
      return null;
    };
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(1));
    context.lookup = null;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), isEmpty);
    context.setData(dataOf([asUnit(sb(2, hour))]));
    final Assignment unit = context.getAssignment('exp_sb');
    context.getTreatment('exp_sb');
    expect([unit.id, unit.unitType], [1, unitType]);
    expect(await h.publishExposures(context), hasLength(1));
  });

  test('an ineligible slot is stamped with its cluster-read instant', () async {
    final context = await create([
      sb(2, hour)..switchbackClusterValues = ['store-7']
    ]);
    context.setOverride('exp_sb', 1);
    h.clock.now = anchor + 10;
    context.peekTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.setAttribute(clusterPath, 'store-7');
    h.clock.now = anchor + 30;
    expect(context.getTreatment('exp_sb'), 1);
    expect([for (final e in await h.publishExposures(context)) e.exposedAt],
        [anchor + 10]);
  });
  // Whichever slot serves the visible read, including a cached unit decision
  // a lookup that reinstalled returns, it ends the filtered interval; an
  // install between the reads does too.
  for (final install in [
    'between reads',
    'equal in lookup',
    'regrid in lookup'
  ]) {
    for (final peekFirst in [false, true]) {
      test(
          'a served unit read ends a filtered interval ($install, '
          '${peekFirst ? 'peek then read' : 'read'})', () async {
        final context = await create([sb(2, hour)..fullOnVariant = 1]);
        final Experiment unit = asUnit(sb(2, hour))..id = 5;
        ExperimentVariables served() => ExperimentVariables()
          ..data = unit
          ..variables = [
            {'sb.arm': 0},
            {'sb.arm': 1}
          ];
        void read() {
          if (peekFirst) {
            context.peekTreatment('exp_sb');
          }
          context.getTreatment('exp_sb');
        }

        Future<List<int>> ids() async =>
            [for (final e in await h.publishExposures(context)) e.id];
        h.clock.now = anchor + 10;
        context.lookup = (_, __) => served();
        read();
        await ids();
        context.lookup = (_, __) => null;
        read();
        expect(await ids(), [0]);
        final ContextData data = dataOf([
          sb(2, install == 'regrid in lookup' ? 2 * hour : hour)
            ..fullOnVariant = 1
        ]);
        if (install == 'between reads') {
          context.setData(data);
          context.lookup = (_, __) => served();
        } else {
          context.lookup = (_, __) {
            context.lookup = (_, __) => served();
            context.setData(data);
            return served();
          };
        }
        read();
        await ids();
        context.lookup = (_, __) => null;
        read();
        read();
        expect(await ids(), [0]);
      });
    }
  }

  // A refresh leaves the names with a held fallback: the next visible read
  // still ends the interval.
  test('a refresh between intervals keeps the interval end', () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    h.clock.now = anchor + 10;
    context.lookup = (_, __) => null;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(1));
    await h.refreshTo(context, [sb(2, hour)..fullOnVariant = 1]);
    context.lookup = null;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(1));
    context.lookup = (_, __) => null;
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(1));
  });
  test('a visible read of another experiment keeps the filtered interval',
      () async {
    final context = await create([
      sb(2, hour)..fullOnVariant = 1,
      switchback(2, 'exp_other', 2, hour)..fullOnVariant = 1
    ]);
    final Set<String> hidden = {'exp_sb', 'exp_other'};
    context.lookup = (name, lookUp) => hidden.contains(name) ? null : lookUp();
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    context.getTreatment('exp_other');
    expect([for (final e in await h.publishExposures(context)) e.name],
        ['exp_sb', 'exp_other']);
    hidden.remove('exp_other');
    context.getTreatment('exp_other');
    expect([for (final e in await h.publishExposures(context)) e.name],
        ['exp_other']);
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), isEmpty);
  });
  test('a hidden regrid keeps its fallback out of a served unit slot',
      () async {
    final context = await create([sb(2, hour)]);
    context.setOverride('exp_sb', 1);
    final unit = asUnit(sb(2, hour))..id = 5;
    h.clock.now = anchor + 10;
    context.lookup = (_, __) {
      context.lookup = (_, __) => ExperimentVariables()
        ..data = unit
        ..variables = [
          {'sb.arm': 0},
          {'sb.arm': 1}
        ];
      context.setData(dataOf([sb(2, 2 * hour)]));
      return null;
    };
    expect(context.getTreatment('exp_sb'), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [0]);
    final visible = context.getAssignment('exp_sb');
    expect([visible.id, visible.unitType], [5, unitType]);
    expect(context.getVariableValue('sb.arm', -1), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [5]);
  });

  test('a hidden switchback-to-unit install deduplicates the fallback',
      () async {
    final context = await create([sb(2, hour)]);
    context.setOverride('exp_sb', 1);
    h.clock.now = anchor + 10;
    context.lookup = (_, __) {
      context.lookup = (_, __) => null;
      context.setData(dataOf([asUnit(sb(2, hour))]));
      return null;
    };
    expect(context.getTreatment('exp_sb'), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [0]);
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);
    context.lookup = null;
    expect(context.getVariableValue('sb.arm', -1), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [1]);
  });

  test('a temporary unit lookup preserves the exposed pre-anchor slot',
      () async {
    h = Harness(now: anchor - 1);
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    final unit = asUnit(sb(2, hour))
      ..id = 2
      ..fullOnVariant = 1;
    expect(context.getTreatment('exp_sb'), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [1]);
    context.lookup = (_, __) => ExperimentVariables()
      ..data = unit
      ..variables = [
        {'sb.arm': 10},
        {'sb.arm': 11}
      ];
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect([for (final e in await h.publishExposures(context)) e.id], [2]);
    context.lookup = null;
    expect(context.getVariableValue('sb.arm', -1), 1);
    expect(await h.publishExposures(context), isEmpty);

    await h.refreshTo(context, [
      sb(2, hour)
        ..id = 3
        ..fullOnVariant = 1
    ]);
    expect(context.getTreatment('exp_sb'), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [3]);
  });

  test('a hidden fallback survives an equivalent install in each lookup',
      () async {
    final context = await create([sb(2, hour)]);
    context.setOverride('exp_sb', 1);
    h.clock.now = anchor + 10;
    context.lookup = (_, __) {
      context.setData(dataOf([asUnit(sb(2, hour))]));
      return null;
    };
    final List<List<int>> ids = [];
    for (int i = 0; i < 3; ++i) {
      expect(context.getTreatment('exp_sb'), 1);
      ids.add([for (final e in await h.publishExposures(context)) e.id]);
    }
    expect(ids, [
      [0],
      [],
      []
    ]);
    context.lookup = null;
    expect(context.getVariableValue('sb.arm', -1), 1);
    expect([for (final e in await h.publishExposures(context)) e.id], [1]);
  });

  test('a unit read before the pre-anchor switchback keeps its exposure',
      () async {
    h = Harness(now: anchor - 1);
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    final unit = asUnit(sb(2, hour))
      ..id = 5
      ..fullOnVariant = 1;
    final List<Object?> values = [];
    final List<List<int>> ids = [];
    for (final bool serveUnit in [true, false, true, false]) {
      context.lookup = serveUnit
          ? (_, __) => ExperimentVariables()
            ..data = unit
            ..variables = ownVariables
          : null;
      values.add(context.getVariableValue('sb.arm', -1));
      ids.add([for (final e in await h.publishExposures(context)) e.id]);
    }
    expect(values, [11, 1, 11, 1]);
    expect(ids, [
      [5],
      [1],
      [],
      []
    ]);
  });

  for (final bool installsUnit in [false, true]) {
    test(
        'a unit first served by the lookup that replaces a pre-anchor '
        'switchback is exposed once '
        '(${installsUnit ? 'installed' : 'served over a new grid'})', () async {
      h = Harness(now: anchor - 1);
      final context = await create([sb(2, hour)..fullOnVariant = 1]);
      expect(context.getVariableValue('sb.arm', -1), 1);
      expect([for (final e in await h.publishExposures(context)) e.id], [1]);
      final unit = asUnit(sb(2, hour))
        ..id = 5
        ..fullOnVariant = 1;
      final regrid = sb(2, 2 * hour)..fullOnVariant = 1;
      ExperimentVariables? unitOf(ExperimentVariables? Function() lookUp) =>
          installsUnit
              ? lookUp()
              : (ExperimentVariables()
                ..data = unit
                ..variables = ownVariables);
      context.lookup = (_, lookUp) {
        context.lookup = (_, lookUp) => unitOf(lookUp);
        context.setData(dataOf([installsUnit ? unit : regrid]));
        return unitOf(lookUp);
      };
      final List<List<int>> ids = [];
      for (int i = 0; i < 3; ++i) {
        expect(context.getVariableValue('sb.arm', -1), installsUnit ? 1 : 11);
        ids.add([for (final e in await h.publishExposures(context)) e.id]);
      }
      expect(ids, [
        [5],
        [],
        []
      ]);
      if (!installsUnit) {
        context.lookup = null;
        expect(context.getTreatment('exp_sb'), 1);
        expect([for (final e in await h.publishExposures(context)) e.id], [1]);
      }
    });
  }

  test('a switchback served under another name separates that name\'s slots',
      () async {
    final context = await create([]);
    context.setOverride('exp_alias', 1);
    h.clock.now = anchor + 10;
    ExperimentVariables serve(Experiment experiment) => ExperimentVariables()
      ..data = experiment
      ..variables = ownVariables;
    final switchbackData = sb(2, hour);
    final unit = asUnit(sb(2, hour))..id = 5;
    context.setData(dataOf([asUnit(switchback(9, 'exp_alias', 2, hour))]));
    final List<List<int>> ids = [];
    for (final definition in [switchbackData, unit, null, unit, null]) {
      context.lookup = (_, __) => definition == null ? null : serve(definition);
      context.getTreatment('exp_alias');
      ids.add([for (final e in await h.publishExposures(context)) e.id]);
    }
    expect(ids, [
      [1],
      [5],
      [0],
      [],
      [0]
    ]);
  });

  test('a hidden fallback follows a changed override and exposes it once',
      () async {
    final context = await create([sb(2, hour)]);
    h.clock.now = anchor + 10;
    context.lookup = (_, __) => null;
    final first = context.getTreatment('exp_sb');
    expect(first, 0);
    final published = (await h.publishExposures(context)).single;
    expect([
      published.id,
      published.unit,
      published.assigned,
      published.eligible,
      published.overridden
    ], [
      0,
      null,
      false,
      true,
      false
    ]);
    for (final int override in [1, 0]) {
      context.setOverride('exp_sb', override);
      expect(context.getTreatment('exp_sb'), override);
      expect(await h.publishExposures(context), hasLength(1));
      expect(context.getTreatment('exp_sb'), override);
      expect(await h.publishExposures(context), isEmpty);
    }
  });

  test('a caller entry an installing lookup writes is kept', () async {
    final context = await create([sb(2, hour)]);
    h.clock.now = anchor + 10;
    final unit = asUnit(sb(2, hour))
      ..id = 5
      ..fullOnVariant = 1;
    ExperimentVariables serveUnit() => ExperimentVariables()
      ..data = unit
      ..variables = ownVariables;
    context.lookup = (_, __) => serveUnit();
    context.getTreatment('exp_sb');
    final Assignment own = Assignment()
      ..name = 'exp_sb'
      ..variant = 1
      ..overridden = true;
    context.lookup = (_, __) {
      context.setData(dataOf([sb(2, 2 * hour)]));
      context.assignmentCache_['exp_sb'] = own;
      return serveUnit();
    };
    context.getTreatment('exp_sb');
    expect(context.assignmentCache_['exp_sb'], same(own));
  });

  test('a unit replaced by its own lookup is not written back, as in 2.x',
      () async {
    final context = await create([asUnit(sb(2, hour))..fullOnVariant = 1]);
    context.getTreatment('exp_sb');
    context.lookup = (_, lookUp) {
      final ExperimentVariables? before = lookUp();
      context.lookup = null;
      context.setData(dataOf([
        asUnit(sb(2, hour))
          ..id = 9
          ..fullOnVariant = 1
      ]));
      return before;
    };
    context.getTreatment('exp_sb');
    expect(context.assignmentCache_, isEmpty);
  });

  test('variable reads read no clock once no switchback is installed',
      () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    context.setData(dataOf([asUnit(sb(2, hour))]));
    context.getVariableValue('sb.arm', -1);
    context.setAttribute('unrelated', 1);
    final int reads = h.clock.reads;
    context.getVariableValue('sb.arm', -1);
    expect(h.clock.reads, reads);
  });

  for (final between in ['unit', 'hidden']) {
    test('a replaced switchback is exposed afresh after a $between read',
        () async {
      final context = await create([sb(2, hour)..fullOnVariant = 1]);
      h.clock.now = anchor + 10;
      final ExperimentVariables? kept = context.index_['exp_sb'];
      expect(context.getTreatment('exp_sb'), 1);
      expect(await h.publishExposures(context), hasLength(1));
      context.setData(dataOf([
        asUnit(sb(2, hour))
          ..id = 5
          ..fullOnVariant = 1
      ]));
      context.lookup =
          between == 'hidden' ? (_, __) => null : (_, lookUp) => lookUp();
      context.getTreatment('exp_sb');
      expect(await h.publishExposures(context), hasLength(1));
      context.lookup = (_, __) => kept;
      expect(context.getTreatment('exp_sb'), 1);
      expect([for (final e in await h.publishExposures(context)) e.id], [1]);
      expect(context.getTreatment('exp_sb'), 1);
      expect(await h.publishExposures(context), isEmpty);
    });
  }

  for (final bool installed in [false, true]) {
    test(
        'a switchback served under one name leaves the hidden interval of its '
        'own name (${installed ? 'installed' : 'absent'})', () async {
      final context = await create(
          [if (installed) asUnit(switchback(9, 'exp_other', 2, hour))]);
      h.clock.now = anchor + 10;
      final alias = switchback(6, 'exp_other', 2, hour)..fullOnVariant = 1;
      context.lookup = (name, _) => name == 'exp_other'
          ? null
          : (ExperimentVariables()
            ..data = alias
            ..variables = ownVariables);
      final List<List<int>> ids = [];
      for (final name in [
        'exp_other',
        'exp_other',
        'exp_sb',
        'exp_other',
        'exp_other'
      ]) {
        context.getTreatment(name);
        ids.add([for (final e in await h.publishExposures(context)) e.id]);
      }
      expect(ids, [
        [0],
        [],
        [6],
        [],
        []
      ]);
    });
  }

  test('another name\'s installed switchback has its own overridden decision',
      () async {
    final context = await create(
        [asUnit(sb(2, hour))..id = 5, switchback(6, 'exp_other', 2, hour)]);
    h.clock.now = anchor + 10;
    context.setOverride('exp_sb', 1);
    final List<List<int>> ids = [];
    for (final name in ['exp_sb', 'exp_other', 'exp_other']) {
      context.lookup = (_, __) => context.index_[name];
      context.getTreatment('exp_sb');
      ids.add([for (final e in await h.publishExposures(context)) e.id]);
    }
    expect(ids, [
      [5],
      [6],
      []
    ]);
  });

  test('a slot peeked before a replacement and exposed after it stays exposed',
      () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    h.clock.now = anchor + 10;
    final ExperimentVariables? kept = context.index_['exp_sb'];
    expect(context.peekTreatment('exp_sb'), 1);
    context.setData(dataOf([sb(2, 2 * hour)]));
    final List<int> counts = [];
    for (final hidden in [false, true, false]) {
      context.lookup = hidden ? (_, __) => null : (_, __) => kept;
      context.getTreatment('exp_sb');
      counts.add((await h.publishExposures(context)).length);
    }
    expect(counts, [1, 1, 0]);
  });

  test('a slot only peeked before a replacement resolves its cluster afresh',
      () async {
    final context = await create([sb(2, hour)]);
    h.clock.now = anchor + 10;
    final ExperimentVariables? kept = context.index_['exp_sb'];
    expect(context.peekTreatment('exp_sb'), draw(clusterKey, 0, 2));
    context.setData(dataOf([sb(2, 2 * hour)]));
    context.lookup = (_, __) => null;
    context.getTreatment('exp_sb');
    final String moved = [for (int i = 0; i < 20; ++i) 'store-$i']
        .firstWhere((key) => draw(key, 0, 2) != draw(clusterKey, 0, 2));
    context.setAttribute(clusterPath, moved);
    context.lookup = (_, __) => kept;
    expect(context.getTreatment('exp_sb'), draw(moved, 0, 2));
  });

  test('every period exposed before a replacement is exposed afresh', () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    final ExperimentVariables? kept = context.index_['exp_sb'];
    final List<int> counts = [];
    Future<void> read(int period) async {
      h.clock.now = anchor + period * hour + 10;
      context.getTreatment('exp_sb');
      counts.add((await h.publishExposures(context)).length);
    }

    await read(0);
    await read(1);
    context.setData(dataOf([sb(2, 2 * hour)]));
    context.lookup = (_, __) => null;
    await read(1);
    context.lookup = (_, __) => kept;
    await read(1);
    await read(0);
    await read(1);
    expect(counts, [1, 1, 1, 1, 1, 0]);
  });

  for (final between in ['unit', 'hidden']) {
    test('a peeked slot keeps its cluster across a $between read', () async {
      final context = await create([sb(2, hour)]);
      h.clock.now = anchor + 10;
      final int arm = draw(clusterKey, 0, 2);
      expect(context.peekTreatment('exp_sb'), arm);
      final unit = asUnit(sb(2, hour))..id = 5;
      context.lookup = (_, __) => between == 'hidden'
          ? null
          : (ExperimentVariables()
            ..data = unit
            ..variables = ownVariables);
      context.getTreatment('exp_sb');
      context.setAttribute(
          clusterPath,
          [for (int i = 0; i < 20; ++i) 'store-$i']
              .firstWhere((key) => draw(key, 0, 2) != arm));
      context.lookup = null;
      expect(context.getTreatment('exp_sb'), arm);
    });
  }

  test('an install replaces a served switchback of the name it is read under',
      () async {
    final context = await create([]);
    h.clock.now = anchor + 10;
    final shared = switchback(6, 'exp_shared', 2, hour)..fullOnVariant = 1;
    context.lookup = (_, __) => ExperimentVariables()
      ..data = shared
      ..variables = ownVariables;
    final List<int> counts = [];
    for (final String? installed in [null, 'exp_shared', 'exp_sb', null]) {
      if (installed != null) {
        context.setData(dataOf([asUnit(switchback(9, installed, 2, hour))]));
      }
      context.getTreatment('exp_sb');
      counts.add((await h.publishExposures(context)).length);
    }
    expect(counts, [1, 0, 1, 0]);
  });

  for (final wrapped in [false, true]) {
    for (final between in ['a unit', 'nothing']) {
      test(
          'an installed switchback read under another name and copies of it '
          'are one ($between installed between, wrapped: $wrapped)', () async {
        Experiment other() =>
            switchback(6, 'exp_other', 2, hour)..fullOnVariant = 1;
        final context = await create([other()]);
        h.clock.now = anchor + 10;
        ExperimentVariables serve(Experiment experiment) =>
            ExperimentVariables()
              ..data = experiment
              ..variables = ownVariables;
        final Experiment copy = other();
        final ExperimentVariables? kept = context.index_['exp_other'];
        context.lookup = (_, __) => serve(copy);
        context.getTreatment('exp_sb');
        context.setData(dataOf([
          if (between == 'a unit') asUnit(switchback(9, 'exp_other', 2, hour))
        ]));
        context.setData(dataOf([other()]));
        final List<int> counts = [];
        for (int i = 0; i < 9; ++i) {
          final ExperimentVariables installed = context.index_['exp_other']!;
          context.lookup = (_, __) => i % 3 == 0
              ? (wrapped ? serve(installed.data) : installed)
              : i % 3 == 1
                  ? serve(copy)
                  : kept;
          context.getTreatment('exp_sb');
          counts.add((await h.publishExposures(context)).length);
        }
        expect(counts, [1, 0, 0, 0, 0, 0, 0, 0, 0]);
      });
    }
  }

  test('an installed switchback and a copy of it read one cluster per period',
      () async {
    final context = await create([]);
    h.clock.now = anchor + 10;
    final Experiment copy = switchback(6, 'exp_other', 2, hour);
    ExperimentVariables? serveCopy(_, __) => ExperimentVariables()
      ..data = copy
      ..variables = ownVariables;
    context.lookup = serveCopy;
    final int arm = context.getTreatment('exp_sb');
    context.setData(dataOf([switchback(6, 'exp_other', 2, hour)]));
    context.setAttribute(
        clusterPath,
        [for (int i = 0; i < 20; ++i) 'store-$i']
            .firstWhere((key) => draw(key, 0, 2) != arm));
    context.lookup = (_, __) => context.index_['exp_other'];
    expect(context.getTreatment('exp_sb'), arm);
    context.lookup = serveCopy;
    expect(context.getTreatment('exp_sb'), arm);
  });

  test('a scheduled period is cached under name, U+001F and period', () async {
    h.clock.now = anchor + hour + 10;
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    context.getTreatment('exp_sb');
    expect(context.assignmentCache_.keys, ['exp_sb\u001f1']);
  });

  test('a period dropped after a replacement no longer counts as retained',
      () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    final ExperimentVariables? kept = context.index_['exp_sb'];
    context.lookup = (_, __) => kept;
    h.clock.now = anchor + 2 * hour + 10;
    context.getTreatment('exp_sb');
    context.setData(dataOf([sb(2, 2 * hour)]));
    context.lookup = (_, __) => null;
    context.getTreatment('exp_sb');
    await h.publishExposures(context);
    context.lookup = (_, __) => kept;
    final List<int> counts = [];
    for (final int period in [0, 3, 0, 3]) {
      h.clock.now = anchor + period * hour + 10;
      context.getTreatment('exp_sb');
      counts.add((await h.publishExposures(context)).length);
    }
    expect(counts, [1, 1, 0, 0]);
  });

  test(
      'a unit resolved while its name becomes a switchback\'s ends hidden '
      'intervals on a plain Context', () async {
    final matcher = _InstallingMatcher();
    final context = await h.create(
        dataOf([
          asUnit(sb(2, hour))
            ..id = 5
            ..fullOnVariant = 1
            ..audience = '{"filter":[{"value":true}]}'
        ]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            Context.create(
                clock,
                config,
                Completer<ContextData>()..complete(data),
                provider,
                publisher,
                DefaultVariableParser(),
                matcher,
                logger));
    h.clock.now = anchor + 10;
    final ContextData unitData = context.data_!;
    matcher.onEvaluate = () => context.setData(dataOf([sb(2, hour)]));
    final List<List<int>> ids = [];
    Future<void> read() async {
      context.getTreatment('exp_sb');
      ids.add([for (final e in await h.publishExposures(context)) e.id]);
    }

    await read();
    context.setData(unitData);
    await read();
    final Map<String, ExperimentVariables> index = context.index_;
    for (int i = 0; i < 2; ++i) {
      context.index_ = {};
      await read();
      context.index_ = index;
      await read();
    }
    expect(ids, [
      [5],
      [],
      [0],
      [],
      [0],
      []
    ]);
  });

  group('two names with equal installed switchbacks', () {
    Experiment named(String name) =>
        switchback(1, name, 2, hour)..fullOnVariant = 1;
    Experiment replacement(int id) =>
        asUnit(switchback(id, 'exp_sb', 2, hour))..fullOnVariant = 1;
    Future<int> read(Context context) async {
      context.getTreatment('exp_sb');
      return (await h.publishExposures(context)).length;
    }

    test('the one read last keeps the slots when the other is replaced',
        () async {
      final context = await create([named('exp_sb'), named('exp_other')]);
      h.clock.now = anchor + 10;
      expect(await read(context), 1);
      context.lookup = (_, __) => context.index_['exp_other'];
      expect(await read(context), 0);
      context.setData(dataOf([replacement(9), named('exp_other')]));
      expect(await read(context), 0);
    });

    test('one a lookup returns after replacing the other is exposed once',
        () async {
      final context = await create([named('exp_sb'), named('exp_other')]);
      h.clock.now = anchor + 10;
      expect(await read(context), 1);
      context.lookup = (_, __) => context.index_['exp_other'];
      expect(await read(context), 0);
      context.lookup = (_, __) {
        context.lookup = (_, __) => context.index_['exp_other'];
        context.setData(dataOf([replacement(9), named('exp_other')]));
        return context.index_['exp_other'];
      };
      expect([await read(context), await read(context), await read(context)],
          [1, 0, 0]);
    });

    test('a slot first exposed after a replacement is not repeated', () async {
      final context = await create([named('exp_sb'), named('exp_other')]);
      h.clock.now = anchor + 10;
      final ExperimentVariables? kept = context.index_['exp_sb'];
      expect(await read(context), 1);
      context.setData(dataOf([replacement(9), named('exp_other')]));
      h.clock.now = anchor + hour + 10;
      context.lookup = (_, __) => kept;
      expect(await read(context), 1);
      context.lookup = (_, __) => context.index_['exp_other'];
      expect(await read(context), 0);
    });

    test('a copy of the other is that one', () async {
      final context = await create([replacement(9), named('exp_other')]);
      h.clock.now = anchor + 10;
      final Experiment copy = named('exp_other');
      context.lookup = (_, __) => ExperimentVariables()
        ..data = copy
        ..variables = ownVariables;
      expect(await read(context), 1);
      context.setData(dataOf([replacement(8), named('exp_other')]));
      expect(await read(context), 0);
    });
  });

  test('names served definitions of one name each keep theirs warm', () async {
    final context = await create([]);
    h.clock.now = anchor + 10;
    final definitions = {
      'exp_sb': switchback(1, 'exp_shared', 2, hour),
      'exp_other': switchback(2, 'exp_shared', 2, hour)
    };
    context.lookup = (name, _) => ExperimentVariables()
      ..data = definitions[name]!
      ..variables = ownVariables;
    definitions.keys.forEach(context.getTreatment);
    ContextCounters.reset();
    for (int i = 0; i < 3; ++i) {
      definitions.keys.forEach(context.getTreatment);
    }
    expect(ContextCounters.servedGridBuilds, 0);
  });

  test('warm unit reads of a former switchback\'s name stay on the fast paths',
      () async {
    h.clock.now = anchor + 10;
    final Context subclass = await create([sb(2, hour)]);
    final Context plain = await h.create(dataOf([sb(2, hour)]));
    for (final Context context in [subclass, plain]) {
      context.getTreatment('exp_sb');
      context.setData(dataOf([asUnit(sb(2, hour))..fullOnVariant = 1]));
      context.getTreatment('exp_sb');
      ContextCounters.reset();
      context.getTreatment('exp_sb');
      final bool isPlain = identical(context, plain);
      expect(ContextCounters.unitLookupChecks, isPlain ? 0 : 1);
      expect(ContextCounters.plainUnitHits, isPlain ? 1 : 0);
    }
  });
}
