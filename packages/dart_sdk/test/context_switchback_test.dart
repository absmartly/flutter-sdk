// Port of java-sdk ContextSwitchbackTest (core-api, java-sdk#15). Java test
// names are kept so each case can be traced back. The concurrency and
// lock-deadlock cases have no Dart counterpart: a Context is used from one
// isolate and resolves synchronously.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:absmartly_dart/src/ab_smartly.dart';
import 'package:absmartly_dart/src/absmartly_sdk_config.dart';
import 'package:absmartly_dart/src/client.dart';
import 'package:absmartly_dart/src/client_config.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_event_logger.dart';
import 'package:absmartly_dart/src/context_publisher.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/http_client.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:absmartly_dart/src/internal/context_counters.dart';
import 'package:absmartly_dart/src/internal/hashing/hashing.dart';
import 'package:absmartly_dart/src/internal/sdk_call_depth.dart';
import 'package:absmartly_dart/src/internal/variant_assigner.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/context_holdout.dart';
import 'package:absmartly_dart/src/json/experiment.dart';
import 'package:absmartly_dart/src/json/experiment_variant.dart';
import 'package:absmartly_dart/src/json/exposure.dart';
import 'package:absmartly_dart/src/json/publish_event.dart';
import 'package:test/test.dart';

import 'legacy_models.dart';
import 'switchback_test_support.dart';

// Periods 0..11 of the raw cluster key "store-42" under seed (seedHi, seedLo),
// from java-sdk's independent Python reference (murmur3 over the platform
// formulas) that reproduces every golden-vectors.json case.
const List<int> expected2Arms = [0, 1, 0, 1, 1, 0, 1, 0, 1, 0, 0, 1];
const List<int> expected3Arms = [0, 2, 1, 2, 1, 0, 1, 2, 0, 1, 0, 2];
const List<int> expected10Arms = [8, 3, 7, 4, 2, 0, 5, 1, 9, 6, 3, 7];
// Same reference fed uidHash and the raw uid: what keying by the unit
// instead of the cluster value would serve.
const List<int> uidHash3Arms = [1, 2, 0, 2, 1, 0, 2, 0, 1, 1, 2, 0];
const List<int> uid3Arms = [2, 0, 1, 0, 1, 2, 1, 2, 0, 0, 1, 2];

const String assignVariant1 =
    '{"rules":[{"type":"assign","environments":[],"variant":1}]}';
const String assignVariant2 =
    '{"rules":[{"type":"assign","environments":[],"variant":2}]}';
// An audience the default context never matches (no "tier" attribute).
const String strictGoldAudience =
    '{"filter":[{"eq":[{"var":"tier"},{"value":"gold"}]}]}';

// Holdout 11 for uid under seed (13, 111); split decides whether uid is
// held out.
ContextHoldout holdout(List<double> split) => ContextHoldout(
    id: 11,
    name: 'holdout_a',
    unitType: unitType,
    iteration: 1,
    seedHi: 13,
    seedLo: 111,
    split: split);

// A rule win is published exactly like a unit experiment's: ruleOverride
// set, assigned false.
Exposure ruleExposure(String name, int variant, int exposedAt) =>
    exposure(1, name, variant, exposedAt, assigned: false, ruleOverride: true);

Exposure strictMismatchExposure(int exposedAt) =>
    exposure(1, 'exp_sb', 0, exposedAt,
        assigned: false, audienceMismatch: true);

// The branches of the java-sdk SWITCHBACK.md "Exposure flags" table: every
// branch an eligible-cluster switchback shares with a unit experiment.
enum ParityBranch {
  override,
  overrideOverStrictMismatch,
  rule,
  ruleOverStrictMismatch,
  strictMismatch,
  strictMismatchOverFullOn,
  strictMismatchOverTrafficMiss,
  nonStrictMismatch,
  fullOn,
  trafficMiss,
  custom,
  draw;

  void configureExperiment(Experiment experiment) {
    switch (this) {
      case overrideOverStrictMismatch:
      case ruleOverStrictMismatch:
      case strictMismatch:
        experiment.audience = strictGoldAudience;
        experiment.audienceStrict = true;
        break;
      case strictMismatchOverFullOn:
        experiment.audience = strictGoldAudience;
        experiment.audienceStrict = true;
        experiment.fullOnVariant = 2;
        break;
      case strictMismatchOverTrafficMiss:
        experiment.audience = strictGoldAudience;
        experiment.audienceStrict = true;
        experiment.trafficSplit = [1.0, 0.0];
        break;
      case nonStrictMismatch:
        experiment.audience = strictGoldAudience;
        break;
      case fullOn:
        experiment.fullOnVariant = 2;
        break;
      case trafficMiss:
        experiment.trafficSplit = [1.0, 0.0];
        break;
      default:
        break;
    }
    if (this == rule || this == ruleOverStrictMismatch) {
      experiment.assignmentRules = assignVariant2;
    }
  }

  void configureContext(Context context) {
    if (this == override || this == overrideOverStrictMismatch) {
      context.setOverride('exp_parity', 2);
    } else if (this == custom) {
      context.setCustomAssignment('exp_parity', 2);
    }
  }
}

// Columns: assigned, eligible, overridden, fullOn, custom, audienceMismatch,
// ruleOverride.
const Map<ParityBranch, List<bool>> exposureFlags = {
  ParityBranch.override: [false, true, true, false, false, false, false],
  ParityBranch.overrideOverStrictMismatch: [
    false,
    true,
    true,
    false,
    false,
    false,
    false
  ],
  ParityBranch.rule: [false, true, false, false, false, false, true],
  ParityBranch.ruleOverStrictMismatch: [
    false,
    true,
    false,
    false,
    false,
    false,
    true
  ],
  ParityBranch.strictMismatch: [false, true, false, false, false, true, false],
  ParityBranch.strictMismatchOverFullOn: [
    false,
    true,
    false,
    false,
    false,
    true,
    false
  ],
  ParityBranch.strictMismatchOverTrafficMiss: [
    false,
    true,
    false,
    false,
    false,
    true,
    false
  ],
  ParityBranch.nonStrictMismatch: [
    true,
    true,
    false,
    false,
    false,
    true,
    false
  ],
  ParityBranch.fullOn: [true, true, false, true, false, false, false],
  ParityBranch.trafficMiss: [true, false, false, false, false, false, false],
  ParityBranch.custom: [true, true, false, false, true, false, false],
  ParityBranch.draw: [true, true, false, false, false, false, false],
};

// The variant each branch serves at anchor + 2 * hour + 3 (period 2, whose
// 3-arm draw is 1). Override, rule, full-on and custom all force arm 2, which
// differs from both control and the draw.
final Map<ParityBranch, int> expectedVariant = {
  ParityBranch.override: 2,
  ParityBranch.overrideOverStrictMismatch: 2,
  ParityBranch.rule: 2,
  ParityBranch.ruleOverStrictMismatch: 2,
  ParityBranch.strictMismatch: 0,
  ParityBranch.strictMismatchOverFullOn: 0,
  ParityBranch.strictMismatchOverTrafficMiss: 0,
  ParityBranch.nonStrictMismatch: expected3Arms[2],
  ParityBranch.fullOn: 2,
  ParityBranch.trafficMiss: 0,
  ParityBranch.custom: 2,
  ParityBranch.draw: expected3Arms[2],
};

List<bool> flagsOf(Exposure e) => [
      e.assigned,
      e.eligible,
      e.overridden,
      e.fullOn,
      e.custom,
      e.audienceMismatch,
      e.ruleOverride
    ];

