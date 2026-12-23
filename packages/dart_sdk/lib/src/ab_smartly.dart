import 'dart:async';

import 'context_event_logger.dart';
import 'variable_parser.dart';

import 'absmartly_sdk_config.dart';
import 'audience_deserializer.dart';
import 'audience_matcher.dart';
import 'context.dart';
import 'context_config.dart';
import 'context_data_provider.dart';
import 'context_publisher.dart';
import 'java/time/clock.dart';
import 'client.dart';
import 'json/context_data.dart';

class ABSmartly {
  ABSmartly(ABSmartlyConfig config)
      : _contextDataProvider = config.getContextDataProvider(),
        _contextEventHandler = config.getContextEventHandler(),
        _contextEventLogger = config.getContextEventLogger(),
        _variableParser = config.getVariableParser(),
        _audienceDeserializer = config.getAudienceDeserializer(),
        _client = config.getClient();

  Context createContext(ContextConfig config) {
    return createClientContext(
        Clock.systemUTC(),
        config,
        _contextDataProvider.getContextData(),
        _contextDataProvider,
        _contextEventHandler,
        _variableParser,
        AudienceMatcher(_audienceDeserializer),
        _contextEventLogger,
        application: _client.getApplication(),
        environment: _client.getEnvironment());
  }

  Context createContextWith(ContextConfig config, ContextData data) {
    return createClientContext(
        Clock.systemUTC(),
        config,
        Completer<ContextData>()..complete(data),
        _contextDataProvider,
        _contextEventHandler,
        _variableParser,
        AudienceMatcher(_audienceDeserializer),
        _contextEventLogger,
        application: _client.getApplication(),
        environment: _client.getEnvironment());
  }

  Future<ContextData> getContextData() {
    return _contextDataProvider.getContextData().future;
  }

  final Client _client;
  final ContextDataProvider _contextDataProvider;
  final ContextPublisher _contextEventHandler;
  final ContextEventLogger? _contextEventLogger;
  final VariableParser _variableParser;
  final AudienceDeserializer _audienceDeserializer;
}
