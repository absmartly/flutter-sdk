import 'dart:async';

import 'package:absmartly_dart/src/ab_smartly.dart';
import 'package:absmartly_dart/src/absmartly_sdk_config.dart';
import 'package:absmartly_dart/src/client.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_event_handler.dart';
import 'package:absmartly_dart/src/context_event_logger.dart';
import 'package:absmartly_dart/src/default_context_data_provider.dart';
import 'package:absmartly_dart/src/default_context_event_handler.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/variable_parser.dart';
import 'package:absmartly_dart/src/audience_deserializer.dart';
import 'package:test/test.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'ab_smartly_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<Client>(),
  MockSpec<DefaultContextDataProvider>(),
  MockSpec<Context>(),
  MockSpec<ContextDataProvider>(),
  MockSpec<ContextEventHandler>(),
  MockSpec<ContextEventLogger>(),
  MockSpec<VariableParser>(),
  MockSpec<AudienceDeserializer>(),
])
void main() {
  group('ABSmartly', () {
    late Client client;
    late ABSmartlyConfig config;
    setUp(() {
      client = MockClient();
      config = ABSmartlyConfig.create().setClient(client);
    });

    test('create', () {
      final config = ABSmartlyConfig.create().setClient(client);

      final absmartly = ABSmartly(config);
      expect(absmartly, isNotNull);
    });

    test('createThrowsWithInvalidConfig', () {
      expect(() {
        final config = ABSmartlyConfig.create();
        final _ = ABSmartly(config);
      },
          throwsA(const TypeMatcher<Exception>().having((e) => e.toString(),
              'message', contains('Missing Client instance'))));
    });

    test('createContext', () async {
      final contextData = ContextData();
      final dataCompleter = Completer<ContextData>();
      dataCompleter.complete(contextData);

      final mockDataProvider = MockDefaultContextDataProvider();
      when(mockDataProvider.getContextData()).thenReturn(dataCompleter);

      final absmartly = ABSmartly(ABSmartlyConfig.create()
          .setClient(client)
          .setContextDataProvider(mockDataProvider));

      final contextConfig = ContextConfig.create()
        ..setUnit('user_id', '1234567');

      final context = absmartly.createContext(contextConfig);

      expect(context, isA<Context>());

      verify(mockDataProvider.getContextData()).called(1);

      await context.waitUntilReady();

      expect(context.getUnit('user_id'), equals('1234567'));
      expect(context.getData(), equals(contextData));
    });

    test('getContextData', () {
      final contextData = ContextData();
      final dataCompleter = Completer<ContextData>();
      dataCompleter.complete(contextData);

      final mockDataProvider = MockContextDataProvider();
      when(mockDataProvider.getContextData()).thenReturn(dataCompleter);

      final absmartly = ABSmartly(ABSmartlyConfig.create()
          .setClient(client)
          .setContextDataProvider(mockDataProvider));

      final result = absmartly.getContextData();

      expect(result, equals(dataCompleter.future));
      verify(mockDataProvider.getContextData()).called(1);
    });

    test('createContextWithCustomImpls', () async {
      final mockDataProvider = MockContextDataProvider();
      final mockEventHandler = MockContextEventHandler();
      final mockEventLogger = MockContextEventLogger();
      final mockVariableParser = MockVariableParser();
      final mockAudienceDeserializer = MockAudienceDeserializer();

      final contextData = ContextData();
      final dataCompleter = Completer<ContextData>();
      dataCompleter.complete(contextData);
      when(mockDataProvider.getContextData()).thenReturn(dataCompleter);

      final customConfig = ABSmartlyConfig.create()
          .setClient(client)
          .setContextDataProvider(mockDataProvider)
          .setContextEventHandler(mockEventHandler)
          .setContextEventLogger(mockEventLogger)
          .setVariableParser(mockVariableParser)
          .setAudienceDeserializer(mockAudienceDeserializer);

      final absmartly = ABSmartly(customConfig);

      final contextConfig = ContextConfig.create();
      final context = absmartly.createContext(contextConfig);

      expect(context, isA<Context>());
      verify(mockDataProvider.getContextData()).called(1);
    });

    test('the config creates a default data provider when none is set', () {
      expect(
          config.getContextDataProvider(), isA<DefaultContextDataProvider>());
    });

    test('the config creates a default event handler when none is set', () {
      expect(
          config.getContextEventHandler(), isA<DefaultContextEventHandler>());
    });

    test('ABSmartly createContext returns a valid Context object', () async {
      final contextData = ContextData();
      final dataCompleter = Completer<ContextData>();
      dataCompleter.complete(contextData);

      when(client.getContextData()).thenReturn(dataCompleter);

      final abSmartly = ABSmartly(config);
      final contextConfig = ContextConfig();
      final context = abSmartly.createContext(contextConfig);
      expect(context, isA<Context>());
    });

    test('ABSmartly createContextWith returns a valid Context object',
        () async {
      final abSmartly = ABSmartly(config);
      final contextConfig = ContextConfig();
      final contextData = ContextData();
      final context = abSmartly.createContextWith(contextConfig, contextData);
      expect(context, isA<Context>());
    });
  });
}
