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
import 'internal/sdk_call_depth.dart';
import 'client.dart';
import 'json/context_data.dart';

class ABSmartly {
  ABSmartly(ABSmartlyConfig config) {
    contextDataProvider_ = config.getContextDataProvider();
    contextEventHandler_ = config.getContextEventHandler();
    contextEventLogger_ = config.getContextEventLogger();
    variableParser_ = config.getVariableParser();
    audienceDeserializer_ = config.getAudienceDeserializer();
    client_ = config.getClient();
  }

  Context createContext(ContextConfig config) {
    return inSdkCall(() => Context.create(
        Clock.systemUTC(),
        config,
        contextDataProvider_!.getContextData(),
        contextDataProvider_!,
        contextEventHandler_!,
        variableParser_!,
        AudienceMatcher(audienceDeserializer_!),
        contextEventLogger_,
        application: client_?.getApplication(),
        environment: client_?.getEnvironment()));
  }

  Context createContextWith(ContextConfig config, ContextData data) {
    return inSdkCall(() => Context.create(
        Clock.systemUTC(),
        config,
        Completer<ContextData>()..complete(data),
        contextDataProvider_!,
        contextEventHandler_!,
        variableParser_!,
        AudienceMatcher(audienceDeserializer_!),
        contextEventLogger_,
        application: client_?.getApplication(),
        environment: client_?.getEnvironment()));
  }

  Future<ContextData> getContextData() {
    return inSdkCall(() => contextDataProvider_!.getContextData().future);
  }

  Client? client_;
  late ContextDataProvider? contextDataProvider_;
  late ContextPublisher? contextEventHandler_;
  late ContextEventLogger? contextEventLogger_;
  late VariableParser? variableParser_;
  late AudienceDeserializer? audienceDeserializer_;
}
