import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

// The publisher publishes a second goal from inside its first batch and holds
// that nested batch open; it then fails once.
class _NestedPublisher implements ContextPublisher {
  _NestedPublisher(this.context);

  final Context Function() context;
  final Completer<void> outer = Completer<void>();
  final Completer<void> nested = Completer<void>();
  final List<List<String>> sent = [];

  @override
  Completer<void> publish(Context context, PublishEvent event) {
    sent.add(event.goals.map((goal) => goal.name).toList());
    if (sent.length == 1) {
      this.context().track('second', null);
      this.context().publish().catchError((_) {});
      return outer;
    }
    if (sent.length == 2) {
      return nested;
    }
    return Completer<void>()..complete();
  }
}

class _NoHttpClient implements HTTPClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

// Uses only the public API, so it runs unchanged against 2.2.0, on the VM and
// under dart2js.
void main() {
  test('an app-side close waits for a nested batch and retries its failure',
      () async {
    late Context context;
    final publisher = _NestedPublisher(() => context);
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
        ContextData());
    await context.waitUntilReady();

    context.track('first', null);
    final publishing = context.publish();
    publisher.outer.complete();
    await publishing;

    var closed = false;
    final closing = context.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    publisher.nested.completeError(Exception('nested delivery failed'));
    await closing.timeout(const Duration(seconds: 2));

    expect(context.isClosed(), isTrue);
    expect(context.getPendingCount(), 0);
    expect(publisher.sent, [
      ['first'],
      ['second'],
      ['second'],
    ]);
  });
}