void main() {
  late Harness h;

  setUp(() {
    h = Harness();
  });

  // The cluster identity is the raw attribute value, neither hashed nor the
  // unit uid.
  test('clusterIdentityIsTheRawClusterValue', () async {
    expect(String.fromCharCodes(Hashing.hashUnit(uid)), uidHash);

    final context = await h.create(dataOf([sb(3, hour)]));
    final served = h.peekSchedule(context, 'exp_sb', hour, 12);

    expect(served, expected3Arms);
    expect(served, isNot(uidHash3Arms));
    expect(served, isNot(uid3Arms));
    final String hashedKey = String.fromCharCodes(Hashing.hashUnit(clusterKey));
    bool hashedDiffers = false;
    for (int i = 0; i < 12; ++i) {
      expect(served[i], draw(clusterKey, i, 3));
      hashedDiffers |= draw(hashedKey, i, 3) != served[i];
    }
    expect(hashedDiffers, isTrue);
  });

  test('servesTwoThreeAndTenArmPermutations', () async {
    final context = await h.create(dataOf([
      switchback(1, 'exp_2', 2, hour),
      switchback(2, 'exp_3', 3, hour),
      switchback(3, 'exp_10', 10, hour),
    ]));

    expect(h.peekSchedule(context, 'exp_2', hour, 12), expected2Arms);
    expect(h.peekSchedule(context, 'exp_3', hour, 12), expected3Arms);
    expect(h.peekSchedule(context, 'exp_10', hour, 12), expected10Arms);
  });

  test('oneHourBoundaryAtExactEdgeMilliseconds', () async {
    final context = await h.create(dataOf([sb(2, hour)]));

    final cases = {
      anchor - 1: 0,
      anchor: expected2Arms[0],
      anchor + hour - 1: expected2Arms[0],
      anchor + hour: expected2Arms[1],
      anchor + 3 * hour - 1: expected2Arms[2],
      anchor + 3 * hour: expected2Arms[3],
    };
    cases.forEach((now, variant) {
      h.clock.now = now;
      expect(context.peekTreatment('exp_sb'), variant, reason: '$now');
    });
  });

  test('twentyFourHourBoundaryAtExactEdgeMilliseconds', () async {
    final context = await h.create(dataOf([sb(2, day)]));

    final cases = {
      anchor - 1: 0,
      anchor: expected2Arms[0],
      anchor + hour: expected2Arms[0],
      anchor + day - 1: expected2Arms[0],
      anchor + day: expected2Arms[1],
      anchor + 4 * day - 1: expected2Arms[3],
      anchor + 4 * day: expected2Arms[4],
    };
    cases.forEach((now, variant) {
      h.clock.now = now;
      expect(context.peekTreatment('exp_sb'), variant, reason: '$now');
    });
  });

  // switchbackStartAt is the anchor, never rounded; before it the experiment
  // is an ineligible control that records no exposure. An anchor that is not
  // hour aligned is unservable: ineligible control in every period.
  test('unalignedStartIsUnservableAndPreAnchorIsIneligible', () async {
    final aligned = switchback(1, 'exp_aligned', 2, hour)
      ..switchbackStartAt = anchor + hour;
    const int start = anchor + 1234567;
    final unaligned = switchback(2, 'exp_unaligned', 2, hour)
      ..switchbackStartAt = start;
    final context = await h.create(dataOf([aligned, unaligned]));

    for (final now in [anchor, start - 1, start, anchor + hour - 1]) {
      h.clock.now = now;
      expect(context.getTreatment('exp_aligned'), 0);
      expect(context.getTreatment('exp_unaligned'), 0);
    }
    expect(context.getPendingCount(), 0);
    for (int i = 1; i < 4; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.getTreatment('exp_aligned'), expected2Arms[i - 1]);
      expect(context.getTreatment('exp_unaligned'), 0);
      h.clock.now = start + i * hour;
      expect(context.getTreatment('exp_unaligned'), 0);
    }

    expect(await h.publishExposures(context), [
      exposure(1, 'exp_aligned', expected2Arms[0], anchor + hour),
      exposure(1, 'exp_aligned', expected2Arms[1], anchor + 2 * hour),
      exposure(1, 'exp_aligned', expected2Arms[2], anchor + 3 * hour),
    ]);
  });

  test('anchorNotOnAnHourBoundaryIsUnservableOnGetAndPost', () async {
    const int maxAnchor = 253402300800000;
    // Long.MAX_VALUE - (Long.MAX_VALUE % HOUR), written so it compiles to JS.
    final int maxAligned = int.parse('9223372036853600000');
    for (final startAt in [
      anchor + 1,
      anchor - 1,
      anchor + 30 * 60000,
      anchor + hour - 1,
      -hour,
      -1,
      maxAnchor,
      maxAnchor + hour,
      maxAligned,
    ]) {
      final harness = Harness(now: 0);
      final experiment = sb(2, hour)..switchbackStartAt = startAt;
      final context = await harness.create(dataOf([experiment]));
      for (final now in [
        0,
        anchor,
        anchor + 2 * hour + 1,
        startAt,
        startAt + hour,
        maxAnchor + day
      ]) {
        harness.clock.now = now;
        expect(context.getTreatment('exp_sb'), 0, reason: '$startAt $now');
        expect(context.getVariableValue('sb.arm', -1), 0);
      }
      expect(context.getPendingCount(), 0, reason: '$startAt');
      await context.publish();
      expect(harness.publisher.events, isEmpty);
    }

    // In-range hour-aligned anchors, including 0 and the last hour before the
    // bound, serve.
    for (final startAt in [0, anchor, maxAnchor - hour]) {
      final harness = Harness(now: startAt + hour);
      final experiment = sb(2, hour)..switchbackStartAt = startAt;
      final context = await harness.create(dataOf([experiment]));
      expect(context.getTreatment('exp_sb'), expected2Arms[1],
          reason: '$startAt');
      expect(context.getPendingCount(), 1);
    }
  });

  test('nullStartAtIsIneligibleAndNeverFallsBackToUnitAssignment', () async {
    final context =
        await h.create(dataOf([sb(2, hour)..switchbackStartAt = null]));

    for (int i = 0; i < 4; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.getTreatment('exp_sb'), 0);
      expect(context.getVariableValue('sb.arm', -1), 0);
    }
    expect(context.getPendingCount(), 0);
  });

  test('samePeriodIsCachedAndNextPeriodRollsOverWithOneExposureEach', () async {
    final context = await h.create(dataOf([sb(2, hour)]));

    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);
    h.clock.now = anchor + hour - 1;
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.peekTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);

    h.clock.now = anchor + hour;
    expect(context.peekTreatment('exp_sb'), expected2Arms[1]);
    expect(context.getPendingCount(), 1);
    expect(context.getTreatment('exp_sb'), expected2Arms[1]);
    expect(context.getPendingCount(), 2);
    h.clock.now = anchor + hour + 30 * 60000;
    expect(context.getTreatment('exp_sb'), expected2Arms[1]);
    expect(context.getPendingCount(), 2);

    expect(await h.publishExposures(context), [
      exposure(1, 'exp_sb', expected2Arms[0], anchor + 10),
      exposure(1, 'exp_sb', expected2Arms[1], anchor + hour),
    ]);
  });

  test('variableLookupsFollowThePeriodAndExposeOncePerPeriod', () async {
    final context = await h.create(dataOf([sb(3, hour)]));

    expect(context.getVariableKeys(), {
      'sb.arm': ['exp_sb']
    });
    expect(context.getExperiments(), ['exp_sb']);

    for (int i = 0; i < 3; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.peekVariableValue('sb.arm', -1), expected3Arms[i]);
      expect(context.getVariableValue('sb.arm', -1), expected3Arms[i]);
      expect(context.getVariableValue('sb.arm', -1), expected3Arms[i]);
      expect(context.getTreatment('exp_sb'), expected3Arms[i]);
    }
    expect(context.getPendingCount(), 3);
  });

  // No unit of a linked type: the experiment does not apply and records
  // nothing. unitType is never a fallback.
  test('missingClusterUnitIsUnassignedWithoutFallback', () async {
    final context = await h.create(dataOf([sb(2, hour)..unitType = 'user_id']),
        units: {'user_id': uid});

    for (int i = 0; i < 3; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.peekTreatment('exp_sb'), 0);
      expect(context.getTreatment('exp_sb'), 0);
      expect(context.getVariableValue('sb.arm', -1), -1);
    }
    expect(context.getPendingCount(), 0);

    context.setUnit(unitType, uid);
    expect(context.getTreatment('exp_sb'), expected2Arms[2]);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[2], anchor + 2 * hour)]);
  });

  // An override on a switchback with no linked unit is kept by setUnit until
  // exposed, and an exposed one is kept for good, as for a unit experiment.
  test('setUnitKeepsAnExposedOverrideOfANotApplyingSwitchback', () async {
    final context = await h.create(dataOf([sb(2, hour)..unitType = 'user_id']),
        units: {'user_id': uid});
    context.setOverride('exp_sb', 1);
    expect(context.getTreatment('exp_sb'), 1);
    final exposed = context.getAssignment('exp_sb');
    context.setUnit(unitType, uid);
    expect(context.getAssignment('exp_sb'), same(exposed));
    expect(await h.publishExposures(context), [
      exposure(1, 'exp_sb', 1, anchor, assigned: false, overridden: true),
    ]);
  });

  test('fullOnServesTheFullOnVariantInEveryPeriod', () async {
    final context = await h.create(dataOf([sb(3, hour)..fullOnVariant = 2]));

    for (int i = 0; i < 4; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.getTreatment('exp_sb'), 2);
    }
    final exposures = await h.publishExposures(context);
    expect(exposures, hasLength(4));
    for (final e in exposures) {
      expect(e.variant, 2);
      expect(e.fullOn, isTrue);
    }
  });

  test('overrideAndCustomAssignmentWinInEveryPeriod', () async {
    final context = await h.create(dataOf([
      switchback(1, 'exp_override', 3, hour),
      switchback(2, 'exp_custom', 3, hour),
    ]));
    context.setOverride('exp_override', 7);
    context.setCustomAssignment('exp_custom', 2);

    for (int i = 0; i < 3; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.getTreatment('exp_override'), 7);
      expect(context.getTreatment('exp_custom'), 2);
    }
    final exposures = await h.publishExposures(context);
    // Each period has its own slot, so each exposes once.
    expect(exposures, hasLength(6));
    for (final e in exposures) {
      if (e.name == 'exp_override') {
        expect(e.overridden, isTrue);
        expect(e.variant, 7);
      } else {
        expect(e.custom, isTrue);
        expect(e.variant, 2);
      }
    }
  });

  // Traffic eligibility uses the per-unit traffic hash, so it matches a
  // unit-randomized twin with the same traffic seed and stays fixed across
  // periods.
  test('trafficEligibilityIsClusterSticky', () async {
    int eligibleCount = 0;
    int ineligibleCount = 0;
    for (int u = 0; u < 24; ++u) {
      final harness = Harness();
      final sbExperiment = switchback(1, 'exp_sb', 2, hour)
        ..trafficSplit = [0.5, 0.5];
      final twin = asUnit(switchback(2, 'exp_unit', 2, hour))
        ..trafficSplit = [0.5, 0.5];
      final context = await harness
          .create(dataOf([sbExperiment, twin]), units: {unitType: 'store_$u'});
      context.getTreatment('exp_unit');
      for (int i = 0; i < 4; ++i) {
        harness.clock.now = anchor + i * hour;
        context.getTreatment('exp_sb');
      }

      final exposures = await harness.publishExposures(context);
      expect(exposures, hasLength(5));
      final bool twinEligible = exposures[0].eligible;
      for (int i = 1; i < exposures.length; ++i) {
        expect(exposures[i].name, 'exp_sb');
        expect(exposures[i].eligible, twinEligible);
        if (!twinEligible) {
          expect(exposures[i].variant, 0);
        }
      }
      twinEligible ? ++eligibleCount : ++ineligibleCount;
    }
    expect(eligibleCount, greaterThan(0));
    expect(ineligibleCount, greaterThan(0));
  });

  test('unitExperimentsAreUnaffected', () async {
    final unit = sb(2, hour)..randomizationType = 'unit';
    final absent = switchback(1, 'exp_absent', 2, hour)
      ..randomizationType = null;
    final context = await h.create(dataOf([unit, absent]));
    final variant = context.getTreatment('exp_sb');
    final absentVariant = context.getTreatment('exp_absent');
    for (int i = 1; i < 6; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.getTreatment('exp_sb'), variant);
      expect(context.getTreatment('exp_absent'), absentVariant);
    }
    expect(context.getPendingCount(), 2);
  });

  test('refreshInvalidatesWhenGridFieldsChangeButNotForAnalysisOnlyFields',
      () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);

    await h.refreshTo(context, [
      sb(2, hour)
        ..switchbackBurnInDurationMs = 600000
        ..switchbackBurnOutDurationMs = 300000
        ..switchbackCarryoverDurationMs = 900000
        ..switchbackEstimand = 'other'
    ]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);

    // Same period index 0 under both grids, so only the config comparison
    // can invalidate.
    await h.refreshTo(context, [sb(2, 2 * hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 2);

    await h.refreshTo(
        context, [sb(2, 2 * hour)..switchbackDesignType = 'other_design']);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 3);

    await h.refreshTo(context, [sb(2, 2 * hour)..randomizationType = 'unit']);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 4);

    await h.refreshTo(context, [sb(2, 2 * hour)]);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 5);

    // The cluster map (types, paths and their order) and the allow-list are
    // identity.
    await h.refreshTo(context, [
      sb(2, 2 * hour)..switchbackClusters = {unitType: "'store_key'"}
    ]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 6);

    await h.refreshTo(context, [
      sb(2, 2 * hour)
        ..switchbackClusters = {unitType: "'store_key'", 'device_id': 'city'}
    ]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 7);

    final reordered = {'device_id': 'city', unitType: "'store_key'"};
    await h
        .refreshTo(context, [sb(2, 2 * hour)..switchbackClusters = reordered]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 8);

    await h.refreshTo(context, [
      sb(2, 2 * hour)
        ..switchbackClusters = reordered
        ..switchbackClusterValues = [clusterKey]
    ]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 9);

    // An unrelated unitType edit is not identity: switchbacks never read it.
    await h.refreshTo(context, [
      sb(2, 2 * hour)
        ..switchbackClusters = reordered
        ..switchbackClusterValues = [clusterKey]
        ..unitType = 'anything'
    ]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 9);
  });

  test('refreshSettingStartAtStartsTheGrid', () async {
    final context =
        await h.create(dataOf([sb(2, hour)..switchbackStartAt = null]));
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 0);

    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);
  });

  // Holdouts never apply to a switchback: a holdout that would hold the unit
  // out neither suppresses the switchback nor records its own exposure
  // through it.
  test('holdoutSuppressionAndExposureSpanPeriods', () async {
    final context = await h.create(ContextData(experiments: [
      sb(2, hour)..holdoutIds = [11]
    ], holdouts: [
      holdout(const [0.1, 0.9])
    ]));
    for (int i = 0; i < 3; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.getTreatment('exp_sb'), expected2Arms[i]);
      expect(context.getVariableValue('sb.arm', -1), expected2Arms[i]);
    }

    expect(await h.publishExposures(context), [
      exposure(1, 'exp_sb', expected2Arms[0], anchor),
      exposure(1, 'exp_sb', expected2Arms[1], anchor + hour),
      exposure(1, 'exp_sb', expected2Arms[2], anchor + 2 * hour),
    ]);
    // The covered unit experiment twin is held out by the same holdout, so
    // the fixture does hold uid out.
    final twin = await Harness().create(ContextData(experiments: [
      asUnit(sb(2, hour))..holdoutIds = [11]
    ], holdouts: [
      holdout(const [0.1, 0.9])
    ]));
    expect(twin.getTreatment('exp_sb'), 0);
    expect(twin.getAssignment('exp_sb').variant, 0);
  });

  // A rule matches for every experiment, switchbacks included, so it assigns
  // its variant even before the anchor, with ruleOverride set and recorded.
  test('assignmentRuleOverridesTheSchedule', () async {
    for (int u = 0; u < 10; ++u) {
      final harness = Harness(now: anchor - 1);
      final context = await harness.create(
          dataOf([sb(2, hour)..assignmentRules = assignVariant1]),
          units: {unitType: 'user-$u'});
      expect(context.getTreatment('exp_sb'), 1);
      expect(context.getVariableValue('sb.arm', -1), 1);
      // The rule also beats every period's schedule draw.
      for (int i = 0; i < 4; ++i) {
        harness.clock.now = anchor + i * hour;
        expect(context.getTreatment('exp_sb'), 1);
      }
      expect(await harness.publishExposures(context), [
        ruleExposure('exp_sb', 1, anchor - 1),
        for (int i = 0; i < 4; ++i) ruleExposure('exp_sb', 1, anchor + i * hour)
      ]);
    }
  });

  // An unservable schedule only replaces the draw: full-on and a matching
  // rule still apply and are recorded.
  test('unservableOnlyReplacesTheVariantDrawNotFullOnOrRules', () async {
    final fullOn = switchback(1, 'sb_full_on', 2, hour)
      ..switchbackStartAt = null
      ..fullOnVariant = 1;
    final rules = switchback(2, 'sb_rules', 2, hour)
      ..switchbackPeriodMs = 0
      ..assignmentRules = assignVariant1;
    final unalignedRules = switchback(3, 'sb_unaligned_rules', 2, hour)
      ..switchbackStartAt = anchor + 1
      ..assignmentRules = assignVariant1;
    final context = await h.create(dataOf([fullOn, rules, unalignedRules]),
        units: {unitType: '15'});

    expect(context.getTreatment('sb_full_on'), 1);
    expect(context.getTreatment('sb_rules'), 1);
    expect(context.getTreatment('sb_unaligned_rules'), 1);
    expect(await h.publishExposures(context), [
      exposure(1, 'sb_full_on', 1, anchor, fullOn: true),
      exposure(2, 'sb_rules', 1, anchor, assigned: false, ruleOverride: true),
      exposure(3, 'sb_unaligned_rules', 1, anchor,
          assigned: false, ruleOverride: true),
    ]);
  });

  // Rules are evaluated only for an eligible cluster.
  test('assignmentRulesDoNotApplyToAnIneligibleCluster', () async {
    final context = await h.create(dataOf([
      sb(2, hour)
        ..assignmentRules = assignVariant1
        ..switchbackClusterValues = ['other-store']
    ]));
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getPendingCount(), 0);
  });

  // A split rule randomizes over the serving unit, not over the payload's
  // unitType.
  test('splitRuleRandomizesOverTheServingUnit', () async {
    int ones = 0;
    for (int u = 0; u < 32; ++u) {
      final harness = Harness();
      final String storeUid = 'store-$u';
      final int expected = VariantAssigner(Hashing.hashUnit(storeUid))
          .assign([0.5, 0.5], seedHi, seedLo);
      final context = await harness.create(
          dataOf([
            sb(2, hour)
              ..unitType = 'user_id'
              ..assignmentRules =
                  '{"rules":[{"type":"split","environments":[],"percentages":"50/50"}]}'
          ]),
          units: {unitType: storeUid, 'user_id': 'fixed-user'});
      expect(context.getTreatment('exp_sb'), expected, reason: storeUid);
      expect(await harness.publishExposures(context),
          [ruleExposure('exp_sb', expected, anchor)],
          reason: storeUid);
      ones += expected;
    }
    expect(ones, inExclusiveRange(0, 32));
  });

  test('audienceStrictMismatchIsRecordedAsControl', () async {
    final context = await h.create(dataOf([
      sb(2, hour)
        ..audience = strictGoldAudience
        ..audienceStrict = true
    ]));
    h.clock.now = anchor + hour;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context),
        [strictMismatchExposure(anchor + hour)]);
  });

  // Exact wire form of a switchback strict audience mismatch. Runs in period
  // 1, whose draw is 1, so variant 0 is the strict mismatch's control.
  test('audienceStrictMismatchExposureSerializesExactly', () async {
    final context = await h.create(dataOf([
      sb(2, hour)
        ..audience = strictGoldAudience
        ..audienceStrict = true
    ]));
    expect(expected2Arms[1], 1);
    h.clock.now = anchor + hour + 5;
    context.getTreatment('exp_sb');
    h.clock.now = anchor + hour + 9;
    await context.publish();

    expect(
        serialize(h.publisher.events.single),
        '{"hashed":true,"units":[{"type":"store_id","uid":"$uidHash"}],'
        '"publishedAt":${anchor + hour + 9},'
        '"exposures":['
        '{"id":1,"name":"exp_sb","unit":"store_id","variant":0,"exposedAt":${anchor + hour + 5},'
        '"assigned":false,"eligible":true,"overridden":false,"fullOn":false,"custom":false,'
        '"audienceMismatch":true,"ruleOverride":false}'
        '],"goals":[],'
        '"attributes":[{"name":"$clusterPath","value":"$clusterKey","setAt":$anchor}]}');
  });

  // The audience check comes before the period check, so a strict mismatch
  // before the anchor is recorded.
  test('audienceStrictMismatchBeforeTheAnchorIsRecorded', () async {
    final harness = Harness(now: anchor - 1);
    final context = await harness.create(dataOf([
      sb(2, hour)
        ..audience = strictGoldAudience
        ..audienceStrict = true
    ]));
    expect(context.getTreatment('exp_sb'), 0);
    expect(await harness.publishExposures(context),
        [strictMismatchExposure(anchor - 1)]);
  });

  test('audienceStrictMismatchWithAnUnservableScheduleIsRecorded', () async {
    final harness = Harness(now: anchor + hour + 3);
    final context = await harness.create(dataOf([
      sb(2, hour)
        ..audience = strictGoldAudience
        ..audienceStrict = true
        ..switchbackStartAt = null
    ]));
    expect(context.getTreatment('exp_sb'), 0);
    expect(await harness.publishExposures(context),
        [strictMismatchExposure(anchor + hour + 3)]);
  });

  // A missing or unreadable cluster map takes the legacy path, which returns
  // an ineligible control before the audience is evaluated.
  test('audienceStrictMismatchWithAMissingOrUnreadableClusterMapRecordsNothing',
      () async {
    for (final clusters in [
      null,
      {unitType: "'geo"}
    ]) {
      final harness = Harness(now: anchor + hour + 3);
      final context = await harness.create(dataOf([
        sb(2, hour)
          ..audience = strictGoldAudience
          ..audienceStrict = true
          ..switchbackClusters = clusters
      ]));
      expect(context.getTreatment('exp_sb'), 0, reason: '$clusters');
      expect(context.getPendingCount(), 0, reason: '$clusters');
    }
  });

  // A strict-mismatched switchback is not assigned, so on a shared variable
  // key it gives way to the next experiment that declares the key.
  test('strictMismatchedSwitchbackGivesWayOnASharedVariableKey', () async {
    final sbExperiment = sb(2, hour)
      ..audience = strictGoldAudience
      ..audienceStrict = true;
    final unit = asUnit(switchback(2, 'exp_unit', 2, hour))
      ..variants = [
        ExperimentVariant(name: 'A', config: '{"sb.arm":10}'),
        ExperimentVariant(name: 'B', config: '{"sb.arm":11}'),
      ]
      ..fullOnVariant = 1;
    h.clock.now = anchor + hour + 3;
    final context = await h.create(dataOf([sbExperiment, unit]));
    expect(context.getVariableKeys(), {
      'sb.arm': ['exp_sb', 'exp_unit']
    });

    expect(context.peekVariableValue('sb.arm', -1), 11);
    expect(context.getPendingCount(), 0);
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context),
        [exposure(2, 'exp_unit', 1, anchor + hour + 3, fullOn: true)]);
  });

  test('strictMismatchedSwitchbackAloneOnAVariableKeyReturnsTheDefault',
      () async {
    h.clock.now = anchor + hour + 3;
    final context = await h.create(dataOf([
      sb(2, hour)
        ..audience = strictGoldAudience
        ..audienceStrict = true
    ]));
    expect(context.peekVariableValue('sb.arm', -1), -1);
    expect(context.getVariableValue('sb.arm', -1), -1);
    expect(context.getPendingCount(), 0);
  });

  // The same branch run on a unit experiment and on an eligible-cluster
  // switchback publishes the same exposure, apart from the unit and the
  // variant, and both match the table.
  group('exposureFlagsMatchAUnitExperimentForEveryBranch', () {
    Future<Exposure> exposeOnce(Experiment experiment, ParityBranch b) async {
      final harness = Harness(now: anchor + 2 * hour + 3);
      b.configureExperiment(experiment);
      final context = await harness.create(dataOf([experiment]));
      b.configureContext(context);
      context.getTreatment('exp_parity');
      final exposures = await harness.publishExposures(context);
      expect(exposures, hasLength(1), reason: b.name);
      return exposures.single;
    }

    for (final branch in ParityBranch.values) {
      test(branch.name, () async {
        expect(expected3Arms[2], 1);
        final unitExposure = await exposeOnce(
            asUnit(switchback(1, 'exp_parity', 3, hour)), branch);
        final sbExposure =
            await exposeOnce(switchback(1, 'exp_parity', 3, hour), branch);

        expect(flagsOf(unitExposure), exposureFlags[branch], reason: 'unit');
        expect(flagsOf(sbExposure), exposureFlags[branch],
            reason: 'switchback');
        expect(sbExposure.variant, expectedVariant[branch]);
        if (branch != ParityBranch.draw &&
            branch != ParityBranch.nonStrictMismatch) {
          expect(unitExposure.variant, expectedVariant[branch]);
        }
        expect(sbExposure.id, unitExposure.id);
        expect(sbExposure.name, unitExposure.name);
        expect(sbExposure.exposedAt, unitExposure.exposedAt);
      });
    }
  });

  // A traffic miss on an eligible cluster is recorded: eligible=false,
  // variant 0, under the serving unit. An ineligible cluster records nothing.
  test('trafficMissOnAnEligibleClusterPublishesAnIneligibleExposure', () async {
    final miss = switchback(1, 'exp_miss', 2, hour)..trafficSplit = [1.0, 0.0];
    final ineligibleCluster = switchback(2, 'exp_cluster_ineligible', 2, hour)
      ..trafficSplit = [1.0, 0.0]
      ..switchbackClusterValues = ['other-store'];
    final context = await h.create(dataOf([miss, ineligibleCluster]));
    h.clock.now = anchor + 2 * hour + 3;
    expect(context.getTreatment('exp_miss'), 0);
    expect(context.getTreatment('exp_cluster_ineligible'), 0);
    expect(await h.publishExposures(context), [
      exposure(1, 'exp_miss', 0, anchor + 2 * hour + 3, eligible: false),
    ]);
  });

  test('customFieldValuesAndUnitLookupsWork', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    expect(context.getUnit(unitType), uid);
    expect(context.getCustomFieldKeys(), isEmpty);
    expect(context.getCustomFieldValue('exp_sb', 'missing'), isNull);
  });

  // Each experiment keeps entries for at most its two most recent periods.
  test('perPeriodCacheIsBounded', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    for (int i = 0; i < 50; ++i) {
      h.clock.now = anchor + i * hour;
      context.getTreatment('exp_sb');
    }
    expect(context.assignmentCache_, hasLength(2));
    expect(context.getPendingCount(), 50);
  });

  // A provider that edits and reinstalls the same Experiment: the grid it
  // installed is compared, not the object, so moving the start away and back
  // with no read in between still starts a new epoch, and the next read is
  // exposed again. An unchanged reinstall of that object keeps its slot.
  for (final field in ['start', 'period', 'iteration']) {
    test('aReusedExperimentWhose${field}ChangesAndRevertsIsExposedAgain',
        () async {
      final experiment = sb(2, hour);
      final context = await h.create(dataOf([experiment]));
      h.clock.now = anchor + 10;
      final int variant = context.getTreatment('exp_sb');
      expect(context.getPendingCount(), 1);

      await h.refreshTo(context, [experiment]);
      expect(context.getTreatment('exp_sb'), variant);
      expect(context.getPendingCount(), 1);

      void set(bool changed) {
        switch (field) {
          case 'start':
            experiment.switchbackStartAt = changed ? anchor - day : anchor;
            break;
          case 'period':
            experiment.switchbackPeriodMs = changed ? 2 * hour : hour;
            break;
          default:
            experiment.iteration = changed ? 2 : 1;
        }
      }

      set(true);
      await h.refreshTo(context, [experiment]);
      set(false);
      await h.refreshTo(context, [experiment]);
      expect(context.getTreatment('exp_sb'), variant);
      expect(context.getPendingCount(), 2);
    });
  }

  test('aClusterMapEditedInPlaceIsServedWhenReinstalled', () async {
    final experiment = sb(2, hour)..switchbackClusters = {unitType: 'city'};
    final context =
        await h.create(dataOf([experiment]), clusterAttribute: false);
    context.setAttribute('city', 'Faro');
    context.setAttribute('region', 'Lisboa');
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), draw('Faro', 0, 2));

    experiment.switchbackClusters![unitType] = 'region';
    h.dataProvider.next = dataOf([experiment]);
    await context.refresh();
    expect(context.peekTreatment('exp_sb'), draw('Lisboa', 0, 2));
  });

  test('a superseded read cannot replace the installed grid slot', () async {
    final gridA = sb(2, hour)..switchbackClusters = {unitType: 'city'};
    final gridB = sb(2, hour)
      ..iteration = 2
      ..switchbackClusters = {unitType: 'region'};
    late _HookingContext context;
    await h.create(dataOf([gridA]),
        attributes: {'city': clusterKey, 'region': 'Faro'},
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                hookIn: 'getUnitHash', peekAfterSuper: 'getAssignment'));
    final oldArm = draw(clusterKey, 0, 2);
    final newArm = draw('Faro', 0, 2);
    expect(newArm, isNot(oldArm));
    int? nestedArm;
    context.onLookup = (_) {
      context.onLookup = null;
      context.setData(dataOf([gridB]));
      nestedArm = context.peekTreatment('exp_sb');
    };
    expect(context.peekTreatment('exp_sb'), oldArm);
    expect(nestedArm, newArm);
    expect(context.getTreatment('exp_sb'), newArm);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', newArm, anchor)]);
  });

  for (final nested in [false, true]) {
    test(
        'an unchanged reinstall during a cold read keeps one exposure (nested: $nested)',
        () async {
      final data = dataOf([sb(2, hour)]);
      late _HookingContext context;
      await h.create(data,
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  hookIn: 'getUnitHash', peekAfterSuper: 'getAssignment'));
      var reinstalled = false;
      context.onLookup = (_) {
        context.onLookup = null;
        context.setData(data);
        reinstalled = true;
        if (nested) {
          expect(context.getTreatment('exp_sb'), expected2Arms[0]);
        }
      };
      expect(context.getTreatment('exp_sb'), expected2Arms[0]);
      expect(reinstalled, isTrue);
      expect(context.getTreatment('exp_sb'), expected2Arms[0]);
      expect(await h.publishExposures(context),
          [exposure(1, 'exp_sb', expected2Arms[0], anchor)]);
    });
  }

  // A unit-only context reads no clock for a variable lookup. When an
  // override installs a switchback during it and a later override re-reads
  // the slot, the exposure keeps the reading of the read that returned it.
  test(
      'a switchback installed during a clockless variable lookup keeps its '
      'returned reading', () async {
    late _HookingContext context;
    await h.create(dataOf([asUnit(sb(2, hour))]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                hookIn: 'getVariableAssignment',
                peekAfterSuper: 'getAssignment'));
    h.clock.now = anchor + 10;
    context.onLookup = (_) {
      context.onLookup = null;
      context.setData(dataOf([sb(2, hour)]));
    };
    context.afterSuper = (_) {
      context.afterSuper = null;
      // The same period, so the peek re-reads the returned slot.
      h.clock.now = anchor + 20;
      context.peekTreatment('exp_sb');
    };
    expect(context.getVariableValue('sb.arm', -1), expected2Arms[0]);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[0], anchor + 10)]);
  });

  // A unit key on a payload that also has a switchback is a plain read: no
  // clock reading, as before switchbacks.
  test('a warm unit variable read beside a switchback reads no clock',
      () async {
    final unit = asUnit(switchback(2, 'exp_unit', 2, hour))
      ..unitType = unitType;
    unit.variants = [
      ExperimentVariant(name: 'A', config: '{"unit.key":0}'),
      ExperimentVariant(name: 'B', config: '{"unit.key":1}')
    ];
    final context = await h.create(dataOf([sb(2, hour), unit]));
    h.clock.now = anchor + 10;
    final int first = context.getVariableValue('unit.key', -1);
    final int reads = h.clock.reads;
    ContextCounters.reset();
    for (int i = 0; i < 3; ++i) {
      expect(context.getVariableValue('unit.key', -1), first);
    }
    expect(h.clock.reads, reads);
    expect(ContextCounters.plainUnitHits, 3);
  });

  // An exact context's clockless variable lookup leaves no earlier reading
  // behind: a switchback a caller index installs during it is stamped at its
  // own read.
  test('a clockless lookup on an exact context does not reuse an old reading',
      () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 2 * hour + 1000;
    context.getVariableValue('sb.arm', -1);
    context.setData(dataOf([asUnit(sb(2, hour))]));
    h.clock.now += 60000;
    final index = _InstallingIndex(context)
      ..install = dataOf([sb(2, hour)..iteration = 2]);
    context.index_ = index;
    context.getVariableValue('sb.arm', -1);
    final published = await h.publishExposures(context);
    expect(published.last.exposedAt, anchor + 2 * hour + 61000);
  });

  test('every read releases the read instants it held', () async {
    late Context context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _TwoReadContext(
                clock, config, data, provider, publisher, logger, false));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    context.getVariableValue('sb.arm', -1);
    expect(guardEntriesForTest(context), 0);
  });

  // An override answering with its own ExperimentVariables over the
  // installed data, as 2.x allowed, serves the switchback's schedule.
  test('a switchback read through a wrapping override serves its schedule',
      () async {
    late _WrappingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _WrappingContext(
                clock, config, data, provider, publisher, logger));
    expect(h.peekSchedule(context, 'exp_sb', hour, 12), expected2Arms);
    h.clock.now = anchor + 3 * hour;
    expect(context.getTreatment('exp_sb'), expected2Arms[3]);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[3], anchor + 3 * hour)]);
  });

  // The same wrapper over a definition a reentrant regrid replaced reads the
  // replaced generation's slot once, and exposes under the new grid once.
  for (final wrapNew in [false, true]) {
    test(
        'a wrapping override over a reentrant regrid exposes once per grid '
        '(${wrapNew ? 'new' : 'old'} definition)', () async {
      late _WrappingContext context;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _WrappingContext(
                  clock, config, data, provider, publisher, logger));
      h.clock.now = anchor + 10;
      context.getTreatment('exp_sb');
      h.clock.now = anchor + 20;
      context.returnInstalled = wrapNew;
      context.install = dataOf([sb(2, 2 * hour)]);
      context.getTreatment('exp_sb');
      context.getTreatment('exp_sb');
      context.peekTreatment('exp_sb');
      expect(await h.publishExposures(context), hasLength(2));
    });
  }

  // A copy of the installed switchback built from its data map is that
  // switchback: an equivalent reinstall during its lookup exposes nothing
  // more; a new iteration exposes once.
  for (final change in ['none', 'same', 'iteration', 'regrid']) {
    for (final wrapNew in [true, false]) {
      test(
          'a data-copying override over a reentrant $change install '
          '(${wrapNew ? 'new' : 'old'} definition)', () async {
        late _WrappingContext context;
        await h.create(dataOf([sb(2, hour)]),
            subclass: (clock, config, data, provider, publisher, logger) =>
                context = _WrappingContext(
                    clock, config, data, provider, publisher, logger)
                  ..copyData = true);
        h.clock.now = anchor + 10;
        context.getTreatment('exp_sb');
        h.clock.now = anchor + 20;
        if (change != 'none') {
          context.returnInstalled = wrapNew;
          context.install = dataOf([
            sb(2, change == 'regrid' ? 2 * hour : hour)
              ..iteration = change == 'iteration' ? 2 : 1
          ]);
        }
        context.getTreatment('exp_sb');
        context.getTreatment('exp_sb');
        context.peekTreatment('exp_sb');
        expect(await h.publishExposures(context),
            hasLength(change == 'iteration' || change == 'regrid' ? 2 : 1));
      });
    }
  }

  // A switchback only an override serves, absent from the payload or in
  // place of a unit experiment, keeps its slots across reads: one exposure.
  for (final inPlaceOfUnit in [false, true]) {
    test(
        'an injected switchback exposes once '
        '(${inPlaceOfUnit ? 'in place of a unit experiment' : 'absent'})',
        () async {
      final injected = Experiment.fromMap(sb(2, hour).toMap()
        ..['name'] = inPlaceOfUnit ? 'exp_unit' : 'exp_injected'
        ..['id'] = 77);
      late _InjectingContext context;
      await h.create(
          dataOf([
            sb(2, hour),
            if (inPlaceOfUnit)
              asUnit(switchback(77, 'exp_unit', 2, hour))..unitType = unitType
          ]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, injected));
      for (int i = 1; i <= 5; ++i) {
        h.clock.now = anchor + 2 * hour + 7 * i;
        context.getTreatment(injected.name);
      }
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  // An override that keeps answering with the definition it held before a
  // refresh: one exposure for it, one more once the installed definition is
  // read, as for a refresh between the reads.
  for (final change in ['same', 'iteration', 'period', 'traffic']) {
    test('an override frozen on a definition across a $change refresh',
        () async {
      late _InjectingContext context;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, null));
      h.clock.now = anchor + 2 * hour + 1000;
      context.getTreatment('exp_sb');
      final held = context.index_['exp_sb']!.data;
      context.injected = Experiment.fromMap(held.toMap());
      context.setData(dataOf([
        change == 'period'
            ? sb(2, 2 * hour)
            : (sb(2, hour)
              ..iteration = change == 'iteration' ? 2 : 1
              ..trafficSplit = change == 'traffic' ? [0.5, 0.5] : [0.0, 1.0])
      ]));
      for (int i = 1; i <= 5; ++i) {
        h.clock.now += 7;
        context.getTreatment('exp_sb');
      }
      context.injected = null;
      for (int i = 1; i <= 3; ++i) {
        h.clock.now += 7;
        context.getTreatment('exp_sb');
      }
      expect(
          await h.publishExposures(context),
          hasLength(change == 'same'
              ? 1
              : change == 'traffic'
                  ? 2
                  : 3));
    });
  }

  // An assignment rule applies to a switchback an override serves, wrapped or
  // injected, as to an installed one; an unservable schedule exposes nothing.
  for (final injected in [false, true]) {
    test(
        'a rule and an unservable schedule through an '
        '${injected ? 'injecting' : 'wrapping'} override', () async {
      Experiment rule() => sb(2, hour)
        ..assignmentRules =
            '{"rules":[{"type":"assign","variant":1,"environments":[],"conditions":{"value":true}}]}';
      late _InjectingContext context;
      await h.create(dataOf([if (!injected) rule()]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(clock, config, data, provider,
                  publisher, logger, injected ? rule() : null)
                ..wrapInstalled = true);
      h.clock.now = anchor + 2 * hour + 1000;
      for (int i = 0; i < 3; ++i) {
        expect(context.getTreatment('exp_sb'), 1);
      }
      expect((await h.publishExposures(context)).map((e) => e.ruleOverride),
          [true]);

      final unservable = sb(2, hour)..switchbackStartAt = anchor + 1234;
      context.injected = injected ? unservable : null;
      context.setData(dataOf([if (!injected) unservable]));
      for (int i = 0; i < 3; ++i) {
        expect(context.getTreatment('exp_sb'), 0);
      }
      expect(await h.publishExposures(context), isEmpty);
    });
  }

  // A switchback whose rules depend on a split shorter than its arms has no
  // servable schedule, even under a matching installed grid.
  test('a served copy with a one-arm split is not servable', () async {
    late _InjectingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(clock, config, data, provider,
                publisher, logger, sb(2, hour)..split = [1.0]));
    h.clock.now = anchor + 2 * hour + 1000;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), isEmpty);
  });

  // A slot the read's own earlier state left in the cache is not a nested
  // read's: after setOverride, a lookup reinstalling equivalent data and
  // returning its earlier definition exposes the override once.
  for (final trigger in ['override', 'custom assignment']) {
    test('a $trigger meets an equivalent reinstall during its lookup',
        () async {
      late _ReinstallingContext context;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _ReinstallingContext(
                  clock, config, data, provider, publisher, logger)
                ..readNested = false);
      h.clock.now = anchor + 2 * hour + 1000;
      context.getTreatment('exp_sb');
      if (trigger == 'override') {
        context.setOverride('exp_sb', 1);
      } else {
        context.setCustomAssignment('exp_sb', 1);
      }
      context.install = dataOf([sb(2, hour)]);
      for (int i = 0; i < 3; ++i) {
        h.clock.now += 1000;
        context.getVariableValue('sb.arm', -1);
      }
      expect(await h.publishExposures(context), hasLength(2));
    });
  }

  // A unit-only payload read through a plain subclass takes the 2.x check,
  // even when the override returns the installed definition unchanged.
  test('a unit-only subclass read takes the 2.x unit check', () async {
    late _InjectingContext context;
    await h.create(dataOf([asUnit(sb(2, hour))]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, null));
    context.getTreatment('exp_sb');
    ContextCounters.reset();
    context.getTreatment('exp_sb');
    expect(ContextCounters.unitLookupChecks, 1);

    // With a switchback installed, the SDK's own definitions are not checked
    // for a missing grid; a customer's are.
    context.setData(dataOf([sb(2, hour), switchback(2, 'exp_other', 2, hour)]));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    ContextCounters.reset();
    context.getTreatment('exp_sb');
    expect(ContextCounters.customDefinitionChecks, 0);
    context.wrapInstalled = true;
    context.getTreatment('exp_sb');
    expect(ContextCounters.customDefinitionChecks, 1);
  });

  // An override that serves its own copy of the switchback both before and
  // after an iteration refresh: one exposure per iteration.
  test('a served copy follows the installed switchback across a refresh',
      () async {
    late _InjectingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, null));
    final copy = Experiment.fromMap(sb(2, hour).toMap());
    context.injected = copy;
    h.clock.now = anchor + 2 * hour + 1000;
    context.getTreatment('exp_sb');
    context.setData(dataOf([sb(2, hour)..iteration = 2]));
    context.setData(dataOf([sb(2, hour)]));
    for (int i = 0; i < 3; ++i) {
      h.clock.now += 7;
      context.getTreatment('exp_sb');
    }
    expect(await h.publishExposures(context), hasLength(2));
  });

  // Two injected switchbacks never share slots, and neither collides with
  // the epoch of one the SDK installs later under the same name.
  test('an injected switchback does not share an installed epoch', () async {
    late _InjectingContext context;
    final injected = Experiment.fromMap((switchback(1, 'exp_sb', 2, 2 * hour)
          ..switchbackStartAt = anchor)
        .toMap());
    await h.create(dataOf([]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, injected));
    h.clock.now = anchor + 2 * hour + 1000;
    context.getTreatment('exp_sb');
    context.injected = null;
    context.setData(dataOf([sb(2, hour)]));
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(2));
  });

  // Two different switchbacks an override alternates for one name are two
  // epochs: each grid change exposes, as a refresh between them would.
  test('alternating injected grids expose once per change', () async {
    late _InjectingContext context;
    await h.create(dataOf([switchback(2, 'exp_other', 2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, null));
    h.clock.now = anchor + 2 * hour + 1000;
    final a = Experiment.fromMap(switchback(1, 'exp_sb', 2, 2 * hour).toMap());
    final b = Experiment.fromMap(switchback(1, 'exp_sb', 2, 3 * hour).toMap());
    for (final served in [a, b, a, b]) {
      context.injected = served;
      context.getTreatment('exp_sb');
    }
    expect(await h.publishExposures(context), hasLength(4));
  });

  // An override that rebuilds an equal switchback for every lookup serves one
  // switchback: one exposure per period.
  test('a served switchback rebuilt per lookup exposes once', () async {
    late _InjectingContext context;
    await h.create(dataOf([]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, null)
              ..rebuild = true);
    context.injected = sb(2, hour);
    for (int i = 1; i <= 5; ++i) {
      h.clock.now = anchor + 2 * hour + 1000 + 7 * i;
      context.getTreatment('exp_sb');
      context.getVariableValue('sb.arm', -1);
    }
    expect(await h.publishExposures(context), hasLength(1));
  });

  // An override that edits the Experiment it keeps serving is served what it
  // now says, exactly as a fresh copy of the edit would be.
  for (final fresh in [false, true]) {
    test(
        'an edited served switchback follows the edit '
        '(${fresh ? 'fresh copy' : 'same object'})', () async {
      late _InjectingContext context;
      await h.create(dataOf([]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, null)
                ..rebuild = fresh);
      final served = sb(2, hour);
      context.injected = served;
      h.clock.now = anchor + 2 * hour + 1000;
      final int before = context.getTreatment('exp_sb');
      served.switchbackPeriodMs = 2 * hour;
      h.clock.now += 7;
      final int after = context.getTreatment('exp_sb');
      expect(before, draw(clusterKey, 2, 2));
      expect(after, draw(clusterKey, 1, 2));
      expect(await h.publishExposures(context), hasLength(2));
    });
  }

  // The same served Experiment object used by another context first: each
  // context keeps its own epochs, whatever the other installed.
  test('a served switchback shared by two contexts', () async {
    final served = sb(2, hour);
    Future<int> run(int? otherInstalls) async {
      if (otherInstalls != null) {
        final h1 = Harness();
        late _InjectingContext other;
        await h1.create(
            dataOf([
              for (int i = 0; i < otherInstalls; ++i)
                switchback(100 + i, 'exp_a$i', 2, hour)
            ]),
            subclass: (clock, config, data, provider, publisher, logger) =>
                other = _InjectingContext(
                    clock, config, data, provider, publisher, logger, served));
        h1.clock.now = anchor + 2 * hour + 1000;
        other.getTreatment('exp_sb');
      }
      final h2 = Harness();
      late _InjectingContext context;
      await h2.create(dataOf([switchback(2, 'exp_other', 2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, served));
      h2.clock.now = anchor + 2 * hour + 1000;
      context.getTreatment('exp_sb');
      context.setData(
          dataOf([switchback(2, 'exp_other', 2, hour), sb(2, 2 * hour)]));
      context.injected = null;
      for (int i = 0; i < 2; ++i) {
        h2.clock.now += 7;
        context.getTreatment('exp_sb');
      }
      context.injected = served;
      for (int i = 0; i < 2; ++i) {
        h2.clock.now += 7;
        context.getTreatment('exp_sb');
      }
      return (await h2.publishExposures(context)).length;
    }

    final int alone = await run(null);
    for (final installs in [0, 1, 2, 3]) {
      expect(await run(installs), alone, reason: 'other installed $installs');
    }
  });

  // A served switchback whose grid differs from the installed one has its
  // own epoch: going back to the installed definition exposes again.
  test('a served grid that differs from the installed one has its own epoch',
      () async {
    late _InjectingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, null));
    h.clock.now = anchor + 2 * hour + 1000;
    context.getTreatment('exp_sb');
    context.injected = sb(2, 2 * hour);
    h.clock.now += 7;
    context.getTreatment('exp_sb');
    context.injected = null;
    h.clock.now += 7;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(3));
  });

  // Warm reads through an override serving its own switchback, wrapped or
  // rebuilt per lookup, rules or not, derive nothing again.
  for (final mode in ['wrapped', 'rebuilt']) {
    test('warm reads of a $mode served switchback build no grid or rule key',
        () async {
      late _InjectingContext context;
      final rules =
          '{"rules":[{"type":"assign","variant":1,"environments":[],"conditions":{"value":true}}]}';
      await h.create(dataOf([sb(2, hour)..assignmentRules = rules]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, null)
                ..wrapInstalled = mode == 'wrapped'
                ..rebuild = mode == 'rebuilt');
      if (mode == 'rebuilt') {
        context.injected = sb(2, 2 * hour)..assignmentRules = rules;
      }
      h.clock.now = anchor + 2 * hour + 1000;
      context.getTreatment('exp_sb');
      ContextCounters.reset();
      for (int i = 0; i < 20; ++i) {
        h.clock.now += 7;
        expect(context.getTreatment('exp_sb'), 1);
      }
      expect(ContextCounters.servedGridBuilds, 0);
      expect(ContextCounters.ruleKeyBuilds, 0);
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  // An edit to any input of a served switchback's grid, rules or schedule,
  // on the same object or on a map or list it holds, is served at once.
  for (final edit in [
    'rules',
    'iteration',
    'split',
    'clusters in place',
    'cluster values in place'
  ]) {
    test('a served switchback follows an edit of its $edit', () async {
      late _InjectingContext context;
      await h.create(dataOf([]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, null));
      final served = sb(2, hour)
        ..switchbackClusters = {unitType: clusterPath}
        ..switchbackClusterValues = [clusterKey];
      context.injected = served;
      h.clock.now = anchor + 2 * hour + 1000;
      final int before = context.getTreatment('exp_sb');
      expect(before, draw(clusterKey, 2, 2));
      switch (edit) {
        case 'rules':
          served.assignmentRules =
              '{"rules":[{"type":"assign","variant":${1 - before},"environments":[],"conditions":{"value":true}}]}';
          break;
        case 'iteration':
          served.iteration = 2;
          break;
        case 'split':
          served.split = [1.0];
          break;
        case 'clusters in place':
          served.switchbackClusters![unitType] = 'missing_key';
          break;
        case 'cluster values in place':
          served.switchbackClusterValues!
            ..clear()
            ..add('other-store');
          break;
      }
      h.clock.now += 7;
      ContextCounters.reset();
      final int after = context.getTreatment('exp_sb');
      // The edit is seen by the served definition itself, not only by the
      // slot checks that follow it.
      expect(ContextCounters.servedGridBuilds, 1);
      final exposures = await h.publishExposures(context);
      switch (edit) {
        case 'rules':
          expect(after, 1 - before);
          expect(exposures.last.ruleOverride, isTrue);
          break;
        case 'iteration':
          expect(exposures, hasLength(2));
          break;
        default:
          // No servable schedule, or no eligible cluster: control, silent.
          expect(after, 0);
          expect(exposures, hasLength(1));
      }
    });
  }

  // An in-place edit of the installed switchback's Experiment is not served,
  // through a pass-through wrapper or not: both use the definition setData
  // took.
  for (final wrapped in [false, true]) {
    test(
        'an in-place edit of the installed switchback '
        '(${wrapped ? 'wrapped' : 'unwrapped'})', () async {
      late _InjectingContext context;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, null)
                ..wrapInstalled = wrapped);
      h.clock.now = anchor + 2 * hour + 1000;
      final int before = context.getTreatment('exp_sb');
      context.index_['exp_sb']!.data.switchbackPeriodMs = 2 * hour;
      h.clock.now += 7;
      expect(context.getTreatment('exp_sb'), before);
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  // A wrapper over the installed switchback reuses its parsed rules: warm
  // reads parse nothing.
  test('a wrapped installed switchback with rules parses them once', () async {
    late _InjectingContext context;
    final rules =
        '{"rules":[{"type":"assign","variant":1,"environments":[],"conditions":{"value":true}}]}';
    await h.create(dataOf([sb(2, hour)..assignmentRules = rules]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, null)
              ..wrapInstalled = true);
    h.clock.now = anchor + 2 * hour + 1000;
    expect(context.getTreatment('exp_sb'), 1);
    ContextCounters.reset();
    context.setAttribute('unrelated', 1);
    for (int i = 0; i < 5; ++i) {
      h.clock.now += 7;
      expect(context.getTreatment('exp_sb'), 1);
      context.setAttribute('unrelated', i);
    }
    expect(ContextCounters.ruleParses, 0);
  });

  // An installed unit experiment's Experiment edited in place to a
  // switchback is still served as the unit experiment setData took, wrapped
  // or not.
  for (final wrapped in [false, true]) {
    test(
        'an in-place edit making an installed unit experiment a switchback '
        '(${wrapped ? 'wrapped' : 'unwrapped'})', () async {
      late _InjectingContext context;
      await h.create(dataOf([asUnit(sb(2, hour))]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, null)
                ..wrapInstalled = wrapped);
      h.clock.now = anchor + 2 * hour + 1000;
      final int before = context.getTreatment('exp_sb');
      final edited = context.index_['exp_sb']!.data;
      final grid = sb(2, hour);
      edited
        ..randomizationType = grid.randomizationType
        ..switchbackClusters = grid.switchbackClusters
        ..switchbackStartAt = grid.switchbackStartAt
        ..switchbackPeriodMs = grid.switchbackPeriodMs
        ..switchbackDesignType = grid.switchbackDesignType;
      h.clock.now += 7;
      expect(context.getTreatment('exp_sb'), before);
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  // SDK-built definitions are never checked for a missing grid, on the 2.x
  // unit check nor on the switchback path.
  test('SDK-built definitions skip the customer switchback check', () async {
    late _InjectingContext context;
    await h.create(dataOf([asUnit(sb(2, hour))]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, null));
    context.getTreatment('exp_sb');
    ContextCounters.reset();
    context.getTreatment('exp_sb');
    expect(ContextCounters.customDefinitionChecks, 0);
    context.wrapInstalled = true;
    context.getTreatment('exp_sb');
    expect(ContextCounters.customDefinitionChecks, 1);

    // With a switchback installed, SDK-built definitions are still not
    // checked on the switchback path.
    context.wrapInstalled = false;
    context.setData(
        dataOf([asUnit(sb(2, hour)), switchback(2, 'exp_other', 2, hour)]));
    context.getTreatment('exp_sb');
    ContextCounters.reset();
    context.getTreatment('exp_sb');
    expect(ContextCounters.customDefinitionChecks, 0);
  });

  // A hidden switchback whose lookup regrids it exposes its fallback once per
  // grid, as a refresh between the reads does.
  test('a hiding override that regrids exposes the fallback once per grid',
      () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                hookIn: 'getExperiment'));
    h.clock.now = anchor + 10;
    context.hideExperiment = true;
    context.getTreatment('exp_sb');
    context.hideExperiment = false;
    context.onLookup = (_) {
      context.onLookup = null;
      context.setData(dataOf([sb(2, 2 * hour)]));
      context.hideExperiment = true;
    };
    h.clock.now = anchor + 20;
    for (int i = 0; i < 3; ++i) {
      context.getTreatment('exp_sb');
    }
    expect(await h.publishExposures(context), hasLength(2));
  });

  // A lookup that installs a traffic change, reads the switchback itself
  // under it, then returns the old definition: the outer read does not
  // replace the slot the nested read exposed, so later reads expose nothing.
  test('a nested read under a reentrant traffic change keeps its slot',
      () async {
    late _ReinstallingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ReinstallingContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.install = dataOf([
      sb(2, hour)..trafficSplit = [1.0, 0.0]
    ]);
    context.getTreatment('exp_sb');
    final int afterOuter = context.getPendingCount();
    context.getTreatment('exp_sb');
    context.peekTreatment('exp_sb');
    expect(context.getPendingCount(), afterOuter);
  });

  // A lookup that regrids, reads the switchback itself under the new grid,
  // then returns the old definition: one exposure per grid, and none after.
  test('a nested read under a reentrant regrid keeps its slot', () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                hookIn: 'getExperiment'));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    context.onLookup = (_) {
      context.onLookup = null;
      context.setData(dataOf([sb(2, 2 * hour)]));
      context.getTreatment('exp_sb');
    };
    h.clock.now = anchor + 20;
    context.getTreatment('exp_sb');
    final int afterOuter = context.getPendingCount();
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), afterOuter);
  });

  test('a temporary custom arm in a nested peek does not duplicate exposure',
      () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                hookIn: 'getUnitHash', peekAfterSuper: 'getAssignment'));
    context.setCustomAssignment('exp_sb', 0);
    int? peeked;
    context.onLookup = (_) {
      context.onLookup = null;
      context.setCustomAssignment('exp_sb', 1);
      peeked = context.peekTreatment('exp_sb');
      context.setCustomAssignment('exp_sb', 0);
    };
    expect(context.getTreatment('exp_sb'), 0);
    expect(peeked, 1);
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 0, anchor, custom: true)]);
  });

  test('a filtered switchback peek preserves exposure history', () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                peekAfterSuper: 'getAssignment'));
    h.clock.now = anchor + hour;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor + hour)]);
    context.hideExperiment = true;
    expect(context.peekTreatment('exp_sb'), 0);
    expect(context.getPendingCount(), 0);
    context.hideExperiment = false;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);
  });

  test('repeated filtered reads expose their fallback once', () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                peekAfterSuper: 'getAssignment'));
    h.clock.now = anchor + hour;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor + hour)]);
    context.hideExperiment = true;
    var loggerReads = 0;
    h.capture.onExposure = (ctx, exposure) {
      if (loggerReads < 3) {
        ++loggerReads;
        expect(ctx.getTreatment('exp_sb'), 0);
      }
    };
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getTreatment('exp_sb'), 0);
    expect(loggerReads, 1);
    final fallback = await h.publishExposures(context);
    expect(fallback, hasLength(1));
    expect(fallback.single.variant, 0);
    h.capture.onExposure = null;
    context.hideExperiment = false;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);
  });

  // A filtered fallback belongs to the installed switchback: removing and
  // reinstalling it, or replacing its grid, exposes the fallback afresh,
  // while an equivalent refresh keeps it deduplicated.
  for (final transition in ['reinstall', 'replace', 'equivalent']) {
    test('a filtered fallback is retired with its switchback ($transition)',
        () async {
      late _HookingContext context;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  peekAfterSuper: 'getAssignment'));
      h.clock.now = anchor + hour;
      context.hideExperiment = true;
      expect(context.getTreatment('exp_sb'), 0);
      expect(await h.publishExposures(context), hasLength(1));
      if (transition == 'reinstall') {
        await h.refreshTo(context, []);
        await h.refreshTo(context, [sb(2, hour)]);
      } else {
        await h.refreshTo(context,
            [sb(2, hour)..iteration = transition == 'replace' ? 2 : 1]);
      }
      expect(context.getTreatment('exp_sb'), 0);
      expect(await h.publishExposures(context),
          hasLength(transition == 'equivalent' ? 0 : 1));
    });
  }

  // A visible read that ends a stale epoch, and with it the filtered interval
  // (Q8): the next hidden read exposes its fallback once more, then nothing.
  test('a stale epoch drop keeps the current filtered fallback', () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                peekAfterSuper: 'getAssignment'));
    h.clock.now = anchor + hour;
    context.getTreatment('exp_sb');
    await h.publishExposures(context);
    await h.refreshTo(context, [sb(2, hour)..iteration = 2]);
    context.hideExperiment = true;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), hasLength(1));
    context.hideExperiment = false;
    context.getTreatment('exp_sb');
    await h.publishExposures(context);
    context.hideExperiment = true;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), hasLength(1));
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), isEmpty);
  });

  test('removing a filtered switchback drops its fallback slot', () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                peekAfterSuper: 'getAssignment'));
    context.hideExperiment = true;
    context.getTreatment('exp_sb');
    await h.refreshTo(context, []);
    expect(context.assignmentCache_.keys.where((k) => k.startsWith('exp_sb')),
        isEmpty);
  });

  test('a lookup returning the newly installed grid reuses its exposure',
      () async {
    final replacement = sb(2, hour)..iteration = 2;
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                hookIn: 'getExperiment', peekAfterSuper: 'getAssignment'));
    int? nestedArm;
    context.onLookup = (_) {
      context.onLookup = null;
      context.setData(dataOf([replacement]));
      nestedArm = context.getTreatment('exp_sb');
    };
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(nestedArm, expected2Arms[0]);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[0], anchor)]);
  });

  test('aRefreshDropsTheSlotsOfRetiredSwitchbacks', () async {
    final context = await h.create(dataOf([switchback(1, 'promo_0', 2, hour)]));
    for (int i = 0; i < 20; ++i) {
      h.clock.now = anchor + 2 * i * hour;
      context.getTreatment('promo_$i');
      h.clock.now += hour;
      context.getTreatment('promo_$i');
      h.dataProvider.next = dataOf([switchback(1, 'promo_${i + 1}', 2, hour)]);
      await context.refresh();
    }
    expect(context.assignmentCache_, isEmpty);
  });

  test('unitTypeIsNotUsedForSwitchbackAssignment', () async {
    final context = await h.create(dataOf([sb(2, hour)..unitType = 'user_id']),
        units: {unitType: uid, 'user_id': 'u1'});
    for (int i = 0; i < 3; ++i) {
      h.clock.now = anchor + i * hour;
      expect(context.getTreatment('exp_sb'), expected2Arms[i]);
    }
    final exposures = await h.publishExposures(context);
    expect(exposures, hasLength(3));
    for (final e in exposures) {
      expect(e.unit, unitType);
    }
  });

  // The publish payload carries no switchback-specific exposure or publish
  // fields.
  test('publishPayloadHasNoNewFields', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 5;
    context.getTreatment('exp_sb');
    h.clock.now = anchor + hour + 7;
    context.getTreatment('exp_sb');
    h.clock.now = anchor + hour + 9;
    await context.publish();

    expect(
        serialize(h.publisher.events.single),
        '{"hashed":true,"units":[{"type":"store_id","uid":"$uidHash"}],'
        '"publishedAt":${anchor + hour + 9},'
        '"exposures":['
        '{"id":1,"name":"exp_sb","unit":"store_id","variant":${expected2Arms[0]},"exposedAt":${anchor + 5},'
        '"assigned":true,"eligible":true,"overridden":false,"fullOn":false,"custom":false,'
        '"audienceMismatch":false,"ruleOverride":false},'
        '{"id":1,"name":"exp_sb","unit":"store_id","variant":${expected2Arms[1]},"exposedAt":${anchor + hour + 7},'
        '"assigned":true,"eligible":true,"overridden":false,"fullOn":false,"custom":false,'
        '"audienceMismatch":false,"ruleOverride":false}'
        '],"goals":[],'
        // The cluster attribute is published timestamped: the
        // Collector re-resolves the cluster at exposedAt from it.
        '"attributes":[{"name":"$clusterPath","value":"$clusterKey","setAt":$anchor}]}');
    expect(expected2Arms[0], isNot(expected2Arms[1]));
  });

  test('periodsPublishedAcrossFlushesStayOnePerPeriod', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor;
    context.getTreatment('exp_sb');
    await context.publish();
    h.clock.now = anchor + 1;
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 0);
    h.clock.now = anchor + hour;
    context.getTreatment('exp_sb');
    await context.publish();

    expect(h.publisher.events, hasLength(2));
    expect([
      for (final event in h.publisher.events)
        for (final e in event.exposures) e.variant
    ], [
      expected2Arms[0],
      expected2Arms[1]
    ]);
  });

  // The clock crosses into period 1 between resolution (first read) and any
  // later read; the exposure must still carry the instant that selected
  // period 0.
  test('treatmentExposureIsStampedWithTheResolutionInstant', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + hour;
    h.clock.nextRead = anchor + hour - 1;

    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[0], anchor + hour - 1)]);
  });

  test('variableExposureIsStampedWithTheResolutionInstant', () async {
    // Two arms, all traffic in arm 1; holdouts never fire through a
    // switchback.
    final context = await h.create(ContextData(experiments: [
      sb(2, hour)..holdoutIds = [11]
    ], holdouts: [
      holdout(const [0.0, 1.0])
    ]));
    h.clock.now = anchor + hour;
    h.clock.nextRead = anchor + hour - 1;

    expect(context.getVariableValue('sb.arm', -1), expected2Arms[0]);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[0], anchor + hour - 1)]);
  });

  // A peek caches the period's assignment without exposing; the later
  // getTreatment exposes at its own resolution instant, not the peek's.
  test('exposureAfterPeekUsesTheExposingCallsInstant', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), expected2Arms[0]);
    h.clock.now = anchor + 20 * 60000;
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[0], anchor + 20 * 60000)]);
  });

  // A cluster attribute set between a peek and the exposing read would make
  // the Collector, which re-reads the attributes at exposedAt, see another
  // cluster: the exposure is stamped when the served cluster was read, so the
  // Collector records it under the cluster that was served (Faro, the only
  // allowed value).
  test('anExposureIsAttributedToTheClusterThatWasServed', () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {unitType: 'city'}
            ..switchbackClusterValues = ['Faro']
        ]),
        clusterAttribute: false);
    h.clock.now = anchor + 10;
    context.setAttribute('city', 'Faro');
    final int variant = context.peekTreatment('exp_sb');
    expect(variant, draw('Faro', 0, 2));
    h.clock.now = anchor + 20;
    context.setAttribute('city', 'Lisboa');
    expect(context.getTreatment('exp_sb'), variant);
    final published = await h.publishExposures(context);
    expect(published, [exposure(1, 'exp_sb', variant, anchor + 10)]);
    final cityAtExposure = h.publisher.events.single.attributes
        .where((a) => a.name == 'city' && a.setAt <= published.single.exposedAt)
        .last
        .value;
    expect(cityAtExposure, 'Faro');
  });

  test('aRewoundClockNeverStampsAnExposureLaterThanItsRead', () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {unitType: 'city'}
            ..switchbackClusterValues = ['Faro']
        ]),
        clusterAttribute: false);
    h.clock.now = anchor + 20;
    context.setAttribute('city', 'Faro');
    final int variant = context.peekTreatment('exp_sb');
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), variant);
    final published = await h.publishExposures(context);
    expect(published.single.exposedAt, lessThanOrEqualTo(anchor + 10));
  });

  // The same key read from another unit is another serving unit, so the
  // Collector would publish under it: the exposure keeps the served unit's
  // read instant. The user source is declared first and serves Faro until its
  // attribute is set; then it serves Faro too, the store unit no longer does.
  test('anExposureKeepsTheServedUnitWhenAnotherUnitWouldServe', () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {'user_id': 'ucity', unitType: 'city'}
        ]),
        units: {unitType: uid, 'user_id': 'u1'},
        clusterAttribute: false);
    h.clock.now = anchor + 10;
    context.setAttribute('city', 'Faro');
    final int variant = context.peekTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.setAttribute('ucity', 'Faro');
    expect(context.getTreatment('exp_sb'), variant);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', variant, anchor + 10)]);
  });

  // A cluster that would be ineligible at the exposing read (units now
  // disagree) keeps the served read's instant too.
  test('anExposureKeepsTheReadInstantWhenTheClusterTurnsIneligible', () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {unitType: 'city', 'user_id': 'ucity'}
        ]),
        units: {unitType: uid, 'user_id': 'u1'},
        clusterAttribute: false);
    h.clock.now = anchor + 10;
    context.setAttribute('city', 'Faro');
    final int variant = context.peekTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.setAttribute('ucity', 'Porto');
    expect(context.getTreatment('exp_sb'), variant);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', variant, anchor + 10)]);
  });

  // A unit set since the read changes what the Collector serves whatever the
  // instant (units carry no timestamp), so the exposing call's instant is
  // kept.
  test('aUnitSetSinceTheReadKeepsTheExposingCallsInstant', () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {'user_id': 'city', unitType: 'city'}
        ]),
        clusterAttribute: false);
    h.clock.now = anchor + 10;
    context.setAttribute('city', 'Faro');
    final int variant = context.peekTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.setUnit('user_id', 'u1');
    expect(context.getTreatment('exp_sb'), variant);
    expect((await h.publishExposures(context)).single.exposedAt, anchor + 20);
  });

  // A legacy switchback's override is exposed at the exposing call's instant.
  test('aLegacySwitchbackKeepsTheExposingCallsInstant', () async {
    final context =
        await h.create(dataOf([sb(2, hour)..switchbackClusters = null]));
    context.setOverride('exp_sb', 1);
    h.clock.now = anchor + 10;
    context.peekTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.setAttribute(clusterPath, 'other');
    context.getTreatment('exp_sb');
    expect((await h.publishExposures(context)).single.exposedAt, anchor + 20);
  });

  // An attribute change that leaves the cluster as it was keeps the exposing
  // call's instant, as in java-sdk.
  test('anUnrelatedAttributeChangeKeepsTheExposingCallsInstant', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 10;
    context.peekTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.setAttribute(clusterPath, clusterKey);
    context.setAttribute('other', 1);
    context.getTreatment('exp_sb');
    expect((await h.publishExposures(context)).single.exposedAt, anchor + 20);
  });

  // Unit experiments keep stamping at enqueue time, and a payload without
  // switchbacks reads the clock exactly as before: once per exposure.
  test('unitExposureTimingIsUnchanged', () async {
    final context =
        await h.create(dataOf([sb(2, hour)..randomizationType = 'unit']));
    h.clock.now = anchor + hour;
    final int reads = h.clock.reads;

    final variant = context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    context.peekTreatment('exp_sb');
    context.getVariableValue('sb.arm', -1);
    expect(h.clock.reads - reads, 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', variant, anchor + hour)]);
  });

  // A grid change that lowers the current index below the retained ones must
  // not evict the entry it just installed.
  test('gridRefreshToALowerIndexExposesOnce', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 99 * hour;
    context.getTreatment('exp_sb');
    h.clock.now = anchor + 100 * hour;
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 2);

    await h.refreshTo(
        context, [sb(2, hour)..switchbackStartAt = anchor + 100 * hour]);
    for (int i = 0; i < 3; ++i) {
      expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    }
    expect(context.getPendingCount(), 3);
  });

  test('periodLengthRefreshToALowerIndexExposesOnce', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 100 * hour;
    context.getTreatment('exp_sb');
    h.clock.now = anchor + 101 * hour;
    context.getTreatment('exp_sb');

    await h.refreshTo(context, [sb(2, 200 * hour)]);
    context.getTreatment('exp_sb');
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 3);
  });

  // Rewinding the clock across retained periods re-exposes each re-entered
  // evicted period at most once, never once per call.
  test('clockRewindReexposesAnEvictedPeriodAtMostOnce', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    for (int i = 0; i < 3; ++i) {
      h.clock.now = anchor + i * hour;
      context.getTreatment('exp_sb');
    }
    expect(context.getPendingCount(), 3);

    h.clock.now = anchor;
    for (int i = 0; i < 3; ++i) {
      expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    }
    expect(context.getPendingCount(), 4);

    // Retained {0, 2}: period 2 is still deduplicated, period 1 was evicted.
    h.clock.now = anchor + 2 * hour;
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 4);
    h.clock.now = anchor + hour;
    for (int i = 0; i < 3; ++i) {
      expect(context.getTreatment('exp_sb'), expected2Arms[1]);
    }
    expect(context.getPendingCount(), 5);

    final exposures = await h.publishExposures(context);
    expect(exposures[3], exposure(1, 'exp_sb', expected2Arms[0], anchor));
    expect(
        exposures[4], exposure(1, 'exp_sb', expected2Arms[1], anchor + hour));
  });

  // An overridden switchback slot is re-resolved on a grid change like a
  // normal one; the override still wins and the holdout never fires.
  test('overrideIsReresolvedWhenTheGridChanges', () async {
    final context = await h.create(ContextData(experiments: [
      sb(3, hour)..holdoutIds = [11]
    ], holdouts: [
      holdout(const [0.0, 1.0])
    ]));
    context.setOverride('exp_sb', 2);

    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 2);
    expect(context.getVariableValue('sb.arm', -1), 2);
    expect(context.getPendingCount(), 1);

    // Same index 0 under the new period length; variant 2 now carries a
    // different value.
    final regridded = sb(3, 2 * hour)..holdoutIds = [11];
    regridded.variants[2] =
        ExperimentVariant(name: 'C', config: '{"sb.arm":22}');
    h.dataProvider.next = ContextData(experiments: [
      regridded
    ], holdouts: [
      holdout(const [0.0, 1.0])
    ]);
    await context.refresh();

    expect(context.getTreatment('exp_sb'), 2);
    expect(context.getVariableValue('sb.arm', -1), 22);
    expect(context.getPendingCount(), 2);

    final exposures = await h.publishExposures(context);
    expect(exposures, [
      for (int i = 0; i < 2; ++i)
        exposure(1, 'exp_sb', 2, anchor + 10, assigned: false, overridden: true)
    ]);
  });

  // Each identity transition is a new epoch: returning to an identical grid
  // re-resolves instead of resurrecting the slot from before the transition.
  test('switchbackToUnitToIdenticalSwitchbackReresolves', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);

    await h.refreshTo(context, [sb(2, hour)..randomizationType = 'unit']);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 2);

    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 3);
  });

  test('removedAndRestoredSwitchbackReresolves', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');

    await h.refreshTo(context, []);
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getPendingCount(), 2);

    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 3);
  });

  // The pre-anchor bare-name slot shares the lifecycle of the period slots.
  test('preAnchorSlotIsDroppedWhenTheGridChanges', () async {
    final gridA = sb(2, hour)..switchbackStartAt = anchor + 10 * hour;
    final context = await h.create(dataOf([gridA]));
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getPendingCount(), 0);

    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);

    await h.refreshTo(context, [gridA]);
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getPendingCount(), 1);
    expect(context.getVariableValue('sb.arm', -1), 0);
    expect(context.getPendingCount(), 1);
  });

  // Epochs are reconciled lazily; an intermediate state that is never looked
  // up must still end the epoch.
  test('transitionsWithoutAnInterveningLookupStillReresolve', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 1);

    await h.refreshTo(context, [sb(2, hour)..randomizationType = 'unit']);
    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 2);

    await h.refreshTo(context, []);
    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 3);

    await h.refreshTo(context, [sb(2, hour)..switchbackDesignType = 'other']);
    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 4);

    // An unchanged identity keeps the epoch.
    await h.refreshTo(context, [sb(2, hour)]);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 4);
  });

  // A legacy (missing or unreadable cluster map) switchback serves under its
  // declared unitType, so a unitType change on refresh is identity for it.
  test('legacySwitchbackUnitTypeChangeIsIdentity', () async {
    final context = await h.create(
        dataOf([sb(2, hour)..switchbackClusters = null]),
        units: {unitType: uid, 'user_id': 'u1'});
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getVariableValue('sb.arm', -1), 0);
    expect(switchbackResolutionForTest(context, 'exp_sb')!.unitType, unitType);

    await h.refreshTo(context, [
      sb(2, hour)
        ..switchbackClusters = null
        ..unitType = 'other'
    ]);
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getVariableValue('sb.arm', -1), -1);

    await h.refreshTo(context, [
      sb(2, hour)
        ..switchbackClusters = null
        ..unitType = 'user_id'
    ]);
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getVariableValue('sb.arm', -1), 0);
    final resolution = switchbackResolutionForTest(context, 'exp_sb')!;
    expect(resolution.unitType, 'user_id');
    expect(resolution.eligible, isFalse);
    expect(resolution.silent, isTrue);
    expect(context.getPendingCount(), 0);
  });

  // An ineligible or absent switchback slot never consulted its rules, so
  // neither a set attribute nor a rules refresh re-evaluates them.
  test('rulesAreNotReevaluatedForAnIneligibleOrAbsentSlot', () async {
    ContextCounters.reset();
    final ineligible = switchback(1, 'exp_ineligible', 2, hour)
      ..assignmentRules = assignVariant1
      ..switchbackClusterValues = ['other-store'];
    final absent = switchback(2, 'exp_absent', 2, hour)
      ..assignmentRules = assignVariant1
      ..switchbackClusters = {'device_id': clusterPath};
    final context = await h.create(
      dataOf([ineligible, absent]),
    );
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_ineligible'), 0);
    expect(context.getTreatment('exp_absent'), 0);
    expect(ContextCounters.ruleEvaluations, 0);

    context.setAttribute('x', 1);
    const changed =
        '{"rules":[{"type":"assign","environments":[],"variant":1,"name":"changed"}]}';
    await h.refreshTo(context, [
      switchback(1, 'exp_ineligible', 2, hour)
        ..assignmentRules = changed
        ..switchbackClusterValues = ['other-store'],
      switchback(2, 'exp_absent', 2, hour)
        ..assignmentRules = changed
        ..switchbackClusters = {'device_id': clusterPath},
    ]);

    expect(context.getTreatment('exp_ineligible'), 0);
    expect(context.getTreatment('exp_absent'), 0);
    expect(ContextCounters.ruleEvaluations, 0);
    expect(context.getPendingCount(), 0);
  });

  // A rule-won switchback re-resolved in the same period keeps its variant
  // and is exposed once.
  test('inPeriodRuleRefreshKeepsTheVariantAndExposesOnce', () async {
    final context =
        await h.create(dataOf([sb(2, hour)..assignmentRules = assignVariant1]));
    h.clock.now = anchor + 5;
    expect(context.getTreatment('exp_sb'), 1);

    context.setAttribute('tier', 'x');
    await h.refreshTo(context, [
      sb(2, hour)
        ..assignmentRules =
            '{"rules":[{"type":"assign","environments":[],"variant":1,'
                '"conditions":{"and":[{"eq":[{"var":"tier"},{"value":"x"}]}]}}]}'
    ]);
    h.clock.now = anchor + 6;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [ruleExposure('exp_sb', 1, anchor + 5)]);
  });

  // Before the anchor nothing is recorded, a traffic miss included, because
  // the pre-period check precedes traffic. From the anchor the same miss is
  // recorded.
  test('preAnchorTrafficMissIsSilent', () async {
    final harness = Harness(now: anchor - 1);
    final context = await harness.create(dataOf([
      sb(2, hour)..trafficSplit = [1.0, 0.0]
    ]));
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getPendingCount(), 0);

    harness.clock.now = anchor;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await harness.publishExposures(context),
        [exposure(1, 'exp_sb', 0, anchor, eligible: false)]);
  });

  // An override on a switchback with no serving unit is exposed under the
  // declared unitType when the cluster map is missing or unreadable.
  test('overrideWithoutAServingUnitOnALegacySwitchbackUsesTheDeclaredUnitType',
      () async {
    final missing = switchback(1, 'exp_missing_map', 2, hour)
      ..unitType = 'user_id'
      ..switchbackClusters = null;
    final unreadable = switchback(2, 'exp_unreadable_map', 2, hour)
      ..unitType = 'user_id'
      ..switchbackClusters = {unitType: "'unterminated"};
    final context = await h.create(dataOf([missing, unreadable]));
    context.setOverride('exp_missing_map', 1);
    context.setOverride('exp_unreadable_map', 1);
    h.clock.now = anchor + 5;
    expect(context.getTreatment('exp_missing_map'), 1);
    expect(context.getTreatment('exp_unreadable_map'), 1);

    expect(await h.publishExposures(context), [
      exposure(1, 'exp_missing_map', 1, anchor + 5,
          unit: 'user_id', assigned: false, overridden: true),
      exposure(2, 'exp_unreadable_map', 1, anchor + 5,
          unit: 'user_id', assigned: false, overridden: true),
    ]);
  });

  test('ruleWonAndTrafficMissExposuresSerializeExactly', () async {
    final rule = switchback(1, 'exp_rule', 2, hour)
      ..assignmentRules = assignVariant1;
    final miss = switchback(2, 'exp_miss', 2, hour)..trafficSplit = [1.0, 0.0];
    final context = await h.create(dataOf([rule, miss]));
    h.clock.now = anchor + 5;
    context.getTreatment('exp_rule');
    context.getTreatment('exp_miss');
    h.clock.now = anchor + 9;
    await context.publish();

    expect(
        serialize(h.publisher.events.single),
        '{"hashed":true,"units":[{"type":"store_id","uid":"$uidHash"}],'
        '"publishedAt":${anchor + 9},'
        '"exposures":['
        '{"id":1,"name":"exp_rule","unit":"store_id","variant":1,"exposedAt":${anchor + 5},'
        '"assigned":false,"eligible":true,"overridden":false,"fullOn":false,"custom":false,'
        '"audienceMismatch":false,"ruleOverride":true},'
        '{"id":2,"name":"exp_miss","unit":"store_id","variant":0,"exposedAt":${anchor + 5},'
        '"assigned":true,"eligible":false,"overridden":false,"fullOn":false,"custom":false,'
        '"audienceMismatch":false,"ruleOverride":false}'
        '],"goals":[],'
        '"attributes":[{"name":"$clusterPath","value":"$clusterKey","setAt":$anchor}]}');
  });

  // Every switchback a variable-key lookup resolves uses one clock reading.
  test('aVariableKeyReadsTheClockOncePerLookup', () async {
    final context = await h.create(dataOf([
      switchback(1, 'exp_a', 2, hour)
        ..audienceStrict = true
        ..audience = strictGoldAudience,
      switchback(2, 'exp_b', 2, hour),
    ]));
    h.clock.now = anchor + hour;
    final int reads = h.clock.reads;
    expect(context.peekVariableValue('sb.arm', -1), expected2Arms[1]);
    expect(h.clock.reads - reads, 1);
  });

  // A cached switchback read costs one clock reading and no cluster read.
  test('cachedReadsDoNotReResolveTheCluster', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 5;
    ContextCounters.reset();
    context.getTreatment('exp_sb');
    expect(ContextCounters.switchbackServingResolutions, 1);
    for (int i = 0; i < 10; ++i) {
      context.getTreatment('exp_sb');
      context.peekTreatment('exp_sb');
      context.getVariableValue('sb.arm', -1);
    }
    expect(ContextCounters.switchbackServingResolutions, 1);
  });

  // Burn and carryover windows are analysis-only: they neither move the grid
  // nor silence exposures inside them.
  test('burnAndCarryoverWindowsDoNotChangeServing', () async {
    final context = await h.create(dataOf([
      sb(2, hour)
        ..switchbackBurnInDurationMs = 20 * 60000
        ..switchbackBurnOutDurationMs = 20 * 60000
        ..switchbackCarryoverDurationMs = 30 * 60000
    ]));
    for (int i = 0; i < 4; ++i) {
      for (final offset in [0, 10 * 60000, 50 * 60000, hour - 1]) {
        h.clock.now = anchor + i * hour + offset;
        expect(context.getTreatment('exp_sb'), expected2Arms[i],
            reason: '$i $offset');
      }
    }
    expect(await h.publishExposures(context), [
      for (int i = 0; i < 4; ++i)
        exposure(1, 'exp_sb', expected2Arms[i], anchor + i * hour)
    ]);
  });

  // Custom assignment comes after traffic: a traffic miss is control even
  // with a custom assignment set.
  test('aTrafficMissWinsOverACustomAssignment', () async {
    final context = await h.create(dataOf([
      sb(3, hour)..trafficSplit = [1.0, 0.0]
    ]));
    context.setCustomAssignment('exp_sb', 2);
    h.clock.now = anchor + 2 * hour;
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 0, anchor + 2 * hour, eligible: false)]);
  });

  // System attributes are evaluated by audiences but are not attributes set
  // on the context, so a cluster path never reads them.
  test('systemAttributesAreNotClusterSources', () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {unitType: 'environment'}
            ..audience =
                '{"filter":[{"eq":[{"var":"environment"},{"value":"prod"}]}]}'
            ..audienceStrict = true,
          switchback(2, 'exp_app', 2, hour)
            ..switchbackClusters = {unitType: 'application'},
        ]),
        application: 'website',
        environment: 'prod');
    h.clock.now = anchor + hour;
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getTreatment('exp_app'), 0);
    expect(context.getPendingCount(), 0);
    // The same name set on the context is read.
    context.setAttribute('environment', 'prod');
    h.clock.now = anchor + 2 * hour;
    expect(context.getTreatment('exp_sb'), draw('prod', 2, 2));
  });

  // An unexposed overridden slot is re-resolved on a grid change too: the
  // refreshed variant config is served.
  test('anUnexposedOverrideFollowsAGridChange', () async {
    final context = await h.create(dataOf([sb(3, hour)]));
    context.setOverride('exp_sb', 2);
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 2);
    expect(context.peekVariableValue('sb.arm', -1), 2);

    final regridded = sb(3, 2 * hour);
    regridded.variants[2] =
        ExperimentVariant(name: 'C', config: '{"sb.arm":22}');
    await h.refreshTo(context, [regridded]);
    expect(context.peekVariableValue('sb.arm', -1), 22);
  });

  // A switchback slot is current for the custom assignment it was resolved
  // with, even when it serves another variant (control, full-on, a rule), so
  // re-reading it does not re-expose it.
  test('aCustomAssignmentOnAControlSlotDoesNotReexpose', () async {
    final context = await h.create(dataOf([
      sb(3, hour)..fullOnVariant = 1,
      switchback(2, 'exp_miss', 3, hour)..trafficSplit = [1.0, 0.0],
    ]));
    context.setCustomAssignment('exp_sb', 2);
    context.setCustomAssignment('exp_miss', 2);
    h.clock.now = anchor + 2 * hour;
    for (int i = 0; i < 3; ++i) {
      expect(context.getTreatment('exp_sb'), 1);
      expect(context.getTreatment('exp_miss'), 0);
    }
    expect(context.getPendingCount(), 2);
    // Clearing the custom assignment is a change too.
    context.cassignments_.remove('exp_sb');
    expect(context.getTreatment('exp_sb'), 1);
    expect(context.getPendingCount(), 3);
  });

  // The arm count is the split length, not the number of variants.
  test('theArmCountIsTheSplitLength', () async {
    final experiment = sb(2, hour);
    experiment.variants = [
      ...experiment.variants,
      ExperimentVariant(name: 'C', config: '{"sb.arm":2}')
    ];
    final context = await h.create(dataOf([experiment]));
    expect(h.peekSchedule(context, 'exp_sb', hour, 12), expected2Arms);
  });

  // An overridden unit experiment that becomes a switchback sharing its slot
  // (no anchor yet) is re-resolved: the override is exposed again under the
  // switchback's linked unit.
  test('anOverriddenUnitExperimentTurnedSwitchbackIsReresolved', () async {
    final context = await h.create(
        dataOf([asUnit(sb(2, hour))..unitType = 'user_id']),
        units: {unitType: uid, 'user_id': 'u1'});
    context.setOverride('exp_sb', 1);
    expect(context.getTreatment('exp_sb'), 1);

    await h.refreshTo(context, [sb(2, hour)..switchbackStartAt = null]);
    expect(context.getTreatment('exp_sb'), 1);
    final exposures = await h.publishExposures(context);
    expect(exposures.map((e) => e.unit), ['user_id', unitType]);
  });

  // A unit experiment whose rule outcome changes after setAttribute: the read
  // path evaluates the rules and rejects the slot, and the rebuild evaluates
  // them once more. Two evaluations, not three; current again, none.
  test('staleRuleTransitionEvaluatesTheRulesTwice', () async {
    ContextCounters.reset();
    final context = await h.create(
      dataOf([
        sb(2, hour)
          ..randomizationType = 'unit'
          ..assignmentRules =
              '{"rules":[{"type":"assign","environments":[],"conditions":{"and":[{"eq":[{"var":"country"},{"value":"US"}]}]},"variant":1}]}'
      ]),
    );
    context.peekTreatment('exp_sb');
    expect(ContextCounters.ruleEvaluations, 1);

    context.setAttribute('country', 'US');
    ContextCounters.ruleEvaluations = 0;
    expect(context.peekTreatment('exp_sb'), 1);
    expect(ContextCounters.ruleEvaluations, 2);
    expect(context.peekTreatment('exp_sb'), 1);
    expect(ContextCounters.ruleEvaluations, 2);
  });

  // A pre-anchor switchback slot under the bare name is never served once a
  // refresh turns the experiment into a unit experiment with the same grid
  // fields.
  test('aPreAnchorSlotIsNotReusedByTheUnitExperimentThatReplacesIt', () async {
    h = Harness(now: anchor - 1);
    final context = await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]));
    expect(context.getTreatment('exp_sb'), 1);
    expect(context.getPendingCount(), 1);

    await h.refreshTo(context, [
      sb(2, hour)
        ..fullOnVariant = 1
        ..randomizationType = 'unit'
    ]);
    expect(context.getTreatment('exp_sb'), 1);
    expect(context.getPendingCount(), 2);
  });

  test('a matching rule wins even when switchback traffic is zero', () async {
    final context = await h.create(dataOf([
      sb(2, hour)
        ..trafficSplit = [1.0, 0.0]
        ..assignmentRules = assignVariant1,
    ]));
    h.clock.now = anchor + 10;

    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [ruleExposure('exp_sb', 1, anchor + 10)]);
  });

  for (final refreshRules in [true, false]) {
    test(
        'same-outcome switchback rule revalidation is cached after '
        '${refreshRules ? 'a rule refresh' : 'an unrelated attribute change'}',
        () async {
      final context = await h
          .create(dataOf([sb(2, hour)..assignmentRules = assignVariant1]));
      h.clock.now = anchor + 10;
      expect(context.getTreatment('exp_sb'), 1);
      expect(await h.publishExposures(context),
          [ruleExposure('exp_sb', 1, anchor + 10)]);

      if (refreshRules) {
        await h.refreshTo(context, [
          sb(2, hour)
            ..assignmentRules =
                '{"rules":[{"type":"assign","environments":[],"conditions":{"and":[{"eq":[{"var":"tier"},{"value":"gold"}]}]},"variant":1},'
                    '{"type":"assign","environments":[],"variant":1}]}'
        ]);
      } else {
        context.setAttribute('unrelated', true);
      }
      ContextCounters.ruleEvaluations = 0;
      for (int i = 0; i < 3; ++i) {
        expect(context.getTreatment('exp_sb'), 1);
        expect(ContextCounters.ruleEvaluations, 1);
      }
      expect(await h.publishExposures(context), isEmpty);
    });
  }

  // A matching assignment rule wins over a custom assignment on a
  // switchback too.
  test('anAssignmentRuleWinsOverACustomAssignment', () async {
    final context =
        await h.create(dataOf([sb(3, hour)..assignmentRules = assignVariant1]));
    context.setCustomAssignment('exp_sb', 2);
    h.clock.now = anchor + 2 * hour;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [ruleExposure('exp_sb', 1, anchor + 2 * hour)]);
  });

  // The period length is switchback identity: 1h -> 2h -> 1h is three
  // epochs. The 1h period-1 slot from the first epoch is dropped, so the third
  // epoch exposes it again rather than resurrecting it.
  test('aPeriodLengthChangeAndBackIsANewEpochEachTime', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + hour + 10;
    context.getTreatment('exp_sb');
    await h.refreshTo(context, [sb(2, 2 * hour)]);
    context.getTreatment('exp_sb');
    await h.refreshTo(context, [sb(2, hour)]);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 3);
  });

  // An unexposed override of a switchback with no linked unit is re-resolved
  // by setUnit, so it is exposed under the unit that now serves.
  test('setUnitReresolvesAnUnexposedOverrideOfANotApplyingSwitchback',
      () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {'user_id': 'nothing', unitType: clusterPath}
        ]),
        units: {});
    context.setOverride('exp_sb', 1);
    expect(context.peekTreatment('exp_sb'), 1);
    context.setUnit(unitType, uid);
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor, assigned: false, overridden: true)]);
  });

  // A split rule revalidated after setAttribute hashes the serving unit
  // again, so the slot stays current and is not exposed twice.
  test('aSplitRuleIsRevalidatedOverTheServingUnit', () async {
    for (int u = 0; u < 8; ++u) {
      final harness = Harness();
      final context = await harness.create(
          dataOf([
            sb(2, hour)
              ..unitType = 'user_id'
              ..assignmentRules =
                  '{"rules":[{"type":"split","environments":[],"percentages":"50/50"}]}'
          ]),
          units: {unitType: 'store-$u', 'user_id': 'fixed-user'});
      final int first = context.getTreatment('exp_sb');
      context.setAttribute('unrelated', 1);
      expect(context.getTreatment('exp_sb'), first);
      expect(context.getPendingCount(), 1, reason: 'store-$u');
    }
  });

  // An override is exposed under the unit that serves, which need not be the
  // first linked type.
  test('anOverrideIsExposedUnderTheServingUnit', () async {
    final context = await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {'user_id': 'nothing', unitType: clusterPath}
        ]),
        units: {'user_id': 'u1', unitType: uid});
    context.setOverride('exp_sb', 1);
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor, assigned: false, overridden: true)]);
  });

  // The allow-list is switchback identity: A -> B -> A without a read in
  // between still ends the first epoch.
  test('anAllowListChangeAndBackIsANewEpoch', () async {
    final context = await h.create(dataOf([
      sb(2, hour)..switchbackClusterValues = [clusterKey]
    ]));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    await h.refreshTo(context, [
      sb(2, hour)..switchbackClusterValues = [clusterKey, 'other']
    ]);
    await h.refreshTo(context, [
      sb(2, hour)..switchbackClusterValues = [clusterKey]
    ]);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 2);
  });

  // The start is switchback identity: a start change and back without a read
  // in between still ends the first epoch.
  test('aStartAtChangeAndBackIsANewEpoch', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 3 * hour + 10;
    context.getTreatment('exp_sb');
    await h.refreshTo(
        context, [sb(2, hour)..switchbackStartAt = anchor - 2 * hour]);
    await h.refreshTo(context, [sb(2, hour)]);
    context.getTreatment('exp_sb');
    expect(context.getPendingCount(), 2);
  });

  // A variable read that resolves a switchback first records nothing when
  // the Collector records nothing: no cluster value, a filtered value, before
  // the anchor and an unservable schedule.
  test('aFirstVariableReadOfASilentSwitchbackRecordsNothing', () async {
    for (final e in [
      sb(2, hour)..switchbackClusters = {unitType: 'missing'},
      sb(2, hour)..switchbackClusterValues = ['other-store'],
      sb(2, hour)..switchbackStartAt = anchor + 10 * hour,
      sb(2, hour)..switchbackPeriodMs = 0,
    ]) {
      final harness = Harness(now: anchor + 5);
      final context = await harness.create(dataOf([e]));
      expect(context.getVariableValue('sb.arm', -1), 0);
      expect(context.getPendingCount(), 0, reason: '$e');
      expect(context.getTreatment('exp_sb'), 0);
      expect(context.getPendingCount(), 0, reason: '$e');
    }
  });

  // The variant and variables the Flutter TreatmentBuilder renders come from
  // one resolution, so a period boundary between them cannot mix periods.
  test('aTreatmentAndItsVariablesComeFromOnePeriod', () async {
    final context = await h.create(dataOf([sb(2, hour)]));
    expect(expected2Arms[0], isNot(expected2Arms[1]));
    h.clock.now = anchor + hour;
    h.clock.nextRead = anchor + hour - 1;
    final treatment = exposedTreatmentWithVariables(context, 'exp_sb');
    expect(treatment.key, expected2Arms[0]);
    expect(treatment.value, {'sb.arm': expected2Arms[0]});
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', expected2Arms[0], anchor + hour - 1)]);
  });

  // A logger that reads again during the exposure event resolves at a later
  // clock reading; the pair still comes from the read that returned the
  // variant. 'first read' and 'second read' are subclasses whose getTreatment
  // reads twice, across a period boundary, and returns that read.
  for (final shape in ['base', 'first read', 'second read']) {
    for (final reentry in [
      'none',
      'getTreatment',
      'exposedTreatmentWithVariables'
    ]) {
      test(
          'aTreatmentAndItsVariablesComeFromOneRead ($shape, logger: $reentry)',
          () async {
        final context = await h.create(dataOf([sb(2, hour)]),
            subclass: shape == 'base'
                ? null
                : (clock, config, data, provider, publisher, logger) =>
                    _TwoReadContext(clock, config, data, provider, publisher,
                        logger, shape == 'second read'));
        var reentered = false;
        h.capture.onExposure = (ctx, exposure) {
          if (reentry == 'none' || reentered) {
            return;
          }
          reentered = true;
          // The logger's read lands in a later period than the one exposed.
          h.clock.nextRead = anchor + 2 * hour;
          if (reentry == 'getTreatment') {
            ctx.getTreatment('exp_sb');
          } else {
            exposedTreatmentWithVariables(ctx, 'exp_sb');
          }
        };
        h.clock.now = anchor + hour;
        h.clock.nextRead = anchor + hour - 1;
        final treatment = exposedTreatmentWithVariables(context, 'exp_sb');
        final int expected =
            shape == 'second read' ? expected2Arms[1] : expected2Arms[0];
        expect(treatment.key, expected);
        expect(treatment.value, {'sb.arm': expected});
      });
    }
  }

  // An override reads twice and returns its first read (arm 1); between its
  // reads it sets a custom assignment, so its second read is arm 0. The
  // exposure logger of that second read installs a config whose arm 1 has
  // other variables and reads arm 1. The returned arm 1's variables come from
  // the override's own read, never from the logger's.
  test('aLoggersReadNeverSuppliesTheReturnedTreatmentsVariables', () async {
    final context = await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            _TwoReadContext(
                clock, config, data, provider, publisher, logger, false,
                between: (ctx) => ctx.setCustomAssignment('exp_sb', 0)));
    h.clock.now = anchor + hour + 10;
    expect(expected2Arms[1], 1);
    h.capture.onExposure = (ctx, exposure) {
      if (exposure.variant != 0) {
        return;
      }
      final reconfigured = sb(2, hour)..iteration = 2;
      reconfigured.variants[1] =
          ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
      ctx.setData(dataOf([reconfigured]));
      ctx.setCustomAssignment('exp_sb', 1);
      expect(ctx.getTreatment('exp_sb'), 1);
      expect(ctx.getAssignment('exp_sb').variables, {'sb.arm': 99});
    };
    final treatment = exposedTreatmentWithVariables(context, 'exp_sb');
    expect(treatment.key, 1);
    expect(treatment.value, {'sb.arm': 1});
  });

  // The same, with the read in an overridden logEvent before it calls super:
  // reads during the context's event dispatch never supply the variables.
  test('anExposureHookReadBeforeSuperNeverSuppliesTheVariables', () async {
    late _HookingContext hooked;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) => hooked =
            _HookingContext(clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + hour + 10;
    expect(expected2Arms[1], 1);
    var fired = false;
    hooked.beforeSuper = (ctx, type, data) {
      if (fired ||
          type != EventType.exposure ||
          (data as Exposure).variant != 0) {
        return;
      }
      fired = true;
      final reconfigured = sb(2, hour)..iteration = 2;
      reconfigured.variants[1] =
          ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
      ctx.setData(dataOf([reconfigured]));
      ctx.setCustomAssignment('exp_sb', 1);
      expect(ctx.getTreatment('exp_sb'), 1);
    };
    final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
    expect(treatment.key, 1);
    expect(treatment.value, {'sb.arm': 1});
  });

  // The context's own dispatch runs an overridden logEvent or logError one
  // level deeper than the read that triggered it, so a read the override
  // makes before calling super is nested and never supplies the variables.
  for (final type in [EventType.exposure, EventType.error]) {
    test('an overridden logEvent before super runs nested ($type)', () async {
      late _DepthContext context;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _DepthContext(
                  clock, config, data, provider, publisher, logger));
      h.clock.now = anchor + hour + 10;
      context.watch = type;
      if (type == EventType.exposure) {
        context.getTreatment('exp_sb');
      } else {
        context.failNextRefresh = true;
        await context.refresh().catchError((_) {});
      }
      expect(context.depths, isNotEmpty);
      expect(context.depths.first, greaterThan(context.callerDepth + 1));
    });
  }

  // refresh calls the data provider, and an overridden logError, one level
  // deeper than its caller, so a read either makes is nested.
  test('refresh calls the provider and logError nested', () async {
    late _DepthContext context;
    final _DepthProvider provider = _DepthProvider(h.dataProvider);
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, _, publisher, logger) => context =
            _DepthContext(clock, config, data, provider, publisher, logger));
    h.dataProvider.next = dataOf([sb(2, hour)]);
    await context.refresh();
    expect(provider.depths, [context.callerDepth + 1]);
    context.failNextRefresh = true;
    await context.refresh().catchError((_) {});
    expect(context.logErrorDepths, [context.callerDepth + 2]);
  });

  // The same, with the hook's read made from a getExperiment or getAssignment
  // override during the override's second read: a read nested in another
  // read never supplies the variables either.
  for (final hookIn in ['getExperiment', 'getAssignment']) {
    test('aReadNestedIn${hookIn}NeverSuppliesTheVariables', () async {
      late _HookingContext hooked;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              hooked = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  hookIn: hookIn));
      h.clock.now = anchor + hour + 10;
      var fired = false;
      hooked.onLookup = (ctx) {
        if (fired || !hooked.secondRead) {
          return;
        }
        fired = true;
        final reconfigured = sb(2, hour)..iteration = 2;
        reconfigured.variants[1] =
            ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
        ctx.setData(dataOf([reconfigured]));
        ctx.setCustomAssignment('exp_sb', 1);
        expect(ctx.getTreatment('exp_sb'), 1);
        ctx.setCustomAssignment('exp_sb', 0);
      };
      final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
      expect(fired, isTrue);
      expect(treatment.key, 1);
      expect(treatment.value, {'sb.arm': 1});
    });
  }

  // A read nested in a getExperiment or getAssignment override during a
  // variable lookup reads the clock itself; the lookup's candidate keeps the
  // lookup's reading.
  for (final hookIn in ['getExperiment', 'getAssignment']) {
    test('aReadNestedIn${hookIn}ReadsItsOwnClock', () async {
      late _HookingContext hooked;
      await h.create(dataOf([sb(2, hour), switchback(2, 'exp_other', 2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              hooked = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  hookIn: hookIn));
      expect(expected2Arms[0], isNot(expected2Arms[1]));
      h.clock.now = anchor + hour + 10;
      var nested = false;
      hooked.onLookup = (ctx) {
        if (nested) {
          return;
        }
        nested = true;
        ctx.peekTreatment('exp_other');
      };
      // The lookup's single reading is in period 0; the nested read's is in
      // period 1.
      h.clock.nextRead = anchor + 10;
      expect(hooked.peekVariableValue('sb.arm', -1), expected2Arms[0]);
      expect(switchbackResolutionForTest(hooked, 'exp_other'), isNotNull);
    });
  }

  // A getAssignment override reading another switchback before super, with
  // the clock crossing a boundary between the lookup's reading and the
  // nested read: each resolves, and is exposed, in its own period.
  test('aReadBeforeSuperAcrossABoundaryKeepsBothPeriods', () async {
    late _HookingContext hooked;
    await h.create(dataOf([sb(2, hour), switchback(2, 'exp_other', 2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) => hooked =
            _HookingContext(clock, config, data, provider, publisher, logger,
                hookIn: 'getAssignment'));
    expect(expected2Arms[0], isNot(expected2Arms[1]));
    int? nestedVariant;
    var fired = false;
    hooked.onLookup = (ctx) {
      if (fired) {
        return;
      }
      fired = true;
      h.clock.now = anchor + hour;
      nestedVariant = ctx.getTreatment('exp_other');
    };
    h.clock.now = anchor + hour - 1;
    expect(hooked.getVariableValue('sb.arm', -1), expected2Arms[0]);
    expect(nestedVariant, expected2Arms[1]);
    // The override's own getTreatment reads twice; the first read of each
    // experiment carries its period.
    final published = await h.publishExposures(hooked);
    expect(published.firstWhere((e) => e.name == 'exp_other'),
        exposure(2, 'exp_other', expected2Arms[1], anchor + hour));
    expect(published.firstWhere((e) => e.name == 'exp_sb'),
        exposure(1, 'exp_sb', expected2Arms[0], anchor + hour - 1));
  });

  // A variable lookup nested in another lookup's candidate (a getAssignment
  // override reading another key before super) leaves the candidate the
  // enclosing lookup's reading.
  test('aNestedVariableLookupLeavesTheCandidateItsReading', () async {
    final other = switchback(2, 'exp_other', 2, hour);
    other.variants[0] = ExperimentVariant(name: 'A', config: '{"o.arm":0}');
    other.variants[1] = ExperimentVariant(name: 'B', config: '{"o.arm":1}');
    late _HookingContext hooked;
    await h.create(dataOf([sb(2, hour), other]),
        subclass: (clock, config, data, provider, publisher, logger) => hooked =
            _HookingContext(clock, config, data, provider, publisher, logger,
                hookIn: 'getAssignment'));
    expect(expected2Arms[0], isNot(expected2Arms[1]));
    h.clock.now = anchor + hour + 10;
    var nested = false;
    hooked.onLookup = (ctx) {
      if (nested) {
        return;
      }
      nested = true;
      ctx.peekVariableValue('o.arm', -1);
    };
    h.clock.nextRead = anchor + 10;
    expect(hooked.peekVariableValue('sb.arm', -1), expected2Arms[0]);
  });

  // An override that calls the public logEvent, or reads inside a checkReady
  // override, between its own reads: the logger's or checkReady's read is
  // nested and never supplies the variables.
  for (final via in ['public logEvent', 'checkReady']) {
    test(
        'aReadFrom${via == 'checkReady' ? 'CheckReady' : 'APublicLogEvent'}'
        'NeverSuppliesTheVariables', () async {
      late _HookingContext hooked;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              hooked = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  hookIn: via == 'checkReady' ? 'checkReady' : 'between'));
      h.clock.now = anchor + hour + 10;
      expect(expected2Arms[1], 1);
      void readAnotherArm1(Context ctx) {
        final reconfigured = sb(2, hour)..iteration = 2;
        reconfigured.variants[1] =
            ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
        ctx.setData(dataOf([reconfigured]));
        ctx.setCustomAssignment('exp_sb', 1);
        expect(ctx.getTreatment('exp_sb'), 1);
        ctx.setCustomAssignment('exp_sb', 0);
      }

      var fired = false;
      if (via == 'checkReady') {
        hooked.onLookup = (ctx) {
          if (fired || !hooked.secondRead) {
            return;
          }
          fired = true;
          readAnotherArm1(ctx);
        };
      } else {
        h.capture.onEvent = (ctx, type, data) {
          if (fired || type != EventType.goal) {
            return;
          }
          fired = true;
          readAnotherArm1(ctx);
        };
        hooked.onLookup = (ctx) => ctx.logEvent(EventType.goal, null);
      }
      final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
      expect(fired, isTrue);
      expect(treatment.key, 1);
      expect(treatment.value, {'sb.arm': 1});
    });
  }

  // An override reads its treatment, then peeks (treatment or variable);
  // during the peek a checkReady or getAssignment override reads another
  // arm 1 under other variables. Reads nested in a peek never supply the
  // returned treatment's variables.
  for (final peek in ['peekTreatment', 'peekVariableValue']) {
    for (final hookIn in ['checkReady', 'getAssignment']) {
      test('aReadNestedIn${hookIn}During${peek}NeverSuppliesTheVariables',
          () async {
        late _HookingContext hooked;
        await h.create(dataOf([sb(2, hour)]),
            subclass: (clock, config, data, provider, publisher, logger) =>
                hooked = _HookingContext(
                    clock, config, data, provider, publisher, logger,
                    hookIn: hookIn, thenPeek: peek));
        h.clock.now = anchor + hour + 10;
        expect(expected2Arms[1], 1);
        var fired = false;
        hooked.onLookup = (ctx) {
          if (fired || !hooked.peeking) {
            return;
          }
          fired = true;
          final reconfigured = sb(2, hour)..iteration = 2;
          reconfigured.variants[1] =
              ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
          ctx.setData(dataOf([reconfigured]));
          ctx.setCustomAssignment('exp_sb', 1);
          expect(ctx.getTreatment('exp_sb'), 1);
        };
        final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
        expect(fired, isTrue);
        expect(treatment.key, 1);
        expect(treatment.value, {'sb.arm': 1});
      });
    }
  }

  // A getAssignment override that reads the same experiment (through a
  // public read) before super: the nested read reads the clock itself, and
  // the lookup's candidate keeps the lookup's reading.
  test('aSameExperimentReadNestedInGetAssignmentReadsItsOwnClock', () async {
    late _HookingContext hooked;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) => hooked =
            _HookingContext(clock, config, data, provider, publisher, logger,
                hookIn: 'getAssignment'));
    expect(expected2Arms[0], isNot(expected2Arms[1]));
    var nested = false;
    hooked.onLookup = (ctx) {
      if (nested) {
        return;
      }
      nested = true;
      ctx.peekTreatment('exp_sb');
    };
    h.clock.now = anchor + hour + 10;
    h.clock.nextRead = anchor + 10;
    expect(hooked.peekVariableValue('sb.arm', -1), expected2Arms[0]);
  });

  // Between its own reads, an override calls an SDK method that reaches
  // user code (a getExperiment or setOverride override, setTimeout, or the
  // publisher), which reads another arm 1 under other variables. Such a read
  // is nested in that call and never supplies the returned treatment's
  // variables.
  for (final call in [
    'getAssignment',
    'getVariableAssignment',
    'setOverrides',
    'track',
    'publish',
    'getAssignment of a cold slot',
    'getAssignment of a warm slot',
    'checkReady (isReady)',
    'logError',
    'finalize',
  ]) {
    test('a read reached through $call never supplies the variables', () async {
      late _HookingContext hooked;
      void Function(Context)? onPublish;
      final publisher = _CallbackPublisher((ctx) => onPublish?.call(ctx));
      await h.create(
          dataOf([sb(2, hour), asUnit(switchback(2, 'exp_other', 2, hour))]),
          subclass: (clock, config, data, provider, _, logger) => hooked =
              _HookingContext(clock, config, data, provider, publisher, logger,
                  hookIn: call, thenCall: call));
      h.clock.now = anchor + hour + 10;
      expect(expected2Arms[1], 1);
      if (call == 'getAssignment of a warm slot') {
        hooked.peekTreatment('exp_other');
      }
      var fired = false;
      void readAnotherArm1(Context ctx) {
        if (fired || !hooked.calling) {
          return;
        }
        fired = true;
        final reconfigured = sb(2, hour)..iteration = 2;
        reconfigured.variants[1] =
            ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
        ctx.setData(dataOf([reconfigured]));
        ctx.setCustomAssignment('exp_sb', 1);
        expect(ctx.getTreatment('exp_sb'), 1);
      }

      hooked.onLookup = readAnotherArm1;
      onPublish = readAnotherArm1;
      final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
      expect(fired, isTrue);
      expect(treatment.key, 1);
      expect(treatment.value, {'sb.arm': 1});
    });
  }

  test('a logger on another context never supplies the variables', () async {
    final otherHarness = Harness();
    final other = await otherHarness.create(dataOf([sb(2, hour)]));
    final original = sb(2, hour);
    late _HookingContext hooked;
    await h.create(dataOf([original]),
        subclass: (clock, config, data, provider, publisher, logger) => hooked =
            _HookingContext(clock, config, data, provider, publisher, logger,
                thenCall: 'other context'));
    h.clock.now = anchor + hour + 10;
    expect(expected2Arms[1], 1);

    MapEntry<int, Map<String, dynamic>>? loggerRead;
    otherHarness.capture.onEvent = (_, type, __) {
      if (type != EventType.goal) {
        return;
      }
      final reconfigured = sb(2, hour)..iteration = 2;
      reconfigured.variants[1] =
          ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
      hooked.setData(dataOf([reconfigured]));
      try {
        final variant = hooked.getTreatment('exp_sb');
        loggerRead =
            MapEntry(variant, hooked.getAssignment('exp_sb').variables);
      } finally {
        hooked.setData(dataOf([original]));
      }
    };
    hooked.afterCall = () => other.track('goal', null);

    final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
    expect(loggerRead?.key, 1);
    expect(loggerRead?.value, {'sb.arm': 99});
    expect(treatment.key, 1);
    expect(treatment.value, {'sb.arm': 1});
  });

  for (final entry in ['createContext', 'getContextData', 'setUnits']) {
    test('$entry callbacks never supply the treatment variables', () async {
      final original = sb(2, hour);
      late _HookingContext hooked;
      await h.create(dataOf([original]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              hooked = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  thenCall: 'other context'));
      h.clock.now = anchor + hour + 10;
      expect(expected2Arms[1], 1);

      MapEntry<int, Map<String, dynamic>>? loggerRead;
      void independentRead() {
        final reconfigured = sb(2, hour)..iteration = 2;
        reconfigured.variants[1] =
            ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
        hooked.setData(dataOf([reconfigured]));
        try {
          final variant = hooked.getTreatment('exp_sb');
          loggerRead =
              MapEntry(variant, hooked.getAssignment('exp_sb').variables);
        } finally {
          hooked.setData(dataOf([original]));
        }
      }

      final config = ContextConfig.create()..setPublishDelay(-1);
      Future<void>? ready;
      hooked.afterCall = () {
        if (entry == 'setUnits') {
          final context = _ConstructorHookContext(config, independentRead);
          ready = context.waitUntilReady();
        } else {
          final sdk = ABSmartly(ABSmartlyConfig.create(
              client: Client.create(
                  ClientConfig.create(
                      endpoint: 'https://example.invalid',
                      apiKey: 'test',
                      application: 'app',
                      environment: 'test'),
                  httpClient: _UnusedHttpClient()),
              contextDataProvider: _CallbackDataProvider(independentRead),
              contextEventHandler: RecordingPublisher()));
          ready = entry == 'createContext'
              ? sdk.createContext(config).waitUntilReady()
              : sdk.getContextData().then<void>((_) {});
        }
      };
      final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
      expect(loggerRead?.key, 1);
      expect(loggerRead?.value, {'sb.arm': 99});
      expect(treatment.key, 1);
      expect(treatment.value, {'sb.arm': 1});
      await ready;
    });
  }

  for (final variable in [true, false]) {
    test('a cross-context logger reads its own clock (variable: $variable)',
        () async {
      final otherHarness = Harness();
      final other = await otherHarness.create(dataOf([sb(2, hour)]));
      late _HookingContext hooked;
      await h.create(dataOf([sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              hooked = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  hookIn: 'getAssignment', peekAfterSuper: 'getAssignment'));
      final start = variable ? anchor + hour - 1 : anchor + 10;
      final nestedAt = variable ? anchor + hour : start;
      final exposedAt = variable ? start : anchor + 30;
      int? nestedVariant;
      int? nestedAtObserved;
      var fired = false;
      otherHarness.capture.onEvent = (_, type, __) {
        if (type == EventType.goal) {
          nestedVariant = hooked.getAssignment('exp_sb').variant;
          nestedAtObserved = h.clock.now;
        }
      };
      hooked.onLookup = (_) {
        if (fired) return;
        fired = true;
        h.clock.now = nestedAt;
        other.track('goal', null);
        h.clock.now = variable ? nestedAt : exposedAt;
      };
      h.clock.now = start;
      expect(
          variable
              ? hooked.getVariableValue('sb.arm', -1)
              : hooked.getTreatment('exp_sb'),
          expected2Arms[0]);
      expect(nestedVariant, expected2Arms[variable ? 1 : 0]);
      expect(nestedAtObserved, nestedAt);
      expect(await h.publishExposures(hooked),
          [exposure(1, 'exp_sb', expected2Arms[0], exposedAt)]);
    });
  }

  // An Assignment a getAssignment override returns may compute its variant
  // (a getter). It is read within the treatment read, so a read the getter
  // makes is nested and never supplies the returned treatment's variables.
  test('aReadFromAnAssignmentGetterNeverSuppliesTheVariables', () async {
    late _HookingContext hooked;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) => hooked =
            _HookingContext(clock, config, data, provider, publisher, logger,
                hookIn: 'Assignment.variant'));
    h.clock.now = anchor + hour + 10;
    expect(expected2Arms[1], 1);
    // The getter reads once the second read's exposure is queued, i.e. when
    // getTreatment reads the variant it returns.
    var armed = false;
    h.capture.onExposure = (ctx, exposure) {
      if (hooked.secondRead && exposure.variant == 0) {
        armed = true;
      }
    };
    var fired = false;
    hooked.onLookup = (ctx) {
      if (fired || !armed) {
        return;
      }
      fired = true;
      final reconfigured = sb(2, hour)..iteration = 2;
      reconfigured.variants[1] =
          ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
      ctx.setData(dataOf([reconfigured]));
      ctx.setCustomAssignment('exp_sb', 1);
      expect(ctx.getTreatment('exp_sb'), 1);
      ctx.setCustomAssignment('exp_sb', 0);
    };
    final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
    expect(fired, isTrue);
    expect(treatment.key, 1);
    expect(treatment.value, {'sb.arm': 1});
  });

  // A provider whose completer the app completes synchronously, between the
  // override's reads, runs the refresh continuation there; what it runs is
  // nested.
  test('aSynchronousRefreshNeverSuppliesTheVariables', () async {
    late _HookingContext hooked;
    final provider = _SyncProvider();
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, _, publisher, logger) => hooked =
            _HookingContext(clock, config, data, provider, publisher, logger,
                hookIn: 'refresh', thenCall: 'refresh'));
    h.clock.now = anchor + hour + 10;
    expect(expected2Arms[1], 1);
    final reconfigured = sb(2, hour)..iteration = 2;
    reconfigured.variants[1] =
        ExperimentVariant(name: 'B', config: '{"sb.arm":99}');
    var fired = false;
    hooked.onLookup = (ctx) {
      if (fired) {
        return;
      }
      fired = true;
      ctx.setCustomAssignment('exp_sb', 1);
      expect(ctx.getTreatment('exp_sb'), 1);
    };
    hooked.afterCall = () => provider.pending!.complete(dataOf([reconfigured]));
    final treatment = exposedTreatmentWithVariables(hooked, 'exp_sb');
    expect(fired, isTrue);
    expect(treatment.key, 1);
    expect(treatment.value, {'sb.arm': 1});
  });

  // A getAssignment (or getVariableAssignment) override that peeks the same
  // experiment after super, at a later reading in the same period: the
  // exposure keeps the reading of the read that exposes it, for a variable
  // read and a treatment read.
  for (final readOverrideAndPeek in [
    ['getVariableValue', 'getAssignment', 'peekTreatment'],
    ['getTreatment', 'getAssignment', 'peekTreatment'],
    ['getVariableValue', 'getAssignment', 'peekVariableValue'],
    ['getVariableValue', 'getVariableAssignment', 'peekTreatment'],
    ['getVariableValue', 'getVariableAssignment', 'peekVariableValue'],
    ['getTreatment', 'getAssignment', 'peekTreatment then getAssignment'],
    ['getVariableValue', 'getAssignment', 'peekTreatment then getAssignment'],
    [
      'getVariableValue',
      'getVariableAssignment',
      'peekTreatment then getAssignment'
    ],
  ]) {
    final String read = readOverrideAndPeek[0];
    final String override = readOverrideAndPeek[1];
    final String peek = readOverrideAndPeek[2];
    test(
        'aPeekAfterSuperKeepsTheExposingReadsInstant ($read, $override, $peek)',
        () async {
      late _HookingContext hooked;
      await h.create(dataOf([sb(2, hour), switchback(2, 'exp_other', 2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              hooked = _HookingContext(
                  clock, config, data, provider, publisher, logger,
                  peekAfterSuper: override));
      var peeked = false;
      hooked.afterSuper = (ctx) {
        if (peeked) {
          return;
        }
        peeked = true;
        h.clock.now = anchor + 10;
        if (peek == 'peekVariableValue') {
          ctx.peekVariableValue('sb.arm', -1);
        } else {
          ctx.peekTreatment('exp_sb');
        }
        if (peek.endsWith('then getAssignment')) {
          ctx.getAssignment('exp_other');
        }
      };
      h.clock.now = anchor + 5;
      if (read == 'getVariableValue') {
        hooked.getVariableValue('sb.arm', -1);
      } else {
        hooked.getTreatment('exp_sb');
      }
      expect(peeked, isTrue);
      expect(await h.publishExposures(hooked),
          [exposure(1, 'exp_sb', expected2Arms[0], anchor + 5)]);
    });
  }

  // A subclass that overrides getAssignment decides variable reads too, for
  // a switchback as for a unit experiment.
  for (final switchback in [false, true]) {
    test(
        'aGetAssignmentOverrideDecidesVariableReads'
        '${switchback ? 'ForASwitchback' : 'ForAUnitExperiment'}', () async {
      final experiment = sb(2, hour)..fullOnVariant = 1;
      final context = await h.create(
          dataOf([switchback ? experiment : asUnit(experiment)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              _VariableOverridingContext(
                  clock, config, data, provider, publisher, logger));
      h.clock.now = anchor + 10;
      expect(context.peekVariableValue('sb.arm', -1), 'customer');
      expect(context.getVariableValue('sb.arm', -1), 'customer');
    });
  }

  // A provider can build an Experiment itself; on the web an int field may
  // then be infinite, or 2^63 or more, which no Java long (and so no
  // Collector schedule) can hold. Such a period or seed is unservable:
  // control, nothing exposed.
  for (final field in ['infinite period', 'period of 2^63', 'infinite seed']) {
    test('a provider-built $field is unservable', () async {
      if (!identical(0, 0.0)) {
        return; // On the VM an int is a 64-bit integer.
      }
      final dynamic value =
          field == 'period of 2^63' ? 9223372036854775808.0 : double.infinity;
      final experiment = sb(2, hour);
      if (field == 'infinite seed') {
        experiment.seedHi = value as int;
      } else {
        experiment.switchbackPeriodMs = value as int;
      }
      final context = await h.create(dataOf([experiment]),
          attributes: {clusterPath: 'Faro'}, clusterAttribute: false);
      h.clock.now = anchor + 10;
      expect(context.getTreatment('exp_sb'), 0);
      expect(context.getPendingCount(), 0);
    });
  }

  // On the VM an int is a Java long: the largest one is a servable period.
  test('aPeriodOfTheLargestLongIsServable', () async {
    if (identical(0, 0.0)) {
      return; // The web has no such int.
    }
    final context = await h.create(
        dataOf([sb(2, hour)..switchbackPeriodMs = (1 << 62) - 1 + (1 << 62)]));
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    expect(context.getPendingCount(), 1);
  });

  // A customer Experiment whose noSuchMethod returns normally: its switchback
  // fields live in the SDK's per-object storage, and the context serves it as
  // a switchback.
  test('aLenientCustomerExperimentIsServedAsASwitchback', () async {
    final source = sb(2, hour);
    final experiment = _LenientExperiment(asUnit(sb(2, hour)))
      ..randomizationType = 'switchback'
      ..switchbackClusters = source.switchbackClusters
      ..switchbackStartAt = source.switchbackStartAt
      ..switchbackPeriodMs = source.switchbackPeriodMs
      ..switchbackDesignType = source.switchbackDesignType;
    expect(experiment.randomizationType, 'switchback');
    expect(experiment.switchbackClusters, source.switchbackClusters);
    expect(experiment.switchbackPeriodMs, hour);

    final context = await h.create(dataOf([experiment]));
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), expected2Arms[0]);
    final resolution = switchbackResolutionForTest(context, 'exp_sb')!;
    expect(resolution.applies, isTrue);
    expect(resolution.unitType, unitType);
  });

  // Q8: a filtered fallback is kept once per continuous filtered state, as
  // Java's not-found path keys it by the bare name: crossing a period
  // boundary while filtered exposes nothing new.
  test('a filtered fallback is exposed once across a period boundary',
      () async {
    late _HookingContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _HookingContext(
                clock, config, data, provider, publisher, logger,
                peekAfterSuper: 'getAssignment'));
    context.hideExperiment = true;
    h.clock.now = anchor + hour + 10;
    expect(context.getTreatment('exp_sb'), 0);
    h.clock.now = anchor + 2 * hour + 10;
    expect(context.getTreatment('exp_sb'), 0);
    h.clock.now = anchor + 3 * hour + 10;
    expect(context.getTreatment('exp_sb'), 0);
    final exposures = await h.publishExposures(context);
    expect(exposures, hasLength(1));
    expect(exposures.single.variant, 0);
  });

  // A lookup that installs another grid and reads it before returning the
  // definition it looked up first is read under that definition: it neither
  // takes the other grid's slot, its cluster, nor its fallback.
  test('a superseded lookup is served by the definition it returns', () async {
    late _ScriptedContext context;
    final a = sb(2, hour)..fullOnVariant = 1;
    final b = sb(2, hour)..switchbackClusters = {unitType: 'no_such_path'};
    await h.create(dataOf([a]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    context.lookup = (name, lookUp) {
      context.lookup = null;
      final ExperimentVariables? before = lookUp();
      context.setData(dataOf([b]));
      expect(context.peekTreatment(name), 0);
      return before;
    };
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor + 10, fullOn: true)]);
  });

  test('a superseded hidden lookup keeps the new grid\'s fallback', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    context.lookup = (name, lookUp) {
      context.lookup = (_, __) => null;
      context.setData(dataOf([sb(2, 2 * hour)]));
      expect(context.getTreatment(name), 0);
      return null;
    };
    expect(context.peekTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), hasLength(1));
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), isEmpty);
  });

  // A superseded hidden read exposes its own grid's fallback, not the one a
  // nested read exposed under the replacing grid; later reads under that grid
  // expose nothing.
  test('a superseded hidden read exposes its own fallback', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    context.lookup = (name, lookUp) {
      context.lookup = (_, __) => null;
      context.setData(dataOf([sb(2, 2 * hour)]));
      expect(context.getTreatment(name), 0);
      return null;
    };
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), hasLength(2));
    expect(context.getTreatment('exp_sb'), 0);
    expect(await h.publishExposures(context), isEmpty);
  });

  // A slot a read nested in the lookup filled serves the outer read with the
  // variables of the outer lookup.
  test('a slot a nested read filled serves the outer lookup\'s variables',
      () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    context.lookup = (name, lookUp) {
      context.lookup = null;
      expect(context.getVariableValue('sb.arm', -1), 1);
      final ExperimentVariables installed = lookUp()!;
      return ExperimentVariables()
        ..data = installed.data
        ..variables = [
          {'sb.arm': 10},
          {'sb.arm': 11}
        ];
    };
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context), hasLength(1));
  });

  // A slot a read nested in the resolution filled serves the outer read with
  // the variables of the outer lookup.
  test('a slot a nested resolution filled serves the outer lookup\'s variables',
      () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    final int arm = expected2Arms[0];
    ExperimentVariables? wrapped(
        String name, ExperimentVariables? Function() lookUp) {
      final ExperimentVariables installed = lookUp()!;
      return ExperimentVariables()
        ..data = installed.data
        ..variables = [
          {'sb.arm': 10},
          {'sb.arm': 11}
        ];
    }

    context.lookup = wrapped;
    context.onUnitHash = () {
      context.lookup = null;
      expect(context.getVariableValue('sb.arm', -1), arm);
      context.lookup = wrapped;
    };
    expect(context.getVariableValue('sb.arm', -1), 10 + arm);
    expect(await h.publishExposures(context), hasLength(1));
  });

  // A unit experiment an override serves in place of an installed switchback
  // keeps the variables it was resolved with, as a unit slot does in 2.x.
  test('a unit served over an installed switchback keeps its variables',
      () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    final unit = asUnit(sb(2, hour))..fullOnVariant = 1;
    int arm = 10;
    context.lookup = (name, lookUp) => ExperimentVariables()
      ..data = unit
      ..variables = [
        {'sb.arm': arm},
        {'sb.arm': arm + 1}
      ];
    h.clock.now = anchor + 10;
    expect(context.getVariableValue('sb.arm', -1), 11);
    arm = 20;
    h.clock.now = anchor + 20;
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context), hasLength(1));
  });

  // The variables a wrapper served are those its read returns and pairs,
  // even when an exposure hook reads the slot unwrapped meanwhile, and an
  // Assignment already returned keeps its own.
  for (final api in ['getVariableValue', 'exposedTreatmentWithVariables']) {
    test(
        'a hook reading the slot unwrapped leaves a wrapper its variables '
        '($api)', () async {
      late _ScriptedContext context;
      await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _ScriptedContext(
                  clock, config, data, provider, publisher, logger));
      bool wrap = true;
      context.lookup = (name, lookUp) {
        final ExperimentVariables? installed = lookUp();
        return installed == null || !wrap
            ? installed
            : (ExperimentVariables()
              ..data = installed.data
              ..variables = [
                {'sb.arm': 10},
                {'sb.arm': 11}
              ]);
      };
      h.capture.onExposure = (ctx, exposure) {
        wrap = false;
        expect(ctx.peekVariableValue('sb.arm', -1), 1);
        expect(ctx.peekTreatment('exp_sb'), 1);
        wrap = true;
      };
      h.clock.now = anchor + 10;
      if (api == 'getVariableValue') {
        expect(context.getVariableValue('sb.arm', -1), 11);
      } else {
        final pair = exposedTreatmentWithVariables(context, 'exp_sb');
        expect(pair.key, 1);
        expect(pair.value['sb.arm'], 11);
      }
      h.capture.onExposure = null;
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  test('an Assignment already returned keeps its variables', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    final Assignment held = context.getAssignment('exp_sb');
    final Map<String, dynamic> before = held.variables;
    context.lookup = (name, lookUp) {
      final ExperimentVariables installed = lookUp()!;
      return ExperimentVariables()
        ..data = installed.data
        ..variables = [
          {'sb.arm': 10},
          {'sb.arm': 11}
        ];
    };
    expect(context.getAssignment('exp_sb').variables['sb.arm'], 11);
    expect(held.variables, same(before));
    expect(context.getTreatment('exp_sb'), 1);
    context.lookup = null;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), hasLength(1));
  });

  // A lookup that installs a changed definition of a served switchback's
  // name exposes the served switchback again once, then nothing more.
  for (final install in ['iteration', 'period', 'unit id', 'equal unit']) {
    test('a served switchback over a reentrant $install install', () async {
      final bool unit = install.contains('unit');
      Experiment installedOf() => unit
          ? (asUnit(sb(2, hour))..id = install == 'unit id' ? 8 : 7)
          : (sb(2, hour)
            ..iteration = install == 'iteration' ? 2 : 1
            ..switchbackPeriodMs = install == 'period' ? 3 * hour : hour);
      final Experiment served = sb(2, 2 * hour)..fullOnVariant = 1;
      late _ScriptedContext context;
      await h.create(
          dataOf([unit ? (asUnit(sb(2, hour))..id = 7) : sb(2, hour)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _ScriptedContext(
                  clock, config, data, provider, publisher, logger));
      ContextData? reentrant;
      context.lookup = (name, lookUp) {
        lookUp();
        final ContextData? data = reentrant;
        reentrant = null;
        if (data != null) {
          context.setData(data);
        }
        return ExperimentVariables()
          ..data = Experiment.fromMap(served.toMap())
          ..variables = [
            {'sb.arm': 0},
            {'sb.arm': 1}
          ];
      };
      h.clock.now = anchor + 10;
      expect(context.getTreatment('exp_sb'), 1);
      expect(await h.publishExposures(context), hasLength(1));
      reentrant = dataOf([installedOf()]);
      for (int i = 0; i < 3; ++i) {
        h.clock.now += 5;
        expect(context.getTreatment('exp_sb'), 1);
      }
      expect(await h.publishExposures(context),
          hasLength(install == 'equal unit' ? 0 : 1));
    });
  }

  // Any change of the identity of the same-name unit experiment exposes a
  // served switchback again; a seed or audience change does not, as for
  // the unit experiment's own assignments.
  for (final change in [
    'iteration',
    'unitType',
    'fullOn',
    'traffic',
    'seed',
    'audience',
    'switchback to unit'
  ]) {
    test('a served switchback after an installed $change change', () async {
      final Experiment served = sb(2, 2 * hour)..fullOnVariant = 1;
      late _InjectingContext context;
      await h.create(
          dataOf([
            change == 'switchback to unit'
                ? sb(2, hour)
                : (asUnit(sb(2, hour))..id = 7)
          ]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _InjectingContext(
                  clock, config, data, provider, publisher, logger, served));
      h.clock.now = anchor + 10;
      context.getTreatment('exp_sb');
      expect(await h.publishExposures(context), hasLength(1));
      final Experiment next = asUnit(sb(2, hour))..id = 7;
      switch (change) {
        case 'iteration':
          next.iteration = 2;
          break;
        case 'unitType':
          next.unitType = 'device_id';
          break;
        case 'fullOn':
          next.fullOnVariant = 1;
          break;
        case 'traffic':
          next.trafficSplit = [0.5, 0.5];
          break;
        case 'seed':
          next.seedHi = 99;
          break;
        case 'audience':
          next.audience = '{"filter":[{"value":true}]}';
          break;
        case 'switchback to unit':
          next.id = 1;
          break;
      }
      await h.refreshTo(context, [next]);
      h.clock.now = anchor + 20;
      context.getTreatment('exp_sb');
      context.getTreatment('exp_sb');
      expect(await h.publishExposures(context),
          hasLength(['seed', 'audience'].contains(change) ? 0 : 1));
    });
  }

  // A wrapper's read of a warm slot exposes what the slot would: its rule
  // override, its serving unit and cluster-read instant, nothing for a
  // pre-start slot. The view is built once while the wrapper's variables
  // stay the same, and follows the slot's exposure.
  // The same variables on every lookup, as an override holding them would.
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

  test('a wrapper read of a warm rule-override slot', () async {
    late _ScriptedContext context;
    await h.create(
        dataOf([
          sb(2, hour)
            ..assignmentRules = '{"rules":[{"type":"assign","variant":1,'
                '"environments":[],"conditions":{"value":true}}]}'
        ]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context), [
      exposure(1, 'exp_sb', 1, anchor + 10, assigned: false, ruleOverride: true)
    ]);
  });

  test('a wrapper read of a warm pre-start slot exposes nothing', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor - 10;
    expect(context.peekTreatment('exp_sb'), 0);
    context.lookup = withOwnVariables;
    expect(context.getVariableValue('sb.arm', -1), 10);
    expect(context.getTreatment('exp_sb'), 0);
    expect(context.getPendingCount(), 0);
  });

  test('a wrapper read of a warm slot keeps its cluster-read instant',
      () async {
    late _ScriptedContext context;
    await h.create(
        dataOf([
          sb(2, hour)
            ..switchbackClusters = {unitType: 'city'}
            ..switchbackClusterValues = ['Faro']
        ]),
        clusterAttribute: false,
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    context.setAttribute('city', 'Faro');
    final int variant = context.peekTreatment('exp_sb');
    h.clock.now = anchor + 20;
    context.setAttribute('city', 'Lisboa');
    context.lookup = withOwnVariables;
    expect(context.getVariableValue('sb.arm', -1), 10 + variant);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', variant, anchor + 10)]);
  });

  test('a wrapper with the same variables reuses its view of the slot',
      () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    final List<Map<String, dynamic>?> own = [
      {'sb.arm': 10},
      {'sb.arm': 11}
    ];
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 1);
    context.lookup = (name, lookUp) => ExperimentVariables()
      ..data = lookUp()!.data
      ..variables = own;
    ContextCounters.reset();
    expect(context.getAssignment('exp_sb').exposed, isTrue);
    for (int i = 0; i < 3; ++i) {
      h.clock.now += 5;
      expect(context.getVariableValue('sb.arm', -1), 11);
      expect(context.getAssignment('exp_sb').exposed, isTrue);
    }
    expect(ContextCounters.slotViews, 1);
    expect(await h.publishExposures(context), hasLength(1));
  });

  // A view read before its slot is exposed follows the slot: a later read
  // through it sees the exposure and stamps its own read instant.
  test('a held view follows its slot\'s exposure and read instant', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.peekVariableValue('sb.arm', -1), 11);
    h.clock.now = anchor + 20;
    expect(context.getVariableValue('sb.arm', -1), 11);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor + 20, fullOn: true)]);
    context.lookup = null;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.getAssignment('exp_sb').exposed, isTrue);
  });

  // A held view is refreshed from its slot each time it serves a read: the
  // read's own instant, and the slot's exposure since.
  test('a held view is refreshed from its slot', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.peekTreatment('exp_sb'), 1);
    h.clock.now = anchor + 20;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor + 20, fullOn: true)]);
  });

  test('a held view sees its slot exposed by an unwrapped read', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.getAssignment('exp_sb').exposed, isFalse);
    context.lookup = null;
    expect(context.getTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    expect(context.getAssignment('exp_sb').exposed, isTrue);
  });

  // A read that exposes its view after an override exposed the slot itself
  // exposes nothing more.
  test('a view does not expose a slot exposed since it was returned', () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    h.clock.now = anchor + 10;
    expect(context.peekTreatment('exp_sb'), 1);
    context.lookup = withOwnVariables;
    context.afterAssignment = (name) {
      context.lookup = null;
      expect(context.getTreatment(name), 1);
      context.lookup = withOwnVariables;
    };
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), hasLength(1));
  });

  // An overridden arm beyond the variants serves no variables, warm or cold,
  // whatever the wrapper's variables list holds.
  test('a wrapper read of an out-of-range override serves no variables',
      () async {
    late _ScriptedContext context;
    await h.create(dataOf([sb(2, hour)]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _ScriptedContext(
                clock, config, data, provider, publisher, logger));
    context.setOverride('exp_sb', 2);
    ExperimentVariables? threeVariables(
        String name, ExperimentVariables? Function() lookUp) {
      final ExperimentVariables installed = lookUp()!;
      return ExperimentVariables()
        ..data = installed.data
        ..variables = [
          {'sb.arm': 10},
          {'sb.arm': 11},
          {'sb.arm': 12}
        ];
    }

    h.clock.now = anchor + 10;
    context.lookup = threeVariables;
    expect(context.getAssignment('exp_sb').variables, isEmpty);
    context.lookup = null;
    expect(context.getTreatment('exp_sb'), 2);
    context.lookup = threeVariables;
    expect(context.getAssignment('exp_sb').variables, isEmpty);
  });

  // A wrapper's variables serve the read it answers, warm or cold, before or
  // after an unwrapped read, without exposing the period again.
  for (final order in ['installed first', 'wrapper first']) {
    test('a warm slot serves the variables of the lookup ($order)', () async {
      late _ScriptedContext context;
      await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              context = _ScriptedContext(
                  clock, config, data, provider, publisher, logger));
      ExperimentVariables? wrapped(
          String name, ExperimentVariables? Function() lookUp) {
        final ExperimentVariables? installed = lookUp();
        return installed == null
            ? null
            : (ExperimentVariables()
              ..data = installed.data
              ..variables = [
                {'sb.arm': 10},
                {'sb.arm': 11}
              ]);
      }

      h.clock.now = anchor + 10;
      final bool wrapperFirst = order == 'wrapper first';
      context.lookup = wrapperFirst ? wrapped : null;
      expect(context.getVariableValue('sb.arm', -1), wrapperFirst ? 11 : 1);
      context.lookup = wrapperFirst ? null : wrapped;
      h.clock.now = anchor + 20;
      expect(context.getVariableValue('sb.arm', -1), wrapperFirst ? 1 : 11);
      expect(context.peekVariableValue('sb.arm', -1), wrapperFirst ? 1 : 11);
      context.lookup = wrapperFirst ? wrapped : null;
      expect(context.getVariableValue('sb.arm', -1), wrapperFirst ? 11 : 1);
      expect(await h.publishExposures(context), hasLength(1));
    });
  }

  // An install that replaces the installed unit experiment of a served
  // switchback's name exposes the served switchback again, once.
  test('a served switchback is exposed again when the installed unit changes',
      () async {
    final served = sb(2, hour)..fullOnVariant = 1;
    late _InjectingContext context;
    await h.create(dataOf([asUnit(sb(2, hour))..id = 7]),
        subclass: (clock, config, data, provider, publisher, logger) =>
            context = _InjectingContext(
                clock, config, data, provider, publisher, logger, served));
    h.clock.now = anchor + 10;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), hasLength(1));
    await h.refreshTo(context, [asUnit(sb(2, hour))..id = 7]);
    h.clock.now = anchor + 20;
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);
    await h.refreshTo(context, [asUnit(sb(2, hour))..id = 8]);
    h.clock.now = anchor + 30;
    expect(context.getTreatment('exp_sb'), 1);
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context),
        [exposure(1, 'exp_sb', 1, anchor + 30, fullOn: true)]);
  });
}

