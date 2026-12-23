import 'dart:async';
import 'dart:convert';

import 'package:absmartly_dart/src/client.dart';
import 'package:absmartly_dart/src/client_config.dart';
import 'package:absmartly_dart/src/context_data_deserializer.dart';
import 'package:absmartly_dart/src/context_event_serializer.dart';
import 'package:absmartly_dart/src/http_client.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/publish_event.dart';
import 'package:absmartly_dart/src/sdk_version.dart';
import 'package:test/test.dart';

import 'support/test_response.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'client_test.mocks.dart';

@GenerateNiceMocks([
  MockSpec<HTTPClient>(),
  MockSpec<ContextDataDeserializer>(),
  MockSpec<ContextEventSerializer>()
])
void main() {
  Future<Response> getByteResponse(List<int> bytes) async {
    return TestResponse(
      content: bytes,
      statusCode: 200,
      statusMessage: "OK",
      contentType: 'application/json; charset=utf8',
    );
  }

  group("Client", () {
    test(
        'create method should return a new instance of Client with a default HTTPClient if httpClient is null',
        () {
      final config = ClientConfig()
          .setEndpoint("https://example.com")
          .setAPIKey("test-api-key")
          .setApplication("website")
          .setEnvironment("dev");
      final client = Client.create(config);

      expect(client.runtimeType, equals(Client));
      expect(client.getApplication(), 'website');
      expect(client.getEnvironment(), 'dev');
    });

    test('Client constructor initializes properties correctly', () {
      final config = ClientConfig()
          .setEndpoint("https://example.com")
          .setAPIKey("test-api-key")
          .setApplication("website")
          .setEnvironment("dev");
      final httpClient = MockHTTPClient();
      final client = Client(config, httpClient);
      when(httpClient.get(any, any, any))
          .thenAnswer((_) => getByteResponse(utf8.encode('{}')));
      client.getContextData();
      final request =
          verify(httpClient.get(captureAny, captureAny, captureAny)).captured;
      expect(request, [
        'https://example.com/context',
        {'application': 'website', 'environment': 'dev'},
        {
          'X-API-Key': 'test-api-key',
          'X-Application': 'website',
          'X-Environment': 'dev',
          'X-Application-Version': '0',
          'X-Agent': SdkVersion.agent,
        }
      ]);
    });

    test('getContextData reads the response with the configured deserializer',
        () async {
      final httpClient = MockHTTPClient();
      final deserializer = MockContextDataDeserializer();
      final data = ContextData();
      final bytes = [1, 2, 3];
      when(httpClient.get(any, any, any))
          .thenAnswer((_) => getByteResponse(bytes));
      when(deserializer.deserialize(bytes, 0, 3)).thenReturn(data);
      final client = Client(
          ClientConfig()
              .setEndpoint('https://example.com')
              .setAPIKey('test-api-key')
              .setApplication('website')
              .setEnvironment('dev')
              .setContextDataDeserializer(deserializer),
          httpClient);

      expect(await client.getContextData().future, same(data));
    });

    test('publish', () async {
      final httpClient = MockHTTPClient();
      final ser = MockContextEventSerializer();
      var config = ClientConfig()
          .setAPIKey("test-api-key")
          .setEndpoint("https://localhost/v1")
          .setApplication("website")
          .setEnvironment("dev")
          .setContextEventSerializer(ser);

      final client = Client.create(config, httpClient: httpClient);

      final expectedHeaders = {
        "X-API-Key": "test-api-key",
        "X-Application": "website",
        "X-Environment": "dev",
        "X-Application-Version": "0",
        "X-Agent": SdkVersion.agent
      };

      final event = PublishEvent(
          hashed: true,
          units: [],
          publishedAt: DateTime.now().millisecondsSinceEpoch,
          exposures: [],
          goals: [],
          attributes: []);
      final bytes = [0];

      when(ser.serialize(event)).thenReturn(bytes);
      when(httpClient.put(
              "https://localhost/v1/context", null, expectedHeaders, bytes))
          .thenAnswer((_) async => TestResponse(
              statusCode: 200,
              statusMessage: "OK",
              contentType: "",
              content: [0]));

      final publishFuture = client.publish(event);
      publishFuture;

      verify(ser.serialize(event)).called(1);
      verify(httpClient.put(
              "https://localhost/v1/context", null, expectedHeaders, bytes))
          .called(1);
    });
  });

  test("getContextData", () async {
    final httpClient = MockHTTPClient();
    final deser = MockContextDataDeserializer();
    var config = ClientConfig()
        .setAPIKey("test-api-key")
        .setEndpoint("https://localhost/v1")
        .setApplication("website")
        .setEnvironment("dev")
        .setContextDataDeserializer(deser);

    final client = Client.create(config, httpClient: httpClient);

    var bytes = utf8.encode("{}");

    final Map<String, String> expectedQuery = {
      "application": "website",
      "environment": "dev"
    };

    final expectedHeaders = {
      "X-API-Key": "test-api-key",
      "X-Application": "website",
      "X-Environment": "dev",
      "X-Application-Version": "0",
      "X-Agent": SdkVersion.agent
    };

    when(httpClient.get(
            "https://localhost/v1/context", expectedQuery, expectedHeaders))
        .thenAnswer((_) => getByteResponse(bytes));

    final ContextData expected = ContextData();
    when(deser.deserialize(bytes, 0, bytes.length)).thenReturn(expected);

    final Completer<ContextData> dataFuture = client.getContextData();
    final ContextData actual = await dataFuture.future;

    expect(expected, actual);
  });

  test('getContextDataCompletesWithErrorWhenDeserializationFails', () async {
    final httpClient = MockHTTPClient();
    final deser = MockContextDataDeserializer();
    var config = ClientConfig()
        .setAPIKey('test-api-key')
        .setEndpoint('https://localhost/v1')
        .setApplication('website')
        .setEnvironment('dev')
        .setContextDataDeserializer(deser);

    final client = Client.create(config, httpClient: httpClient);

    var bytes = utf8.encode('not json');

    final Map<String, String> expectedQuery = {
      'application': 'website',
      'environment': 'dev'
    };

    final expectedHeaders = {
      'X-API-Key': 'test-api-key',
      'X-Application': 'website',
      'X-Environment': 'dev',
      'X-Application-Version': '0',
      'X-Agent': SdkVersion.agent
    };

    when(httpClient.get(
            'https://localhost/v1/context', expectedQuery, expectedHeaders))
        .thenAnswer((_) => getByteResponse(bytes));
    when(deser.deserialize(bytes, 0, bytes.length)).thenReturn(null);

    final Completer<ContextData> dataFuture = client.getContextData();

    await expectLater(
        dataFuture.future,
        throwsA(isA<Exception>().having((e) => e.toString(), 'message',
            contains('Failed to deserialize context data'))));
  });
}
