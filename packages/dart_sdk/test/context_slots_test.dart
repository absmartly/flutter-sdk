// Slots across refreshes, late units, failed publishes, and reads made while
// another read or publish runs.
import 'dart:async';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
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

  test("a refresh that changes only a switchback's variables serves them",
      () async {
    final context = await create([sb(2, hour)..fullOnVariant = 1]);
    expect(context.getVariableValue('sb.arm', 'none'), 1);
    await refresh(context, [
      sb(2, hour)
        ..fullOnVariant = 1
        ..variants = [
          ExperimentVariant(name: 'A', config: null),
          ExperimentVariant(name: 'B', config: '{"sb.arm":"new"}')
        ]
    ]);
    expect(context.getVariableValue('sb.arm', 'none'), 'new');
    expect(ids(), [1]);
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

  test('a unit experiment removed and restored between reads is exposed again',
      () async {
    final context = await create([asUnit(sb(2, hour))]);
    context.getTreatment('exp_sb');
    await refresh(context, []);
    await refresh(context, [asUnit(sb(2, hour))]);
    context.getTreatment('exp_sb');
    expect(ids(), [1, 1]);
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
      ['exp_b'],
      ['exp_late']
    ]);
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
    final context = await create([linked(1, 'exp_a'), linked(2, 'exp_b')]);
    context.peekTreatment('exp_a');
    context.peekTreatment('exp_b');
    context.setUnit('user_id', 'u1');
    context.track('g0', null);
    final failure = Exception('down');
    publisher.onPublish = (call) {
      // 1: the outer batch, 2: its nested goal, 3: the follow-up, 4 and 5: the
      // nested publish's earlier and main batches.
      if (call == 1 || call == 2) {
        context.track('g$call', null);
        if (call == 1) context.publish().catchError((_) {});
      } else if (call == 3) {
        context.getTreatment('exp_a');
        context.track('g3', null);
        context.publish().catchError((_) {});
      } else if (call == 5) {
        return Future<void>.error(failure);
      }
      return null;
    };
    await expectLater(context.publish(), throwsA(failure));
    expect(publisher.sent, [
      ['g0'],
      ['g1'],
      ['g2'],
      ['exp_a'],
      ['g3']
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
}