// Reads its own experiment through the SDK twice and returns the first or
// the second read.
class _TwoReadContext extends Context {
  _TwoReadContext(
      Clock clock,
      ContextConfig config,
      ContextData data,
      ContextDataProvider provider,
      ContextPublisher publisher,
      ContextEventLogger logger,
      this.returnSecond,
      {this.between})
      : super(
            clock,
            config,
            Completer<ContextData>()..complete(data),
            provider,
            publisher,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            logger);

  final bool returnSecond;
  final void Function(Context context)? between;

  @override
  int getTreatment(String experimentName) {
    final int first = super.getTreatment(experimentName);
    between?.call(this);
    final int second = super.getTreatment(experimentName);
    return returnSecond ? second : first;
  }
}

// Implements the released Experiment members; anything newer reaches
// noSuchMethod, which returns null instead of throwing.
class _LenientExperiment extends LegacyExperiment {
  _LenientExperiment(Experiment delegate) : super(delegate);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

// Answers every lookup with its own ExperimentVariables over the installed
// data, as an override written against 2.x may. [install] is installed
// during the next lookup, which then wraps the old definition, or the new
// one when [returnInstalled].
class _WrappingContext extends Context {
  _WrappingContext(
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

  ContextData? install;
  bool returnInstalled = false;
  // Rebuilds the Experiment from its map, as a serializing proxy would.
  bool copyData = false;

  @override
  ExperimentVariables? getExperiment(String experimentName) {
    ExperimentVariables? experiment = super.getExperiment(experimentName);
    final ContextData? data = install;
    if (data != null) {
      install = null;
      setData(data);
      if (returnInstalled) {
        experiment = super.getExperiment(experimentName);
      }
    }
    return experiment == null
        ? null
        : (ExperimentVariables()
          ..data = copyData
              ? Experiment.fromMap(experiment.data.toMap())
              : experiment.data
          ..variables = experiment.variables);
  }
}

// Answers getExperiment with [lookup] when set, given the name and the
// SDK's own lookup.
class _ScriptedContext extends Context {
  _ScriptedContext(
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

  // Runs once, from the next getUnitHash.
  void Function()? onUnitHash;
  // Runs once, after the next getAssignment's super call.
  void Function(String name)? afterAssignment;

  @override
  Assignment getAssignment(String experimentName) {
    final Assignment assignment = super.getAssignment(experimentName);
    final hook = afterAssignment;
    afterAssignment = null;
    hook?.call(experimentName);
    return assignment;
  }

  @override
  Uint8List getUnitHash(String unitType, Object unitUID) {
    final hook = onUnitHash;
    onUnitHash = null;
    hook?.call();
    return super.getUnitHash(unitType, unitUID);
  }

  @override
  ExperimentVariables? getExperiment(String experimentName) {
    final script = lookup;
    return script == null
        ? super.getExperiment(experimentName)
        : script(experimentName, () => super.getExperiment(experimentName));
  }
}

// Records the SDK call depth the provider's getContextData runs at.
class _DepthProvider implements ContextDataProvider {
  _DepthProvider(this.inner);

