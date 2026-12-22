// A switchback exposure is published with the units its serving was read with
// (php-sdk ContextSwitchbackTest, "units added after a queued exposure").
import 'dart:async';

import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_event_logger.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/json/experiment.dart';
import 'package:absmartly_dart/src/json/publish_event.dart';
import 'package:test/test.dart';

import 'support/controlled_publisher.dart';
import 'switchback_test_support.dart';

class _NoProvider implements ContextDataProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

// user_id is linked first, so once set it would serve, under another cluster.
Experiment _linked(int id, String name) => switchback(id, name, 2, hour)
  ..switchbackClusters = {'user_id': 'user_store', unitType: clusterPath};

Experiment _unit() => asUnit(switchback(9, 'exp_unit', 2, hour));

void main() {
  late MutableClock clock;
  late ControlledPublisher publisher;
  late ExposureCapture capture;
  final failure = Exception('collector down');

  setUp(() {
    clock = MutableClock(anchor + 10);
    publisher = ControlledPublisher();
    capture = ExposureCapture();
  });

  Future<Context> create(List<Experiment> experiments,
      {Map<String, Object> units = const {unitType: uid}}) async {
    final context = Context.create(
        clock,
        ContextConfig.create()
          ..setPublishDelay(-1)
          ..setUnitValues(units),
        Completer()..complete(dataOf(experiments)),
        _NoProvider(),
        publisher,
        DefaultVariableParser(),
        AudienceMatcher(DefaultAudienceDeserializer()),
        capture);
    context.setAttributes({
      clusterPath: clusterKey,
      'user_store': 'Faro',
      'device_key': 'Porto',
    });
    await context.waitUntilReady();
    return context;
  }

  // exp_sb is exposed under store_id before user_id is set.
  Future<Context> withEarlierExposure() async {
    final context = await create([_linked(1, 'exp_sb'), _unit()]);
    expect(context.getTreatment('exp_sb'), draw(clusterKey, 0, 2));
    context.setUnit('user_id', 'u1');
    return context;
  }

  // Fails the calls in [calls] (1-based).
  void failOn(Set<int> calls) => publisher.onPublish =
      (call) => calls.contains(call) ? Future<void>.error(failure) : null;

  // [unit types, exposure names, goal count] of each batch.
  List<Object> batches([int from = 0]) => [
        for (final PublishEvent event in publisher.events.skip(from))
          [
            [for (final unit in event.units) unit.type],
            [for (final exposure in event.exposures) exposure.name],
            event.goals.length
          ]
      ];

  int events(List<EventType> log, EventType type) =>
      log.where((e) => e == type).length;

  test('a unit added after a queued exposure is not published with it',
      () async {
    final context = await withEarlierExposure();
    clock.now = anchor + hour + 10;
    context.getTreatment('exp_unit');
    context.track('goal', null);
    expect(context.getPendingCount(), 3);
    await context.publish();
    expect(context.getPendingCount(), 0);
    expect(batches(), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'user_id'],
        ['exp_unit'],
        1
      ],
    ]);
    expect(publisher.events.first.units.single.uid, uidHash);
    expect(publisher.events.first.exposures.single.exposedAt, anchor + 10);
    expect(publisher.events.first.attributes.map((a) => a.name),
        [clusterPath, 'user_store', 'device_key']);
  });

  test('a unit added before a retry is not published with the exposure',
      () async {
    final context = await create([_linked(1, 'exp_sb')]);
    context.getTreatment('exp_sb');
    context.track('goal', null);
    failOn({1, 2});
    await expectLater(context.publish(), throwsA(failure));
    expect(context.getPendingCount(), 2);
    context.setUnit('user_id', 'u1');
    await expectLater(context.publish(), throwsA(failure));
    expect(context.getPendingCount(), 2);
    await context.publish();
    expect(context.getPendingCount(), 0);
    expect(batches(2), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'user_id'],
        [],
        1
      ],
    ]);
  });

  test('exposures with the same units share one unchanged batch', () async {
    final context = await create([_linked(1, 'exp_sb'), _unit()]);
    context.getTreatment('exp_sb');
    context.getTreatment('exp_unit');
    context.setUnit(unitType, uid);
    context.track('goal', null);
    await context.publish();
    expect(
        serialize(publisher.events.single),
        '{"hashed":true,"units":[{"type":"store_id","uid":"$uidHash"}],'
        '"publishedAt":${anchor + 10},"exposures":['
        '{"id":1,"name":"exp_sb","unit":"store_id",'
        '"variant":${draw(clusterKey, 0, 2)},"exposedAt":${anchor + 10},'
        '"assigned":true,"eligible":true,"overridden":false,"fullOn":false,'
        '"custom":false,"audienceMismatch":false,"ruleOverride":false},'
        '{"id":9,"name":"exp_unit","unit":"store_id",'
        '"variant":${context.peekTreatment('exp_unit')},'
        '"exposedAt":${anchor + 10},'
        '"assigned":true,"eligible":true,"overridden":false,"fullOn":false,'
        '"custom":false,"audienceMismatch":false,"ruleOverride":false}],'
        '"goals":[{"name":"goal","achievedAt":${anchor + 10},'
        '"properties":null}],"attributes":['
        '{"name":"store_key","value":"store-42","setAt":${anchor + 10}},'
        '{"name":"user_store","value":"Faro","setAt":${anchor + 10}},'
        '{"name":"device_key","value":"Porto","setAt":${anchor + 10}}]}');
  });

  test('a failed earlier batch holds back the rest', () async {
    final context = await withEarlierExposure();
    context.getTreatment('exp_unit');
    context.track('goal', null);
    failOn({1});
    await expectLater(context.publish(), throwsA(failure));
    expect(publisher.events, hasLength(1));
    expect(context.getPendingCount(), 3);
    await context.publish();
    expect(batches(1), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'user_id'],
        ['exp_unit'],
        1
      ],
    ]);
  });

  test('a delivered earlier batch is not resent when the later one fails',
      () async {
    final context = await withEarlierExposure();
    context.track('goal', null);
    failOn({2});
    await expectLater(context.publish(), throwsA(failure));
    expect(context.getPendingCount(), 1);
    await context.publish();
    expect(batches(2), [
      [
        [unitType, 'user_id'],
        [],
        1
      ]
    ]);
  });

  test('each earlier set of units gets its own batch, in queue order',
      () async {
    final context =
        await create([_linked(1, 'exp_sb'), switchback(2, 'exp_b', 2, hour)]);
    final log = <EventType>[];
    capture.onEvent = (_, type, __) => log.add(type);
    context.getTreatment('exp_sb');
    context.setUnit('user_id', 'u1');
    context.getTreatment('exp_b');
    context.setUnit('device_id', 'd1');
    await context.publish();
    expect(batches(), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'user_id'],
        ['exp_b'],
        0
      ],
    ]);
    expect(events(log, EventType.publish), 2);
  });

  test('a slot resolved again from its cached serving keeps its units',
      () async {
    final context = await create([_linked(1, 'exp_sb')]);
    context.peekTreatment('exp_sb');
    context.setUnit('user_id', 'u1');
    context.setCustomAssignment('exp_sb', 1);
    context.getTreatment('exp_sb');
    await context.publish();
    expect(batches(), [
      [
        [unitType],
        ['exp_sb'],
        0
      ]
    ]);
  });

  test('a unit added between the read and a late exposure keeps its instant',
      () async {
    final context = await create([_linked(1, 'exp_sb')]);
    context.peekTreatment('exp_sb');
    context.setUnit('user_id', 'u1');
    clock.now = anchor + 500;
    context.getTreatment('exp_sb');
    await context.publish();
    expect(publisher.events.single.exposures.single.exposedAt, anchor + 500);
  });

  test('a numeric unit set later keeps the exposure in its own batch',
      () async {
    final context = await create([_linked(1, 'exp_sb')], units: {unitType: 42});
    context.getTreatment('exp_sb');
    context.setUnit('user_id', 7);
    context.track('goal', null);
    await context.publish();
    expect(publisher.events, hasLength(2));
    expect(publisher.events.first.units.single.uid,
        publisher.events.last.units.first.uid);
  });

  test('an override without a linked unit is published with the later units',
      () async {
    final device = switchback(2, 'exp_dev', 2, hour)
      ..switchbackClusters = {'device_id': 'device_key'};
    final context = await create([switchback(1, 'exp_sb', 2, hour), device]);
    context.setOverride('exp_dev', 1);
    context.getTreatment('exp_dev');
    context.setUnit('other_id', 'o1');
    context.getTreatment('exp_sb');
    context.setUnit('device_id', 'd1');
    await context.publish();
    expect(batches(), [
      [
        [unitType, 'other_id'],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'other_id', 'device_id'],
        ['exp_dev'],
        0
      ],
    ]);
  });

  test('a nested publish does not resend the earlier batch in flight',
      () async {
    final context = await withEarlierExposure();
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('goal', null);
        context.publish();
        context.publish();
      }
      return null;
    };
    await context.publish();
    expect(context.getPendingCount(), 0);
    expect(batches(), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'user_id'],
        [],
        1
      ],
    ]);
  });

  test('an earlier batch that fails after a nested publish is retried',
      () async {
    final context = await withEarlierExposure();
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('goal', null);
        context.publish();
        return Future<void>.error(failure);
      }
      return null;
    };
    await expectLater(context.publish(), throwsA(failure));
    expect(context.getPendingCount(), 1);
    await context.publish();
    expect(batches().last, [
      [unitType],
      ['exp_sb'],
      0
    ]);
    expect(publisher.events, hasLength(3));
  });

  test('an exposure a publish logger queues keeps the units it was served with',
      () async {
    final context = await create([_linked(1, 'exp_sb'), _linked(2, 'exp_b')]);
    context.getTreatment('exp_sb');
    context.peekTreatment('exp_b');
    context.setUnit('user_id', 'u1');
    capture.onEvent = (context, type, _) {
      if (type == EventType.publish) context.getTreatment('exp_b');
    };
    await context.publish();
    expect(context.getPendingCount(), 1);
    capture.onEvent = null;
    await context.publish();
    expect(context.getPendingCount(), 0);
    expect(batches(), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType],
        ['exp_b'],
        0
      ],
    ]);
  });

  test('a goal a publish logger tracks and publishes is sent once', () async {
    final context = await withEarlierExposure();
    var first = true;
    capture.onEvent = (context, type, _) {
      if (type == EventType.publish && first) {
        first = false;
        context.track('goal', null);
        context.publish();
      }
    };
    await context.publish();
    await pumpEventQueue();
    expect(context.getPendingCount(), 0);
    expect(batches(), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'user_id'],
        [],
        1
      ],
    ]);
  });

  test('a throwing publish logger does not keep delivered events', () async {
    final context = await withEarlierExposure();
    capture.onEvent = (_, type, __) {
      if (type == EventType.publish) throw StateError('logger down');
    };
    context.track('goal', null);
    await context.publish();
    expect(context.getPendingCount(), 0);
    expect(publisher.events, hasLength(2));
  });

  test('close sends the earlier batch first and closes once', () async {
    final context = await withEarlierExposure();
    final log = <EventType>[];
    capture.onEvent = (_, type, __) => log.add(type);
    context.track('goal', null);
    await context.close();
    expect(context.isClosed(), isTrue);
    expect(publisher.sent, [
      ['exp_sb'],
      ['goal']
    ]);
    expect(
        log.skip(1), [EventType.publish, EventType.publish, EventType.close]);
  });

  test('close fails with an earlier batch and can be retried', () async {
    final context = await withEarlierExposure();
    context.track('goal', null);
    failOn({1});
    await expectLater(context.close(), throwsA(failure));
    expect(context.isClosed(), isFalse);
    expect(context.getPendingCount(), 2);
    await context.close();
    expect(context.isClosed(), isTrue);
    expect(batches(1), [
      [
        [unitType],
        ['exp_sb'],
        0
      ],
      [
        [unitType, 'user_id'],
        [],
        1
      ],
    ]);
  });

  test('a close the publisher starts during an earlier batch finishes once',
      () async {
    final context = await withEarlierExposure();
    final log = <EventType>[];
    capture.onEvent = (_, type, __) => log.add(type);
    context.track('goal', null);
    publisher.onPublish = (call) {
      if (call == 1) {
        context.close();
        expect(context.isClosed(), isFalse);
      }
      return null;
    };
    await context.close();
    await pumpEventQueue();
    expect(context.isClosed(), isTrue);
    expect(context.getPendingCount(), 0);
    expect(publisher.events, hasLength(2));
    expect(events(log, EventType.close), 1);
  });

  test('a publish covers its queue however often callbacks add units',
      () async {
    final context = await create([switchback(1, 'exp_sb', 2, hour)]);
    context.getTreatment('exp_sb');
    context.setUnit('extra0', 'u0');
    context.track('goal', null);
    publisher.onPublish = (call) {
      context.setOverride('exp_sb', call % 2);
      context.getTreatment('exp_sb');
      context.setUnit('extra$call', 'u$call');
      return null;
    };
    await context.publish();
    expect(publisher.sent, [
      ['exp_sb'],
      ['goal']
    ]);
    // What the callbacks queued waits for the next publish.
    expect(context.getPendingCount(), 2);
    publisher.onPublish = null;
    await context.close();
    expect(context.isClosed(), isTrue);
    expect(publisher.sent.last, ['exp_sb', 'exp_sb']);
  });

  for (final nested in ['publish', 'close']) {
    for (final fails in [true, false]) {
      test(
          'a nested $nested leaves the later batches to the outer publish '
          '(earlier one ${fails ? 'fails' : 'succeeds'})', () async {
        final context = await create(
            [_linked(1, 'exp_a'), switchback(2, 'exp_b', 2, hour)]);
        context.getTreatment('exp_a');
        context.setUnit('user_id', 'u1');
        context.getTreatment('exp_b');
        context.setUnit('device_id', 'd1');
        context.track('goal', null);
        int? pending;
        publisher.onPublish = (call) {
          if (call == 1) {
            pending = context.getPendingCount();
            unawaited(
                nested == 'publish' ? context.publish() : context.close());
            return fails ? Future<void>.error(failure) : null;
          }
          return null;
        };
        final outer = context.publish();
        if (fails) {
          await expectLater(outer, throwsA(failure));
        } else {
          await outer;
        }
        expect(pending, 2);
        if (fails && nested == 'publish') {
          expect(publisher.sent, [
            ['exp_a']
          ]);
          expect(context.getPendingCount(), 3);
          await context.publish();
        }
        await pumpEventQueue();
        expect(publisher.sent.skip(fails ? 1 : 0), [
          ['exp_a'],
          ['exp_b'],
          ['goal']
        ]);
        expect(context.getPendingCount(), 0);
        expect(context.isClosed(), nested == 'close');
      });
    }
  }

  test('a nested batch that fails in an earlier batch is not resent', () async {
    final context = await withEarlierExposure();
    context.track('g0', null);
    Object? nested;
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('g1', null);
        context.track('g2', null);
        // Awaited by the publisher, so its delivery ends after it.
        return context.publish().then((_) {}, onError: (Object e) {
          nested = e;
        });
      }
      return call == 2 ? Future<void>.error(failure) : null;
    };
    await expectLater(context.publish(), throwsA(failure));
    expect(nested, failure);
    expect(publisher.sent, [
      ['exp_sb'],
      ['g1', 'g2'],
      ['g0']
    ]);
    expect(context.getPendingCount(), 2);
    await context.publish();
    expect(publisher.sent.last, ['g1', 'g2']);
    expect(context.getPendingCount(), 0);
  });

  test('a publish waits for one made in a later batch of a nested publish',
      () async {
    final context = await create([_linked(1, 'exp_a')]);
    context.peekTreatment('exp_a');
    context.setUnit('user_id', 'u1');
    context.track('g0', null);
    publisher.onPublish = (call) {
      if (call == 1) {
        context.getTreatment('exp_a');
        context.track('g1', null);
        unawaited(context.publish());
      } else if (call == 3) {
        context.track('g2', null);
        unawaited(context.publish().catchError((_) {}));
      }
      // The outer batch is delivered well before the nested publish's first.
      return call == 2 || call == 4
          ? Future<void>.delayed(const Duration(milliseconds: 5))
              .then((_) => call == 4 ? throw failure : null)
          : null;
    };
    await expectLater(context.publish(), throwsA(failure));
    expect(publisher.sent, [
      ['g0'],
      ['exp_a'],
      ['g1'],
      ['g2']
    ]);
    expect(context.getPendingCount(), 1);
  });
}
