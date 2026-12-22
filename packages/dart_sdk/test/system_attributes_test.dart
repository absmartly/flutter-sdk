import 'dart:async';
import 'dart:convert';

import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/ab_smartly.dart';
import 'package:absmartly_dart/src/absmartly_sdk_config.dart';
import 'package:absmartly_dart/src/client.dart';
import 'package:absmartly_dart/src/client_config.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_event_handler.dart';
import 'package:absmartly_dart/src/context_event_logger.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_context_data_serializer.dart';
import 'package:absmartly_dart/src/default_context_event_serializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/http_client.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/publish_event.dart';
import 'package:absmartly_dart/src/variable_parser.dart';
import 'package:test/test.dart';

import 'support/test_response.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'context_test.mocks.dart';
import 'test_utils.dart';

// These tests pin the "always-on system attributes" behaviour: the client's
// application and environment names are evaluated by audiences exactly as if
// the user had set them, without being published (the collector attaches them
// server-side) and without an opt-in flag. See the SDK brief, §4.
@GenerateNiceMocks([
  MockSpec<ContextDataProvider>(),
  MockSpec<ContextEventHandler>(),
  MockSpec<ContextEventLogger>(),
])
void main() {
  group('System Attributes', () {
    final Map<String, String> units = {
      'session_id': 'e791e240fcd3df7d238cfc285f475e8152fcc0ec',
      'user_id': '123456789',
    };

    late ContextData systemData;

    late MockContextDataProvider dataProvider;
    late MockContextEventLogger eventLogger;
    late MockContextEventHandler eventHandler;
    late VariableParser variableParser;
    late AudienceMatcher audienceMatcher;
    late Clock clock;
    late DefaultContextDataDeserializer deser;

    setUp(() async {
      deser = DefaultContextDataDeserializer();
      final bytes = await getResourceBytes('system_attributes_context.json');
      systemData = deser.deserialize(bytes, 0, bytes.length)!;

      dataProvider = MockContextDataProvider();
      eventHandler = MockContextEventHandler();
      eventLogger = MockContextEventLogger();
      variableParser = DefaultVariableParser();
      audienceMatcher = AudienceMatcher(DefaultAudienceDeserializer());
      clock = Clock.fixed(1620000000000);
    });

    Context createContext({
      String? application = 'website',
      String? environment = 'production',
      ContextData? data,
      Map<String, dynamic>? attributes,
    }) {
      final ContextConfig config = ContextConfig.create()..setUnits(units);
      if (attributes != null) {
        config.setAttributes(attributes);
      }
      final completer = Completer<ContextData>()..complete(data ?? systemData);
      return createClientContext(clock, config, completer, dataProvider,
          eventHandler, variableParser, audienceMatcher, eventLogger,
          application: application, environment: environment);
    }

    test('strict audience on environment matches', () async {
      final context = createContext();
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_env'), equals(1));
      context.getTreatment('exp_env');
      expect(ContextProbe(context).exposures.last.audienceMismatch, isFalse);
    });

    test('strict audience on application matches', () async {
      final context = createContext();
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_app'), equals(1));
      context.getTreatment('exp_app');
      expect(ContextProbe(context).exposures.last.audienceMismatch, isFalse);
    });

    test('strict audience on environment does not match wrong value', () async {
      final context = createContext();
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_env_staging'), equals(0));
      context.getTreatment('exp_env_staging');
      expect(ContextProbe(context).exposures.last.audienceMismatch, isTrue);
    });

    test('user attribute overrides system value and invalidates cache',
        () async {
      final context = createContext();
      await context.waitUntilReady();

      // Cached before the override: production matches exp_env, staging doesn't.
      expect(context.peekTreatment('exp_env'), equals(1));
      expect(context.peekTreatment('exp_env_staging'), equals(0));

      // Overriding environment to staging flips both: the cached assignments
      // are invalidated by the attribute-sequence bump.
      context.setAttribute('environment', 'staging');

      expect(context.peekTreatment('exp_env'), equals(0));
      expect(context.peekTreatment('exp_env_staging'), equals(1));
    });

    test('user attribute set before ready overrides system value', () async {
      final context = createContext(attributes: {'environment': 'staging'});
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_env'), equals(0));
      expect(context.peekTreatment('exp_env_staging'), equals(1));
    });

    test('missing environment config leaves the key out', () async {
      final context = createContext(environment: null);
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_env'), equals(0));
      context.getTreatment('exp_env');
      expect(ContextProbe(context).exposures.last.audienceMismatch, isTrue);

      // The application filter still matches since application is configured.
      expect(context.peekTreatment('exp_app'), equals(1));
    });

    test('empty environment config leaves the key out', () async {
      final context = createContext(environment: '');
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_env'), equals(0));
    });

    test('system attributes are not published', () async {
      final context = createContext(attributes: {'custom': 'value'});
      await context.waitUntilReady();

      context.getTreatment('exp_env');

      PublishEvent? captured;
      when(eventHandler.publish(any, any)).thenAnswer((invocation) {
        captured = invocation.positionalArguments[1] as PublishEvent;
        final completer = Completer<void>()..complete();
        return completer;
      });

      await context.publish();

      expect(captured, isNotNull);

      // Check the serialized payload, not just the in-memory object.
      final serialized = DefaultContextEventSerializer().serialize(captured!);
      final decoded =
          jsonDecode(utf8.decode(serialized!)) as Map<String, dynamic>;
      final attributes = (decoded['attributes'] as List)
          .map((a) => (a as Map<String, dynamic>)['name'] as String)
          .toList();

      expect(attributes, contains('custom'));
      expect(attributes, isNot(contains('application')));
      expect(attributes, isNot(contains('environment')));
      expect(attributes, isNot(contains('app_version')));
    });

    test('an explicit user environment attribute is published', () async {
      final context = createContext(attributes: {'environment': 'staging'});
      await context.waitUntilReady();

      context.getTreatment('exp_env');

      PublishEvent? captured;
      when(eventHandler.publish(any, any)).thenAnswer((invocation) {
        captured = invocation.positionalArguments[1] as PublishEvent;
        return Completer<void>()..complete();
      });

      await context.publish();

      final serialized = DefaultContextEventSerializer().serialize(captured!);
      final decoded =
          jsonDecode(utf8.decode(serialized!)) as Map<String, dynamic>;
      final environments = (decoded['attributes'] as List)
          .cast<Map<String, dynamic>>()
          .where((a) => a['name'] == 'environment')
          .map((a) => a['value'])
          .toList();

      expect(environments, ['staging']);
      expect(
          (decoded['attributes'] as List)
              .cast<Map<String, dynamic>>()
              .any((a) => a['name'] == 'application'),
          isFalse);
    });

    test('app_version is absent from the evaluation map', () async {
      // A null check catches any injected value, not just one that differs
      // from the compared version.
      final fixture = jsonDecode(utf8
              .decode(await getResourceBytes('system_attributes_context.json')))
          as Map<String, dynamic>;
      final experiment = (fixture['experiments'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((e) => e['name'] == 'exp_appversion');
      experiment['audience'] = jsonEncode({
        'filter': [
          {
            'null': {'var': 'app_version'}
          }
        ]
      });
      final bytes = utf8.encode(jsonEncode(fixture));
      final data = deser.deserialize(bytes, 0, bytes.length)!;
      final context = createContext(data: data);
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_appversion'), equals(1));
    });

    test('a user app_version is evaluated and published', () async {
      final context = createContext(attributes: {'app_version': '1.2.3'});
      await context.waitUntilReady();

      expect(context.getTreatment('exp_appversion'), equals(1));

      PublishEvent? captured;
      when(eventHandler.publish(any, any)).thenAnswer((invocation) {
        captured = invocation.positionalArguments[1] as PublishEvent;
        return Completer<void>()..complete();
      });
      await context.publish();

      final serialized = DefaultContextEventSerializer().serialize(captured!);
      final decoded =
          jsonDecode(utf8.decode(serialized!)) as Map<String, dynamic>;
      expect(
          (decoded['attributes'] as List)
              .cast<Map<String, dynamic>>()
              .where((a) => a['name'] == 'app_version')
              .map((a) => a['value']),
          ['1.2.3']);
    });

    test('app_version is not injected into the evaluation map', () async {
      final context = createContext();
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_appversion'), equals(0));
      context.getTreatment('exp_appversion');
      expect(ContextProbe(context).exposures.last.audienceMismatch, isTrue);
    });
  });

  // End-to-end: the application and environment names flow from the client
  // config through ABSmartly.createContext into the evaluation map.
  group('System Attributes end-to-end through ABSmartly', () {
    Future<ABSmartly> sdkFor(String environment) async {
      final dataBytes =
          await getResourceBytes('system_attributes_context.json');
      final clientConfig = ClientConfig()
          .setEndpoint('https://localhost/v1')
          .setAPIKey('test-api-key')
          .setApplication('website')
          .setEnvironment(environment);
      final client =
          Client.create(clientConfig, httpClient: _StubHttpClient(dataBytes));
      return ABSmartly(ABSmartlyConfig.create().setClient(client));
    }

    test('client application and environment reach the evaluation map',
        () async {
      final sdk = await sdkFor('production');
      final context = sdk
          .createContext(ContextConfig.create()..setUnit('session_id', 'abc'));
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_env'), equals(1));
      expect(context.peekTreatment('exp_app'), equals(1));
      expect(context.peekTreatment('exp_env_staging'), equals(0));
    });

    test('they also reach contexts created from prefetched data', () async {
      final sdk = await sdkFor('production');
      final data = await sdk.getContextData();
      final context = sdk.createContextWith(
          ContextConfig.create()..setUnit('session_id', 'abc'), data);
      await context.waitUntilReady();

      expect(context.peekTreatment('exp_env'), equals(1));
      expect(context.peekTreatment('exp_app'), equals(1));
      expect(context.peekTreatment('exp_env_staging'), equals(0));
    });
  });
}

// Returns the given context data bytes on GET and a 200 on PUT, so a real
// Client can be exercised without a network.
class _StubHttpClient implements HTTPClient {
  _StubHttpClient(this.dataBytes);

  final List<int> dataBytes;

  @override
  Future<Response> get(String url, Map<String, String>? query,
      Map<String, String>? headers) async {
    return TestResponse(
      statusCode: 200,
      statusMessage: 'OK',
      contentType: 'application/json',
      content: dataBytes,
    );
  }

  @override
  Future<Response> put(String url, Map<String, String>? query,
      Map<String, String>? headers, List<int>? body) async {
    return TestResponse(
      statusCode: 200,
      statusMessage: 'OK',
      contentType: 'application/json',
      content: const [],
    );
  }

  @override
  Future<Response> post(String url, Map<String, String>? query,
      Map<String, String>? headers, List<int>? body) async {
    return TestResponse(
      statusCode: 200,
      statusMessage: 'OK',
      contentType: 'application/json',
      content: const [],
    );
  }

  @override
  void close() {}
}