  final ContextDataProvider inner;
  final List<int> depths = [];

  @override
  Completer<ContextData> getContextData() {
    depths.add(sdkCallDepth);
    return inner.getContextData();
  }
}

// Records the SDK call depth its overridden hooks run at.
class _DepthContext extends Context {
  _DepthContext(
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

  final int callerDepth = sdkCallDepth;
  EventType? watch;
  bool failNextRefresh = false;
  final List<int> depths = [];
  final List<int> setDataDepths = [];
  final List<int> logErrorDepths = [];

  @override
  void logError(error) {
    logErrorDepths.add(sdkCallDepth);
    super.logError(error);
  }

  @override
  void logEvent(EventType event, dynamic data) {
    if (event == watch) {
      depths.add(sdkCallDepth);
    }
    super.logEvent(event, data);
  }

  @override
  void setData(ContextData data) {
    if (failNextRefresh) {
      failNextRefresh = false;
      throw StateError('refresh failed');
    }
    setDataDepths.add(sdkCallDepth);
    super.setData(data);
  }
}

// Installs [install] during its next lookup, reads the experiment under it,
// then returns the definition it looked up before the install.
class _ReinstallingContext extends Context {
  _ReinstallingContext(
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

  ContextData? install;
  bool readNested = true;

  @override
  ExperimentVariables? getExperiment(String experimentName) {
    final ExperimentVariables? experiment = super.getExperiment(experimentName);
    final ContextData? data = install;
    if (data != null) {
      install = null;
      setData(data);
      if (readNested) {
        getTreatment(experimentName);
      }
    }
    return experiment;
  }
}

// Serves [injected] for its name as an override's own ExperimentVariables,
// and with [wrapInstalled] wraps every other definition the same way.
class _InjectingContext extends Context {
  _InjectingContext(
      Clock clock,
      ContextConfig config,
      ContextData data,
      ContextDataProvider provider,
      ContextPublisher publisher,
      ContextEventLogger logger,
      this.injected)
      : super(
            clock,
            config,
            Completer<ContextData>()..complete(data),
            provider,
            publisher,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            logger);

