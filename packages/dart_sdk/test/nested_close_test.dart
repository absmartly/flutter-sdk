import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

class _HeldPublisher implements ContextPublisher {
  _HeldPublisher(this.onFirst, this.held, this.failAfterHeld);

  final void Function() onFirst;
  final int held;
  final bool failAfterHeld;
  Future<void>? Function()? onEach;
  final List<Completer<void>> deliveries = [];
  final List<List<String>> sent = [];

  @override
  Completer<void> publish(Context context, PublishEvent event) {
    sent.add([
      for (final exposure in event.exposures) exposure.name,
      for (final goal in event.goals) goal.name,
    ]);
    final Completer<void> delivery = Completer<void>();
    deliveries.add(delivery);
    if (sent.length == 1) {
      onFirst();
    }
    final Future<void>? awaited = onEach?.call();
    if (awaited != null) {
      awaited.then((_) => delivery.complete());
    } else if (sent.length > held) {
      if (failAfterHeld) {
        delivery.completeError(Exception('delivery failed again'));
      } else {
        delivery.complete();
      }
    }
    return delivery;
  }
}

class _CloseLog implements ContextEventLogger {
  int closes = 0;

  @override
  void handleEvent(Context context, EventType type, dynamic data) {
    if (type == EventType.close) {
      closes++;
    }
  }
}

class _NoHttpClient implements HTTPClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

// Uses only the public API, so it runs unchanged against 2.2.0, on the VM and
// under dart2js.
void main() {
  late Context context;
  late _CloseLog log;

  Future<_HeldPublisher> start(void Function() onFirst,
      {int held = 2, bool failAfterHeld = false}) async {
    final publisher = _HeldPublisher(onFirst, held, failAfterHeld);
    log = _CloseLog();
    final sdk = ABSmartly(ABSmartlyConfig.create()
        .setClient(Client.create(
            ClientConfig.create()
                .setEndpoint('http://localhost')
                .setAPIKey('key')
                .setApplication('app')
                .setEnvironment('env'),
            httpClient: _NoHttpClient()))
        .setContextPublisher(publisher)
        .setContextEventLogger(log));
    context = sdk.createContextWith(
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
            }
          ]
        }));
    await context.waitUntilReady();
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
      List<List<String>> expectedSent, _HeldPublisher publisher) async {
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

  test('an app-side publish waits for a batch its publisher sent meanwhile',
      () async {
    final publisher = await start(publishSecond);
    final publishing = context.publish();
    publisher.deliveries[0].complete();

    await expectWaitsAndRetries(
        publishing,
        publisher.deliveries[1],
        [
          ['first'],
          ['exp', 'second'],
          ['exp', 'second'],
        ],
        publisher);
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
    expect(log.closes, 1);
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

  test('a publisher may await its own close during an app-side close',
      () async {
    final publisher = await start(() {}, held: 0);
    publisher.onEach = () => context.close();
    await context.close().timeout(const Duration(seconds: 2));
    expect(context.isClosed(), isTrue);
    expect(publisher.sent, [
      ['first'],
    ]);
  });
}
