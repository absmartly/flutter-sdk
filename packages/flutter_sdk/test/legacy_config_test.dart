import 'dart:async';

import 'package:absmartly_sdk/ab_smartly_config.dart';
import 'package:absmartly_sdk/absmartly.dart' hide ABSmartlyConfig;
import 'package:absmartly_sdk/default_audience_deserializer.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client implements Client {
  @override
  Completer<ContextData> getContextData() => Completer();
  @override
  Completer<void> publish(PublishEvent event) => Completer();
}

class _Provider implements ContextDataProvider {
  @override
  Completer<ContextData> getContextData() => Completer();
}

class _Handler implements ContextEventHandler {
  @override
  Completer<void> publish(Context context, PublishEvent event) => Completer();
}

// The second ABSmartlyConfig that 2.1 exported from ab_smartly_config.dart.
void main() {
  test('the config of ab_smartly_config.dart keeps what it is given', () {
    final client = _Client();
    final provider = _Provider();
    final handler = _Handler();
    final parser = DefaultVariableParser();
    final deserializer = DefaultAudienceDeserializer();
    final config = ABSmartlyConfig.create()
        .setClient(client)
        .setContextDataProvider(provider)
        .setContextEventHandler(handler)
        .setVariableParser(parser)
        .setAudienceDeserializer(deserializer);

    expect(config.getClient(), same(client));
    expect(config.getContextDataProvider(), same(provider));
    expect(config.getContextEventHandler(), same(handler));
    expect(config.getVariableParser(), same(parser));
    expect(config.getAudienceDeserializer(), same(deserializer));
  });

  test('the config of ab_smartly_config.dart has the 2.1 defaults', () {
    final config = ABSmartlyConfig.create();
    expect(config.getClient(), isNull);
    expect(config.getContextDataProvider(), isNull);
    expect(config.getContextEventHandler(), isNull);
    expect(config.getVariableParser(), isA<DefaultVariableParser>());
    expect(
        config.getAudienceDeserializer(), isA<DefaultAudienceDeserializer>());
  });
}