  Experiment? injected;
  bool wrapInstalled = false;
  // Serves a fresh copy of [injected] on every lookup.
  bool rebuild = false;

  @override
  ExperimentVariables? getExperiment(String experimentName) {
    final Experiment? held = injected;
    final Experiment? served =
        held != null && rebuild ? Experiment.fromMap(held.toMap()) : held;
    if (served != null && served.name == experimentName) {
      return ExperimentVariables()
        ..data = served
        ..variables = [
          for (final variant in served.variants)
            jsonDecode(variant.config ?? '{}') as Map<String, dynamic>
        ];
    }
    final ExperimentVariables? experiment = super.getExperiment(experimentName);
    return wrapInstalled && experiment != null
        ? (ExperimentVariables()
          ..data = experiment.data
          ..variables = experiment.variables)
        : experiment;
  }
}

// A caller index_ that installs [install] on its next lookup.
class _InstallingIndex extends MapBase<String, ExperimentVariables> {
  _InstallingIndex(this.context) : backing = context.index_;

  final Context context;
  Map<String, ExperimentVariables> backing;
  ContextData? install;

  @override
  ExperimentVariables? operator [](Object? key) {
    final ContextData? data = install;
    if (data != null) {
      install = null;
      context.setData(data);
      backing = context.index_;
      context.index_ = this;
    }
    return backing[key];
  }

