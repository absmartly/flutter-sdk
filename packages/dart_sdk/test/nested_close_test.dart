import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

class _HeldPublisher implements ContextPublisher {
  _HeldPublisher(this.onFirst, this.held);

  final void Function() onFirst;
  final int held;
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
    } else if (sent.length > held) {
      delivery.complete();
    }
    return delivery;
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

  Future<_HeldPublisher> start(void Function() onFirst, {int held = 2}) async {
    final publisher = _HeldPublisher(onFirst, held);
    final sdk = ABSmartly(ABSmartlyConfig.create()
        .setClient(Client.create(
            ClientConfig.create()
                .setEndpoint('http://localhost')
                .setAPIKey('key')
                .setApplication('app')
                .setEnvironment('env'),
            httpClient: _NoHttpClient()))
        .setContextPublisher(publisher));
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

  test('an app-side close waits for a nested batch and retries its failure',
      () async {
    final publisher = await start(publishSecond);
    final publishing = context.publish();
    publisher.deliveries[0].complete();
    await publishing;

    await expectWaitsAndRetries(
        context.close(),
        publisher.deliveries[1],
        [
          ['first'],
          ['exp', 'second'],
          ['exp', 'second'],
        ],
        publisher);
    expect(context.isClosed(), isTrue);
  });

  test('an app-side publish waits for a nested batch and retries its failure',
      () async {
    final publisher = await start(publishSecond);
    final publishing = context.publish();
    publisher.deliveries[0].complete();
    await publishing;

    await expectWaitsAndRetries(
        context.publish(),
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
}
