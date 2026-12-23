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
    late MockClient client;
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

    // Full-on arm 1 of 'exp_parsed' has the wire variable 1. The strict audience
    // of 'exp_filtered' accepts everyone, so its full-on arm 1 is served.
    ContextData wireData() => ContextData.fromMap({
          'experiments': [
            for (final name in ['exp_parsed', 'exp_filtered'])
              {
                'id': name == 'exp_parsed' ? 1 : 2,
                'name': name,
                'unitType': 'session_id',
                'iteration': 1,
                'seedHi': 1,
                'seedLo': 2,
                'split': [0.5, 0.5],
                'trafficSeedHi': 1,
                'trafficSeedLo': 2,
                'trafficSplit': [0.0, 1.0],
                'fullOnVariant': 1,
                'applications': [],
                'variants': [
                  {'name': 'A', 'config': null},
                  {'name': 'B', 'config': '{"$name.arm":1}'},
                ],
                'audienceStrict': name == 'exp_filtered',
                'audience': name == 'exp_filtered'
                    ? '{"filter":[{"value":true}]}'
                    : null,
              }
          ]
        });
    Completer<ContextData> fetched() => Completer()..complete(wireData());
    ContextConfig contextConfig() => ContextConfig.create()
      ..setUnit('session_id', 'u')
      ..setPublishDelay(-1);
    // The SDK has two ways to create a context; each passes the collaborators.
    final Map<String, Context Function(ABSmartly)> creators = {
      'createContext': (sdk) => sdk.createContext(contextConfig()),
      'createContextWith': (sdk) =>
          sdk.createContextWith(contextConfig(), wireData()),
    };

    for (final creator in creators.entries) {
      test('createContextWithCustomImpls (${creator.key})', () async {
        final provider = MockContextDataProvider();
        final publisher = MockContextEventHandler();
        final logger = MockContextEventLogger();
        final parser = MockVariableParser();
        final deserializer = MockAudienceDeserializer();
        when(provider.getContextData()).thenAnswer((_) => fetched());
        when(publisher.publish(any, any))
            .thenAnswer((_) => Completer<void>()..complete());
        when(parser.parse(any, any, any, any))
            .thenReturn({'exp_parsed.arm': 42});
        when(deserializer.deserialize(any, any, any)).thenReturn({
          'filter': [
            {'value': false}
          ]
        });

        final context = creator.value(ABSmartly(ABSmartlyConfig.create()
            .setClient(client)
            .setContextDataProvider(provider)
            .setContextEventHandler(publisher)
            .setContextEventLogger(logger)
            .setVariableParser(parser)
            .setAudienceDeserializer(deserializer)));
        await context.waitUntilReady();

        expect(context.getVariableValue('exp_parsed.arm', 0), 42);
        expect(context.getTreatment('exp_filtered'), 0);
        await context.refresh();
        await context.close();

        verify(provider.getContextData())
            .called(creator.key == 'createContext' ? 2 : 1);
        verify(publisher.publish(context, any)).called(1);
        expect(verify(logger.handleEvent(context, captureAny, any)).captured, [
          EventType.ready,
          EventType.exposure,
          EventType.exposure,
          EventType.refresh,
          EventType.publish,
          EventType.close
        ]);
        verifyNever(client.getContextData());
        verifyNever(client.publish(any));
      });

      test('the default collaborators (${creator.key})', () async {
        when(client.getContextData()).thenAnswer((_) => fetched());
        when(client.publish(any))
            .thenAnswer((_) => Completer<void>()..complete());

        final context = creator.value(ABSmartly(config));
        await context.waitUntilReady();

        expect(context.getVariableValue('exp_parsed.arm', 0), 1);
        expect(context.getTreatment('exp_filtered'), 1);
        await context.refresh();
        await context.close();

        verify(client.getContextData())
            .called(creator.key == 'createContext' ? 2 : 1);
        verify(client.publish(any)).called(1);
      });
    }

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
