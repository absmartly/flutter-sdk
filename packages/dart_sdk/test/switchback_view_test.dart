// A read through a wrapper of a warm switchback slot gets a view of the slot
// with the wrapper's variables: the view publishes and reads as the slot
// does. Also: a reentrant reinstall of an exposed unit decision.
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

  // a wrapper read of a warm overridden slot publishes it as overridden.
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

  // a wrapper read of a warm custom-assigned slot publishes custom.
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

  // a wrapper read of a warm non-strict audience-mismatch slot keeps the
  // flag on the published exposure.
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

  // a view of a slot with variables is read as having them by the
  // holdout-key variable path (_resolveVariableValue skips !_hasVariables).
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

  // a wrapper whose list has no entry (or null) for the
  // slot's arm serves no variables, warm as cold, not the installed ones.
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

  // the Assignment a wrapper's getAssignment returns for a
  // warm slot carries the slot's public identity fields, as an unwrapped one.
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

  // a lookup that reinstalls an overridden unit experiment over an
  // interim switchback, and returns it, does not expose the already-exposed
  // unit decision again (79ba307, main and an install before the read: none).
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
  // Every public field of the Assignment a wrapper's read returns is the
  // slot's, but its variables.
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

  // A wrapper with no variables for an arm that has none builds no view.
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
  // Every view handed out reads the slot's exposure, not the one it was
  // returned with.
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
}