  @override
  void operator []=(String key, ExperimentVariables value) =>
      backing[key] = value;
  @override
  void clear() => backing.clear();
  @override
  Iterable<String> get keys => backing.keys;
  @override
  ExperimentVariables? remove(Object? key) => backing.remove(key);
}

// Replaces the variables of every assignment it returns.
class _VariableOverridingContext extends Context {
  _VariableOverridingContext(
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

  @override
  Assignment getAssignment(String experimentName) {
    final Assignment assignment = super.getAssignment(experimentName);
    assignment.variables = {'sb.arm': 'customer'};
    return assignment;
  }
}

// Reads twice like _TwoReadContext (returning the first read, with a custom
// assignment between them; a nested read is a plain read). Runs
// [beforeSuper] in logEvent before super, and [onLookup] in the lookup
// override named [hookIn].
class _HookingContext extends Context {
  _HookingContext(
      Clock clock,
      ContextConfig config,
      ContextData data,
      ContextDataProvider provider,
      ContextPublisher publisher,
      ContextEventLogger logger,
      {this.hookIn,
      this.thenPeek,
      this.thenCall,
      this.peekAfterSuper})
      : super(
            clock,
            config,
            Completer<ContextData>()..complete(data),
            provider,
            publisher,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            logger);

  void Function(Context context, EventType type, dynamic data)? beforeSuper;
  // Runs in the getExperiment or getAssignment override named [hookIn].
  final String? hookIn;
  // After its first read, getTreatment peeks with this ('peekTreatment' or
  // 'peekVariableValue') instead of reading a second time.
  final String? thenPeek;
  // After its first read, getTreatment calls this SDK method instead.
  final String? thenCall;
  bool calling = false;
  // The method ('getAssignment' or 'getVariableAssignment') that calls
  // [afterSuper] after super, before returning; getTreatment then reads once.
  final String? peekAfterSuper;
  void Function(Context context)? afterSuper;
  void Function()? afterCall;
  void Function(Context context)? onLookup;
  bool secondRead = false;
  bool peeking = false;

