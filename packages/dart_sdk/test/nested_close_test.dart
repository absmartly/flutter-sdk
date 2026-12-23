import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

import 'support/controlled_publisher.dart';

class _CloseLog implements ContextEventLogger {
  int closes = 0;
  void Function()? onError;

  @override
  void handleEvent(Context context, EventType type, dynamic data) {
    if (type == EventType.close) {
      closes++;
    } else if (type == EventType.error) {
      onError?.call();
    }
  }
}

// Returns the completer the test gives it, so a test can settle one inside
// another call.
class _SyncPublisher implements ContextPublisher {
  final List<List<String>> sent = [];
  late Completer<void> Function(int call) onPublish;

  @override
  Completer<void> publish(Context context, PublishEvent event) {
    sent.add([
      for (final exposure in event.exposures) exposure.name,
      for (final goal in event.goals) goal.name
    ]);
    return onPublish(sent.length);
  }
}

class _NoHttpClient implements HTTPClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

late _CloseLog _log;

Future<Context> _create(ContextPublisher publisher) async {
  _log = _CloseLog();
  final sdk = ABSmartly(ABSmartlyConfig.create()
      .setClient(Client.create(
          ClientConfig.create()
              .setEndpoint('http://localhost')
              .setAPIKey('key')
              .setApplication('app')
              .setEnvironment('env'),
          httpClient: _NoHttpClient()))
      .setContextPublisher(publisher)
      .setContextEventLogger(_log));
  final Context created = sdk.createContextWith(
      ContextConfig.create()
        ..setUnit('session_id', 'u')
        ..setPublishDelay(-1)
        ..setRefreshInterval(0),
      ContextData.fromMap({
        'experiments': [
          {
            'id': 1,
            'name': 'exp',
            'unitType': 'session_id',
            'iteration': 1,
            'seedHi': 0,
            'seedLo': 0,
            'split': [0.5, 0.5],
            'trafficSeedHi': 0,
            'trafficSeedLo': 0,
            'trafficSplit': [0.0, 1.0],
            'fullOnVariant': 0,
            'applications': [],
            'variants': [
              {'name': 'A', 'config': null},
              {'name': 'B', 'config': null},
            ],
          },
          {
            'id': 2,
            'name': 'sb1',
            'unitType': 'session_id',
            'iteration': 1,
            'seedHi': 0,
            'seedLo': 0,
            'split': [0.5, 0.5],
            'trafficSeedHi': 0,
            'trafficSeedLo': 0,
            'trafficSplit': [0.0, 1.0],
            'fullOnVariant': 0,
            'applications': [],
            'variants': [
              {'name': 'A', 'config': null},
              {'name': 'B', 'config': null},
            ],
            'randomizationType': 'switchback',
            'switchbackClusters': {'session_id': 'city'},
            'switchbackStartAt': 1577836800000,
            'switchbackPeriodMs': 3600000,
            'switchbackDesignType': 'random',
          }
        ]
      }));
  await created.waitUntilReady();
  return created;
}

