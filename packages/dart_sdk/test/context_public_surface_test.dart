import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

class _NoPublisher implements ContextPublisher {
  @override
  Completer<void> publish(Context context, PublishEvent event) =>
      Completer<void>()..complete();
}

class _NoHttpClient implements HTTPClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  // Exposure queuing is private, as in the Java and JavaScript SDKs: an app
  // exposes through getTreatment or getVariableValue.
  test('Context has no public queueExposure', () async {
    final sdk = ABSmartly(ABSmartlyConfig.create()
        .setClient(Client.create(
            ClientConfig.create()
                .setEndpoint('http://localhost')
                .setAPIKey('key')
                .setApplication('app')
                .setEnvironment('env'),
            httpClient: _NoHttpClient()))
        .setContextPublisher(_NoPublisher()));
    final Context context = sdk.createContextWith(
        ContextConfig.create()..setUnit('session_id', 'u'), ContextData());
    await context.waitUntilReady();
    final dynamic untyped = context;

    expect(() => untyped.queueExposure(context.getAssignment('missing')),
        throwsNoSuchMethodError);
  });
}