  bool _reading = false;

  @override
  int getTreatment(String experimentName) {
    if (_reading || peekAfterSuper != null) {
      return super.getTreatment(experimentName);
    }
    _reading = true;
    try {
      final int first = super.getTreatment(experimentName);
      if (thenCall != null) {
        calling = true;
        try {
          switch (thenCall) {
            case 'other context':
              afterCall?.call();
              break;
            case 'getAssignment':
              getAssignment(experimentName);
              break;
            case 'getVariableAssignment':
              getVariableAssignment('sb.arm');
              break;
            case 'setOverrides':
              setOverrides({'unrelated': 0});
              break;
            case 'track':
              track('goal', null);
              break;
            case 'publish':
              track('goal', null);
              publish();
              break;
            case 'getAssignment of a cold slot':
            case 'getAssignment of a warm slot':
              getAssignment('exp_other');
              break;
            case 'checkReady (isReady)':
              checkReady(true);
              break;
            case 'logError':
              logError('x');
              break;
            case 'finalize':
              finalize().catchError((_) {});
              break;
            case 'refresh':
              refresh().catchError((_) {});
              afterCall?.call();
              break;
          }
        } finally {
          calling = false;
        }
        return first;
      }
      if (thenPeek != null) {
        peeking = true;
        try {
          if (thenPeek == 'peekTreatment') {
            peekTreatment(experimentName);
          } else {
            peekVariableValue('sb.arm', -1);
          }
        } finally {
          peeking = false;
        }
        return first;
      }
      if (hookIn == 'between') {
        onLookup?.call(this);
      }
      setCustomAssignment(experimentName, 0);
      secondRead = true;
      super.getTreatment(experimentName);
      return first;
    } finally {
      secondRead = false;
      _reading = false;
    }
  }