// Uses only the public API; runs on the VM and under dart2js.
void main() {
  late Context context;

  Future<ControlledPublisher> start(void Function() onFirst,
      {int held = 2, bool failAfterHeld = false}) async {
    final publisher =
        ControlledPublisher(held: held, failAfterHeld: failAfterHeld);
    publisher.onPublish = (call) {
      if (call == 1) {
        onFirst();
      }
      return null;
    };
    context = await _create(publisher);
    context.track('first', null);
    return publisher;
  }

  void publishSecond() {
    context.getTreatment('exp');
    context.track('second', null);
    context.publish().catchError((_) {});
  }

  // [barrier] must stay pending while [held] is outstanding, then retry its
  // failed batch and leave nothing queued.
  Future<void> expectWaitsAndRetries(Future<void> barrier, Completer<void> held,
      List<List<String>> expectedSent, ControlledPublisher publisher) async {
    var settled = false;
    final waiting = barrier.whenComplete(() => settled = true);
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    held.completeError(Exception('delivery failed'));
    await waiting.timeout(const Duration(seconds: 2));
    expect(context.getPendingCount(), 0);
    expect(publisher.sent, expectedSent);
  }

  for (final barrier in ['publish', 'close']) {
    test(
        'an app-side $barrier waits for a nested batch and retries its failure',
        () async {
      final publisher = await start(publishSecond);
      // The app's barrier is called while the publisher's own nested batch is
      // still out, after the batch that sent it was delivered.
      context.publish().catchError((_) {});
      publisher.deliveries[0].complete();
      await Future<void>.delayed(Duration.zero);

      await expectWaitsAndRetries(
          barrier == 'publish' ? context.publish() : context.close(),
          publisher.deliveries[1],
          [
            ['first'],
            ['exp', 'second'],
            ['exp', 'second'],
          ],
          publisher);
      expect(context.isClosed(), barrier == 'close');
    });
  }

  // A batch that fails is not sent again by the same call, as in the Java and
  // JavaScript SDKs: the call fails, and the next one sends it.
  for (final order in ['after', 'before']) {
    test(
        'an app-side publish fails with a nested batch that fails $order its '
        'own is delivered', () async {
      final publisher = await start(publishSecond);
      var settled = false;
      Object? error;
      final publishing = context.publish().then((_) {}, onError: (Object e) {
        error = e;
      }).whenComplete(() => settled = true);
      final failure = Exception('nested failed');
      if (order == 'before') {
        publisher.deliveries[1].completeError(failure);
        await Future<void>.delayed(Duration.zero);
        publisher.deliveries[0].complete();
      } else {
        publisher.deliveries[0].complete();
        await Future<void>.delayed(Duration.zero);
        expect(settled, isFalse);
        publisher.deliveries[1].completeError(failure);
      }
      await publishing.timeout(const Duration(seconds: 2));

      expect(error, same(failure));
      expect(context.getPendingCount(), 2);
      expect(publisher.sent, [
        ['first'],
        ['exp', 'second'],
      ]);

      await context.publish();
      expect(context.getPendingCount(), 0);
      expect(publisher.sent.last, ['exp', 'second']);
      expect(publisher.sent, hasLength(3));
    });
  }

  test('an app-side publish waits for a publish nested in a nested one',
      () async {
    final publisher = await start(() {}, held: 3);
    publisher.onPublish = (call) {
      if (call < 3) {
        context.track('nested_$call', null);
        context.publish().catchError((_) {});
      }
      return null;
    };
    final failure = Exception('innermost failed');
    final publishing = expectLater(context.publish(), throwsA(same(failure)));
    publisher.deliveries[0].complete();
    publisher.deliveries[1].complete();
    await Future<void>.delayed(Duration.zero);
    publisher.deliveries[2].completeError(failure);
    await publishing;
    expect(context.getPendingCount(), 1);
  });

  test('an app-side publish that fails waits for its nested batches first',
      () async {
    final publisher = await start(publishSecond);
    var settled = false;
    final failure = Exception('own batch failed');
    final publishing = expectLater(
        context.publish().whenComplete(() => settled = true),
        throwsA(same(failure)));
    publisher.deliveries[0].completeError(failure);
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    publisher.deliveries[1].complete();
    await publishing;
    expect(context.getPendingCount(), 1);
  });

  test('a nested close sends once; its closing sends what was put back',
      () async {
    final publisher = await start(() {}, held: 4);
    var settled = false;
    Object? error;
    publisher.onPublish = (call) {
      if (call == 1) {
        // Fails before the close, which leaves it to the closing it started.
        context.track('x', null);
        context.publish().catchError((_) {});
        context.track('second', null);
        context.close();
      }
      return call == 1
          ? Future<void>.value()
          : call == 2
              ? Future<void>.error(Exception('x failed'))
              : null;
    };
    final publishing = context.publish().then((_) {}, onError: (Object e) {
      error = e;
    }).whenComplete(() => settled = true);
    await pumpEventQueue();
    expect(settled, isFalse);
    publisher.deliveries[2].complete();
    await publishing.timeout(const Duration(seconds: 2));
    await pumpEventQueue();
    expect('$error', 'Exception: x failed');
    expect(publisher.sent, [
      ['first'],
      ['x'],
      ['second'],
      ['x'],
    ]);
    expect(context.isClosing(), isTrue);
    publisher.deliveries[3].complete();
    await pumpEventQueue();
    expect(context.isClosed(), isTrue);
    expect(context.getPendingCount(), 0);
  });

  for (final outer in ['publish', 'close']) {
    test(
        'a publisher that closes and throws is not called without end ($outer)',
        () async {
      final publisher = await start(() {});
      publisher.onPublish = (call) {
        if (call > 20) {
          return null;
        }
        context.close();
        throw Exception('offline');
      };
      await expectLater(
          outer == 'publish' ? context.publish() : context.close(),
          throwsException);
      await pumpEventQueue();
      expect(publisher.sent.length, outer == 'publish' ? 2 : 1);
      expect(context.isClosing(), isFalse);
      expect(context.isClosed(), isFalse);
      expect(context.getPendingCount(), 1);
    });
  }

  test('a failing close that an app joined waits for every batch still out',
      () async {
    final publisher = await start(() {
      context.track('n', null);
      context.publish().catchError((_) {});
      context.track('second', null);
      context.close();
    }, held: 3);
    context.publish().catchError((_) {});
    var settled = false;
    Object? error;
    final closing = context.close().then((_) {}, onError: (Object e) {
      error = e;
    }).whenComplete(() => settled = true);
    publisher.deliveries[2].completeError(Exception('second failed'));
    await pumpEventQueue();
    expect(settled, isFalse);
    publisher.deliveries[0].complete();
    await pumpEventQueue();
    expect(settled, isFalse);
    publisher.deliveries[1].complete();
    await closing.timeout(const Duration(seconds: 2));
    expect('$error', 'Exception: second failed');
    expect(context.isClosing(), isFalse);
    expect(context.getPendingCount(), 1);
  });

  test('a nested close made while the first one is sending does not deadlock',
      () async {
    final publisher = ControlledPublisher();
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('second', null);
      }
      return call <= 2 ? context.close() : null;
    };
    context = await _create(publisher);
    context.track('first', null);
    await context.publish().timeout(const Duration(seconds: 2));
    await pumpEventQueue();
    expect(context.isClosed(), isTrue);
    expect(publisher.sent, [
      ['first'],
      ['second'],
    ]);
  });

  for (final failures in [1, 1000]) {
    test(
        'an error logger that closes does not send the close again ($failures)',
        () async {
      final publisher = await start(() {});
      final unhandled = <Object>[];
      Object? error;
      publisher.onPublish = (call) {
        if (call == 1) {
          context.track('second', null);
          context.close();
        } else if (call <= 1 + failures) {
          throw Exception('offline');
        }
        return Future<void>.value();
      };
      _log.onError = () => context.close();
      await runZonedGuarded(
          () => context.publish().then((_) {}, onError: (Object e) {
                error = e;
              }),
          (e, _) => unhandled.add(e));
      expect('$error', 'Exception: offline');
      expect(publisher.sent, [
        ['first'],
        ['second'],
      ]);
      await pumpEventQueue();
      expect(unhandled, isEmpty);
      expect(context.isClosing(), isFalse);
      publisher.onPublish = null;
      await context.close().timeout(const Duration(seconds: 2));
      expect(context.isClosed(), isTrue);
      expect(context.getPendingCount(), 0);
    });
  }

  test('a close made below the first one, in another flush, does not deadlock',
      () async {
    final older = Completer<void>.sync();
    final fifth = Completer<void>();
    final publisher = _SyncPublisher();
    publisher.onPublish = (call) {
      switch (call) {
        case 1:
          context.getTreatment('sb1');
          context.setUnit('b', '1');
          context.track('goal', null);
          context.publish().catchError((_) {});
          context.track('n', null);
          context.close();
          break;
        case 2:
          return older;
        case 3:
          // The close's batch delivers the older one, whose flush then sends
          // its goal here.
          older.complete();
          return fifth;
        case 4:
          context.close().then((_) => fifth.complete());
          return fifth;
      }
      return Completer<void>()..complete();
    };
    context = await _create(publisher);
    context.setAttribute('city', 'rome');
    context.track('first', null);
    await context.publish().timeout(const Duration(seconds: 2));
    await pumpEventQueue();
    expect(publisher.sent, [
      ['first'],
      ['sb1'],
      ['n'],
      ['goal'],
    ]);
    expect(context.isClosed(), isTrue);
  });

  test('an ignored nested close that fails during an app close is handled',
      () async {
    final unhandled = <Object>[];
    final deliveries = <Completer<void>>[];
    final publisher = _SyncPublisher();
    publisher.onPublish = (call) {
      final delivery = Completer<void>();
      deliveries.add(delivery);
      if (call == 1) {
        context.track('x', null);
        context.publish().catchError((_) {});
      } else if (call == 3) {
        // 'x' failed since the app called close(), so this sends it.
        context.close();
      }
      return delivery;
    };
    context = await _create(publisher);
    context.setAttribute('city', 'rome');
    context.getTreatment('sb1');
    context.setUnit('b', '1');
    context.track('goal', null);
    await runZonedGuarded(() async {
      context.publish().catchError((_) {});
      final closing = context.close();
      deliveries[1].completeError(Exception('x failed'));
      await pumpEventQueue();
      deliveries[0].complete();
      await pumpEventQueue();
      deliveries[3].completeError(Exception('x failed again'));
      deliveries[2].complete();
      await pumpEventQueue();
      deliveries[4].complete();
      await closing.timeout(const Duration(seconds: 2));
    }, (e, _) => unhandled.add(e));
    expect(unhandled, isEmpty);
    expect(publisher.sent, [
      ['sb1'],
      ['x'],
      ['goal'],
      ['x'],
      ['x'],
    ]);
    expect(context.isClosed(), isTrue);
  });

  test(
      'a close made while the first one hands over its batch completes at once',
      () async {
    final results = <String>[];
    void report(String name, Future<void> closing) =>
        closing.then((_) => results.add('$name done'),
            onError: (_) => results.add('$name failed'));
    final publisher = await start(() {});
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('second', null);
        report('first', context.close());
        return null;
      }
      report('below', context.close());
      return null;
    };
    context.publish().catchError((_) {});
    await pumpEventQueue();
    expect(results, ['below done']);
    publisher.onPublish = null;
    publisher.deliveries[1].completeError(Exception('failed'));
    await pumpEventQueue();
    expect(results, ['below done', 'first failed']);
    publisher.deliveries[0].complete();
    await pumpEventQueue();
    expect(context.isClosing(), isFalse);
    expect(context.isClosed(), isFalse);
    expect(context.getPendingCount(), 1);
  });

  test('an app-side publish fails with its own error before a nested one',
      () async {
    final publisher = await start(() {
      context.track('nested', null);
      context.publish().catchError((_) {});
    });
    final failing = expectLater(
        context.publish(),
        throwsA(
            isA<Exception>().having((e) => '$e', 'message', 'Exception: own')));
    publisher.deliveries[1].completeError(Exception('nested'));
    await pumpEventQueue();
    publisher.deliveries[0].completeError(Exception('own'));
    await failing;
  });

  test('a nested close after a failed one sends again', () async {
    final publisher = await start(() {}, held: 0);
    publisher.onPublish = (call) {
      if (call == 1 || call == 3) {
        context.track('nested$call', null);
        context.close();
      }
      return call == 2 ? Future<void>.error(Exception('failed')) : null;
    };
    await expectLater(context.publish(), throwsException);
    await pumpEventQueue();
    expect(context.isClosing(), isFalse);
    await context.publish();
    await pumpEventQueue();
    expect(publisher.sent, [
      ['first'],
      ['nested1'],
      ['nested1'],
      ['nested3'],
    ]);
    expect(context.isClosed(), isTrue);
  });

  test('an app-side publish fails with the first of two nested errors',
      () async {
    final publisher = await start(() {
      for (final name in ['a', 'b']) {
        context.track(name, null);
        context.publish().catchError((_) {});
      }
    }, held: 3);
    final failing = expectLater(
        context.publish(),
        throwsA(isA<Exception>()
            .having((e) => '$e', 'message', 'Exception: a failed')));
    publisher.deliveries[0].complete();
    publisher.deliveries[1].completeError(Exception('a failed'));
    publisher.deliveries[2].completeError(Exception('b failed'));
    await failing;
  });

  test('an app-side publish succeeds when its nested batches are delivered',
      () async {
    final publisher = await start(() {}, held: 0);
    var depth = 0;
    var calls = 0;
    publisher.onPublish = (_) {
      calls++;
      if (depth == 0 && calls < 20) {
        depth++;
        context.track('nested_$calls', null);
        context.publish().catchError((_) {});
        depth--;
      }
      // The app keeps tracking while its publish runs.
      context.track('app_$calls', null);
      return null;
    };
    await context.publish().timeout(const Duration(seconds: 2));
    expect(calls, lessThan(10));
  });

  test('an app-side publish does not report an earlier nested failure',
      () async {
    final publisher = await start(() {}, held: 0);
    var fails = true;
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('nested', null);
        context.publish().catchError((_) {});
        return null;
      }
      return fails ? Future<void>.error(Exception('earlier')) : null;
    };
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 1);

    fails = false;
    await context.publish().timeout(const Duration(seconds: 2));
    expect(context.getPendingCount(), 0);
  });

  test('an app joining a publisher-started close waits for its delivery',
      () async {
    final publisher =
        await start(() => context.close().catchError((_) {}), held: 1);
    context.publish().catchError((_) {});

    await expectWaitsAndRetries(
        context.close(),
        publisher.deliveries[0],
        [
          ['first'],
          ['first'],
        ],
        publisher);
    expect(context.isClosed(), isTrue);
  });

  test('a publisher-started close stays closing until its delivery settles',
      () async {
    final publisher =
        await start(() => context.close().catchError((_) {}), held: 1);
    context.publish().catchError((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(context.isClosed(), isFalse);
    expect(context.isClosing(), isTrue);

    final first = context.close();
    final second = context.close();
    publisher.deliveries[0].completeError(Exception('delivery failed'));
    await Future.wait([first, second]).timeout(const Duration(seconds: 2));

    expect(context.isClosed(), isTrue);
    expect(context.getPendingCount(), 0);
    expect(publisher.sent, [
      ['first'],
      ['first'],
    ]);
    expect(_log.closes, 1);
  });

  test('a publisher-started close retries a failed delivery on its own',
      () async {
    final publisher =
        await start(() => context.close().catchError((_) {}), held: 1);
    context.publish().catchError((_) {});
    publisher.deliveries[0].completeError(Exception('delivery failed'));
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(context.isClosed(), isTrue);
    expect(context.getPendingCount(), 0);
    expect(publisher.sent, [
      ['first'],
      ['first'],
    ]);
  });

  test('a publisher-started close that fails leaves no unhandled error',
      () async {
    final publisher = await start(() => context.close().catchError((_) {}),
        held: 1, failAfterHeld: true);
    context.publish().catchError((_) {});
    publisher.deliveries[0].completeError(Exception('delivery failed'));
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(context.isClosed(), isFalse);
    expect(context.isClosing(), isFalse);
    expect(context.getPendingCount(), 1);
  });

  // close() called synchronously inside the publisher does not wait for the
  // publish that called it, but its future reflects the delivery of what it
  // sends: a caller that awaits it sees that delivery fail, and a caller that
  // ignores it gets no unhandled error (as Java's CompletableFuture).
  for (final awaited in [false, true]) {
    test(
        'a close called inside the publisher whose delivery fails '
        '${awaited ? 'fails the caller that awaits it' : 'can be ignored'}',
        () async {
      final unhandled = <Object>[];
      Object? callerError;
      var settled = false;
      final publisher = ControlledPublisher();
      publisher.onPublish = (call) {
        if (call == 1) {
          context.track('second', null);
          final Future<void> closing = context.close();
          if (awaited) {
            closing.then((_) {
              settled = true;
            }, onError: (Object error) {
              settled = true;
              callerError = error;
            });
          }
          return null;
        }
        return Future<void>.error(Exception('close delivery failed'));
      };
      context = await _create(publisher);
      context.track('first', null);
      runZonedGuarded(() {
        context.publish().catchError((_) {});
      }, (error, stack) => unhandled.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(unhandled, isEmpty);
      if (awaited) {
        expect(settled, isTrue);
        expect(callerError, isA<Exception>());
      }
      expect(context.isClosed(), isFalse);
      expect(context.getPendingCount(), 1);
    });
  }

  test(
      'a close called inside the publisher does not fail for an earlier nested '
      'batch, whose resend is left to the closing', () async {
    final unhandled = <Object>[];
    var succeeded = false;
    final publisher = ControlledPublisher(failAfterHeld: true);
    publisher.onPublish = (call) {
      if (call == 1) {
        // The nested publish of 'x' fails before the close is called.
        context.track('x', null);
        context.publish().catchError((_) {});
        context.track('second', null);
        context.close().then((_) => succeeded = true);
      }
      return call == 1 || call == 3 ? Future<void>.value() : null;
    };
    context = await _create(publisher);
    context.track('first', null);
    runZonedGuarded(() {
      context.publish().catchError((_) {});
    }, (error, stack) => unhandled.add(error));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(unhandled, isEmpty);
    expect(succeeded, isTrue);
    expect(publisher.sent, [
      ['first'],
      ['x'],
      ['second'],
      ['x'],
    ]);
    expect(context.isClosed(), isFalse);
    expect(context.isClosing(), isFalse);
    expect(context.getPendingCount(), 1);
  });

  test(
      'a close called inside the publisher succeeds when its batches are '
      'delivered, whatever an earlier nested batch did', () async {
    final unhandled = <Object>[];
    var closed = false;
    final publisher = ControlledPublisher();
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('x', null);
        context.publish().catchError((_) {});
        context.track('second', null);
        context.close().then((_) {
          closed = true;
        });
      }
      return call == 2
          ? Future<void>.error(Exception('earlier nested failed'))
          : null;
    };
    context = await _create(publisher);
    context.track('first', null);
    runZonedGuarded(() {
      context.publish().catchError((_) {});
    }, (error, stack) => unhandled.add(error));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(unhandled, isEmpty);
    expect(closed, isTrue);
    expect(context.isClosed(), isTrue);
    expect(publisher.sent, [
      ['first'],
      ['x'],
      ['second'],
      ['x'],
    ]);
  });

  test(
      'a close called inside the publisher with nothing queued waits for '
      'its held batch without spinning microtasks', () async {
    // A close that polled the batch through completed futures would keep the
    // microtask queue full and starve the timer that delivers it; past the
    // cap, scheduling stops so such a regression fails instead of hanging.
    var microtasks = 0;
    final settled = <String>[];
    final publisher = ControlledPublisher(held: 1);
    Future<void>? nested;
    publisher.onPublish = (call) {
      nested = context.close().whenComplete(() => settled.add('nested'));
      Timer(const Duration(milliseconds: 20),
          () => publisher.deliveries[0].complete());
      return null;
    };
    context = await _create(publisher);
    context.track('first', null);
    await runZoned(() async {
      final Future<void> outer =
          context.publish().whenComplete(() => settled.add('outer'));
      await Future.wait([outer, nested!]).timeout(const Duration(seconds: 2));
    }, zoneSpecification:
        ZoneSpecification(scheduleMicrotask: (self, parent, zone, callback) {
      if (++microtasks < 10000) {
        parent.scheduleMicrotask(zone, callback);
      }
    }));
    await Future<void>.delayed(Duration.zero);

    expect(microtasks, lessThan(100));
    expect(settled, ['nested', 'outer']);
    expect(context.isClosed(), isTrue);
    expect(publisher.sent, [
      ['first'],
    ]);
  });

  test('a nested close that joins another sends nothing and shares its result',
      () async {
    final unhandled = <Object>[];
    final errors = <String>[];
    final publisher = ControlledPublisher();
    publisher.onPublish = (call) {
      if (call == 1) {
        context.track('second', null);
        context.close();
        context.close();
        context.close().catchError((Object e) => errors.add('$e'));
      } else if (call == 2) {
        throw Exception('thrown');
      }
      return null;
    };
    context = await _create(publisher);
    context.track('first', null);
    runZonedGuarded(() => context.publish().catchError((_) {}),
        (error, _) => unhandled.add(error));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(publisher.sent, [
      ['first'],
      ['second'],
    ]);
    expect(errors, ['Exception: thrown']);
    expect(unhandled, isEmpty);
    expect(context.isClosed(), isFalse);
    expect(context.getPendingCount(), 1);
  });

  test('a publisher may await its own close during an app-side close',
      () async {
    final publisher = await start(() {}, held: 0);
    publisher.onPublish = (_) => context.close();
    await context.close().timeout(const Duration(seconds: 2));
    expect(context.isClosed(), isTrue);
    expect(publisher.sent, [
      ['first'],
    ]);
  });
}
