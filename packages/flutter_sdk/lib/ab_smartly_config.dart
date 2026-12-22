// The 2.1 ab_smartly_config.dart, unchanged: a second ABSmartlyConfig that
// the SDK never used. Kept so code importing this path still compiles; use
// the ABSmartlyConfig exported by package:absmartly_sdk/absmartly_sdk.dart.
import 'package:absmartly_dart/src/variable_parser.dart';

import 'package:absmartly_dart/src/audience_deserializer.dart';
import 'package:absmartly_dart/src/client.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_event_handler.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';

class ABSmartlyConfig {
  static ABSmartlyConfig create() {
    return ABSmartlyConfig();
  }

  ABSmartlyConfig();

  ContextDataProvider? getContextDataProvider() {
    return _contextDataProvider;
  }

  ABSmartlyConfig setContextDataProvider(
      ContextDataProvider contextDataProvider) {
    _contextDataProvider = contextDataProvider;
    return this;
  }

  ContextEventHandler? getContextEventHandler() {
    return _contextEventHandler;
  }

  ABSmartlyConfig setContextEventHandler(
      ContextEventHandler contextEventHandler) {
    _contextEventHandler = contextEventHandler;
    return this;
  }

  VariableParser getVariableParser() {
    return _variableParser ?? DefaultVariableParser();
  }

  ABSmartlyConfig setVariableParser(VariableParser variableParser) {
    _variableParser = variableParser;
    return this;
  }

  AudienceDeserializer getAudienceDeserializer() {
    return _audienceDeserializer ?? DefaultAudienceDeserializer();
  }

  ABSmartlyConfig setAudienceDeserializer(
      AudienceDeserializer audienceDeserializer) {
    _audienceDeserializer = audienceDeserializer;
    return this;
  }

  Client? getClient() {
    return _client;
  }

  ABSmartlyConfig setClient(Client client) {
    _client = client;
    return this;
  }

  ContextDataProvider? _contextDataProvider;
  ContextEventHandler? _contextEventHandler;

  VariableParser? _variableParser;

  AudienceDeserializer? _audienceDeserializer;

  Client? _client;
}