  @override
  Uint8List getUnitHash(String unitType, Object unitUID) {
    if (hookIn == 'getUnitHash' ||
        (hookIn == 'getAssignment of a cold slot' && calling)) {
      onLookup?.call(this);
    }
    return super.getUnitHash(unitType, unitUID);
  }

  @override
  bool experimentMatches(Experiment experiment, Assignment assignment) {
    if (hookIn == 'getAssignment of a warm slot' && calling) {
      onLookup?.call(this);
    }
    return super.experimentMatches(experiment, assignment);
  }

  @override
  bool isReady() {
    if (hookIn == 'checkReady (isReady)' && calling) {
      onLookup?.call(this);
    }
    return super.isReady();
  }

  @override
  void logEvent(EventType event, dynamic data) {
    if (hookIn == 'logError' && calling) {
      onLookup?.call(this);
    }
    beforeSuper?.call(this, event, data);
    super.logEvent(event, data);
  }

  @override
  Future<void> close() {
    if (hookIn == 'finalize' && calling) {
      onLookup?.call(this);
    }
    return super.close();
  }

  @override
  void setOverride(String experimentName, int variant) {
    if (hookIn == 'setOverrides') {
      onLookup?.call(this);
    }
    super.setOverride(experimentName, variant);
  }

  @override
  void setTimeout() {
    if (hookIn == 'track') {
      onLookup?.call(this);
    }
    super.setTimeout();
  }

  @override
  void checkReady(bool expectNotClosed) {
    if (hookIn == 'checkReady') {
      onLookup?.call(this);
    }
    super.checkReady(expectNotClosed);
  }

  bool hideExperiment = false;

  @override
  ExperimentVariables? getExperiment(String experimentName) {
    if (hideExperiment) return null;
    if (hookIn == 'getExperiment' ||
        hookIn == 'getAssignment' && calling ||
        hookIn == 'getVariableAssignment') {
      onLookup?.call(this);
    }
    // The hook may hide the experiment from this lookup on.
    return hideExperiment ? null : super.getExperiment(experimentName);
  }

  @override
  Assignment getAssignment(String experimentName) {
    if (hookIn == 'getAssignment' && !calling) {
      onLookup?.call(this);
    }
    final Assignment assignment = super.getAssignment(experimentName);
    if (peekAfterSuper == 'getAssignment') {
      afterSuper?.call(this);
    }
    return hookIn == 'Assignment.variant'
        ? _ComputingAssignment(assignment, () => onLookup?.call(this))
        : assignment;
  }

  @override
  Assignment? getVariableAssignment(String key) {
    final Assignment? assignment = super.getVariableAssignment(key);
    if (peekAfterSuper == 'getVariableAssignment') {
      afterSuper?.call(this);
    }
    return assignment;
  }

  @override
  void setData(ContextData data) {
    super.setData(data);
    if (hookIn == 'refresh' && calling) {
      onLookup?.call(this);
    }
  }
}

// Runs [onPublish] inside every publish, then delivers it.
class _CallbackPublisher implements ContextPublisher {
  _CallbackPublisher(this.onPublish);

  final void Function(Context context) onPublish;

  @override
  Completer<void> publish(Context context, PublishEvent event) {
    onPublish(context);
    return Completer<void>()..complete();
  }
}

// An Assignment whose variant getter runs [onRead] before answering.
class _ComputingAssignment extends Assignment {
  _ComputingAssignment(Assignment source, this.onRead) {
    name = source.name;
    super.variant = source.variant;
    variables = source.variables;
    exposed = source.exposed;
    assigned = source.assigned;
  }

  final void Function() onRead;

  @override
  int get variant {
    onRead();
    return super.variant;
  }
}

// A provider whose synchronous completer the test completes ([pending]).
class _SyncProvider implements ContextDataProvider {
  Completer<ContextData>? pending;

  @override
  Completer<ContextData> getContextData() =>
      pending = Completer<ContextData>.sync();
}

class _CallbackDataProvider implements ContextDataProvider {
  _CallbackDataProvider(this.read);
  final void Function() read;
  @override
  Completer<ContextData> getContextData() {
    read();
    return Completer<ContextData>()..complete(ContextData());
  }
}

class _ConstructorHookContext extends Context {
  _ConstructorHookContext(ContextConfig config, this.read)
      : super(
            MutableClock(anchor),
            config,
            Completer<ContextData>()..complete(ContextData()),
            QueuedDataProvider(),
            RecordingPublisher(),
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            null);
  final void Function() read;
  @override
  void setUnits(Map<String, String> units) {
    read();
    super.setUnits(units);
  }
}

class _UnusedHttpClient implements HTTPClient {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected HTTP call: ${invocation.memberName}');
}
