import 'holdout_compat_test.dart' show LenientExperiment, NullPublisher;
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'dart:async';
// Switchback model fields: deserialization (java-sdk
// DefaultContextDataDeserializerTest and ExperimentSwitchbackFieldsTest),
// forward compatibility, customer `implements` compatibility and the publish
// bytes of payloads without switchbacks.
import 'dart:convert';
import 'dart:isolate';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/internal/context_counters.dart';
import 'package:test/test.dart';

import 'legacy_models.dart';
import 'publish_probe.dart';
import 'test_utils.dart';

Experiment switchbackExperiment() => Experiment.fromMap(experimentMap())
  ..randomizationType = 'switchback'
  ..switchbackClusters = {'store_id': 'store/key', 'device_id': 'geo/city'}
  ..switchbackClusterValues = ['porto', 'lisbon']
  ..switchbackStartAt = 1767225600000
  ..switchbackPeriodMs = 3600000
  ..switchbackCarryoverDurationMs = 900000
  ..switchbackBurnInDurationMs = 600000
  ..switchbackBurnOutDurationMs = 0
  ..switchbackDesignType = 'balanced_block'
  ..switchbackEstimand = 'global_average_treatment_effect';

void main() {
  test('deserializeSwitchback', () async {
    final bytes = await getResourceBytes('switchback_context.json');
    final data =
        DefaultContextDataDeserializer().deserialize(bytes, 0, bytes.length)!;

    final sb = data.experiments[0];
    expect(sb.name, 'exp_test_switchback');
    expect(sb.randomizationType, 'switchback');
    expect(sb.switchbackClusters,
        {'store_id': 'store/key', 'device_id': 'geo/city'});
    // The declared order (unit_type_id ascending) survives deserialization;
    // it is not sorted.
    expect(sb.switchbackClusters!.keys, ['store_id', 'device_id']);
    expect(sb.switchbackClusterValues, ['porto', 'lisbon']);
    expect(sb.switchbackStartAt, 1767225600000);
    expect(sb.switchbackPeriodMs, 3600000);
    expect(sb.switchbackCarryoverDurationMs, 900000);
    expect(sb.switchbackBurnInDurationMs, 600000);
    expect(sb.switchbackBurnOutDurationMs, 0);
    expect(sb.switchbackDesignType, 'balanced_block');
    expect(sb.switchbackEstimand, 'global_average_treatment_effect');
    // Phase 1E fields and unknown fields are ignored.
    expect(
        sb.toMap().keys,
        isNot(anyOf(contains('switchbackClusterCount'),
            contains('switchbackFutureField'))));

    final unit = data.experiments[1];
    expect(unit.randomizationType, 'unit');
    expect(unit.switchbackClusters, isNull);
    expect(unit.switchbackStartAt, isNull);

    final again = ContextData.fromMap(jsonDecode(jsonEncode(data.toMap())));
    expect(again, data);
    expect(again.experiments[0].switchbackClusters!.keys,
        ['store_id', 'device_id']);
  });

  test('deserializeWithoutSwitchbackFieldsLeavesThemNull', () async {
    final bytes = await getResourceBytes('context.json');
    final data =
        DefaultContextDataDeserializer().deserialize(bytes, 0, bytes.length)!;
    for (final e in data.experiments) {
      expect(e.randomizationType, isNull);
      expect(e.switchbackClusters, isNull);
      expect(e.switchbackClusterValues, isNull);
      expect(e.switchbackStartAt, isNull);
      expect(e.switchbackPeriodMs, isNull);
      expect(e.switchbackCarryoverDurationMs, isNull);
      expect(e.switchbackBurnInDurationMs, isNull);
      expect(e.switchbackBurnOutDurationMs, isNull);
      expect(e.switchbackDesignType, isNull);
      expect(e.switchbackEstimand, isNull);
      expect(e.toMap().keys.where((k) => k.startsWith('switchback')), isEmpty);
      expect(e.toMap().containsKey('randomizationType'), isFalse);
    }
  });

  // A switchback field of the wrong type reads as absent and never fails the
  // context; an integral double is a whole number of milliseconds.
  // An experiment without switchback fields keeps the hash it had before
  // they existed.
  test('switchback fields survive an isolate copy of the context data',
      () async {
    final json = jsonDecode(
            utf8.decode(await getResourceBytes('switchback_context.json')))
        as Map<String, dynamic>;
    // Isolate.spawn rather than Isolate.run, which needs Dart 2.19.
    final port = ReceivePort();
    try {
      await Isolate.spawn(
          (SendPort reply) => reply.send(ContextData.fromMap(json)),
          port.sendPort);
      final copied = await port.first as ContextData;
      expect(copied.experiments.first.switchbackClusters!.keys,
          ['store_id', 'device_id']);
      expect(copied.experiments.first.switchbackPeriodMs, 3600000);
    } finally {
      port.close();
    }
  });

  // Unit experiments carrying every switchback field, unknown future fields
  // and Phase 1E fields publish the same bytes as the released probe, and
  // the switchback path is never taken.
  group('publish bytes without switchbacks are unchanged', () {
    for (final fixture in const [
      'context',
      'audience_context',
      'audience_strict_context',
      'custom_fields_context',
    ]) {
      test(fixture, () async {
        final golden = publishGolden(fixture);
        final payload = await getResourceBytes('$fixture.json');

        ContextCounters.reset();
        expect(await publishProbe(payload), golden);
        expect(ContextCounters.switchbackPeriodLookups, 0);

        for (final type in ['unit', null, 'future_type']) {
          final json = jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
          json['switchbackFutureRoot'] = {'a': 1};
          for (final experiment in json['experiments'] as List) {
            experiment
              ..['randomizationType'] = type
              ..['switchbackClusters'] = {'session_id': 'city'}
              ..['switchbackClusterValues'] = []
              ..['switchbackStartAt'] = 0
              ..['switchbackPeriodMs'] = 3600000
              ..['switchbackClusterCount'] = 50
              ..['switchbackClusterAttribute'] = 'city'
              ..['switchbackFutureField'] = {
                'nested': [1, 2, 3]
              };
          }
          ContextCounters.reset();
          expect(await publishProbe(utf8.encode(jsonEncode(json))), golden,
              reason: '$type');
          expect(ContextCounters.switchbackPeriodLookups, 0);
          expect(ContextCounters.switchbackServingResolutions, 0);
        }
      });
    }
  });

  // A cached read of a unit experiment takes the pre-switchback cache-hit
  // check and never the switchback-aware path.
  test('cached unit reads never take the slow assignment path', () async {
    for (final fixture in const ['context', 'audience_context']) {
      final bytes = await getResourceBytes('$fixture.json');
      final data =
          DefaultContextDataDeserializer().deserialize(bytes, 0, bytes.length)!;
      final context = Context.create(
          Clock.fixed(1620000000000),
          ContextConfig.create()
            ..setUnit('session_id', 'e791e240fcd3df7d238cfc285f475e8152fcc0ec')
            ..setPublishDelay(-1),
          Completer<ContextData>()..complete(data),
          NoDataProvider(),
          NullPublisher(),
          DefaultVariableParser(),
          AudienceMatcher(DefaultAudienceDeserializer()),
          null);
      await context.waitUntilReady();
      for (final name in context.getExperiments()) {
        context.getTreatment(name);
      }
      for (final key in context.getVariableKeys().keys) {
        context.getVariableValue(key, null);
      }
      ContextCounters.reset();
      for (int i = 0; i < 5; ++i) {
        for (final name in context.getExperiments()) {
          context.getTreatment(name);
          context.peekTreatment(name);
        }
        for (final key in context.getVariableKeys().keys) {
          context.getVariableValue(key, null);
          context.peekVariableValue(key, null);
        }
      }
      expect(ContextCounters.slowAssignmentLookups, 0, reason: fixture);
    }
  });

  // A customer model whose noSuchMethod returns normally instead of throwing.
  test('switchback fields of a lenient customer implementation are kept', () {
    final experiment = LenientExperiment();
    experiment
      ..randomizationType = 'switchback'
      ..switchbackClusters = {'user_id': 'city'}
      ..switchbackClusterValues = ['a']
      ..switchbackStartAt = 1
      ..switchbackPeriodMs = 2
      ..switchbackCarryoverDurationMs = 3
      ..switchbackBurnInDurationMs = 4
      ..switchbackBurnOutDurationMs = 5
      ..switchbackDesignType = 'balanced_block'
      ..switchbackEstimand = 'ate';
    expect(experiment.randomizationType, 'switchback');
    expect(experiment.switchbackClusters, {'user_id': 'city'});
    expect(experiment.switchbackClusterValues, ['a']);
    expect(experiment.switchbackStartAt, 1);
    expect(experiment.switchbackPeriodMs, 2);
    expect(experiment.switchbackCarryoverDurationMs, 3);
    expect(experiment.switchbackBurnInDurationMs, 4);
    expect(experiment.switchbackBurnOutDurationMs, 5);
    expect(experiment.switchbackDesignType, 'balanced_block');
    expect(experiment.switchbackEstimand, 'ate');
  });
}
