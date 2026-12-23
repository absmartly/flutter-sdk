import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:absmartly_dart/src/default_http_client.dart';
import 'package:absmartly_dart/src/default_http_client_config.dart';
import 'package:test/test.dart';
import 'package:http/http.dart' as http;
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';

import 'default_http_client_test.mocks.dart';

// The dart:io client the SDK configures.
class _IoClient implements HttpClient {
  @override
  int? maxConnectionsPerHost;
  @override
  Duration? connectionTimeout;
  @override
  Duration idleTimeout = Duration.zero;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

@GenerateNiceMocks([MockSpec<http.Client>()])
void main() {
  group('DefaultHTTPClient', () {
    late MockClient mockHttpClient;
    late DefaultHTTPClient client;

    setUp(() {
      mockHttpClient = MockClient();
      client =
          defaultHTTPClientForTest(DefaultHTTPClientConfig(), mockHttpClient);
    });

    test('GET request returns successful response', () async {
      final responseBody = {'id': 1, 'title': 'Test'};
      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async => http.Response(
            jsonEncode(responseBody),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));

      final response = await client.get(
        'https://example.com/api/posts/1',
        null,
        null,
      );

      expect(response.getStatusCode(), equals(200));
      expect(
          response.getContentType(), equals('application/json; charset=utf-8'));
      expect(response.getContent(), isNotNull);

      verify(mockHttpClient.get(
        argThat(predicate<Uri>(
            (uri) => uri.host == 'example.com' && uri.path == '/api/posts/1')),
        headers: anyNamed('headers'),
      )).called(1);
    });

    test('GET request with query parameters', () async {
      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async => http.Response(
            '[]',
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));

      final response = await client.get(
        'https://example.com/api/posts',
        {'userId': '1'},
        null,
      );

      expect(response.getStatusCode(), equals(200));

      verify(mockHttpClient.get(
        argThat(predicate<Uri>((uri) =>
            uri.toString() == 'https://example.com/api/posts?userId=1')),
        headers: anyNamed('headers'),
      )).called(1);
    });

    test('POST request returns successful response', () async {
      final responseBody = {'id': 101, 'title': 'foo'};
      when(mockHttpClient.post(
        any,
        headers: anyNamed('headers'),
        body: anyNamed('body'),
      )).thenAnswer((_) async => http.Response(
            jsonEncode(responseBody),
            201,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));

      final body = {'title': 'foo', 'body': 'bar', 'userId': 1};
      final response = await client.post(
        'https://example.com/api/posts',
        null,
        null,
        utf8.encode(jsonEncode(body)),
      );

      expect(response.getStatusCode(), equals(201));
      expect(
          response.getContentType(), equals('application/json; charset=utf-8'));
      expect(response.getContent(), isNotNull);

      verify(mockHttpClient.post(
        any,
        headers: anyNamed('headers'),
        body: anyNamed('body'),
      )).called(1);
    });

    test('PUT request returns successful response', () async {
      final responseBody = {'id': 1, 'title': 'updated'};
      when(mockHttpClient.put(
        any,
        headers: anyNamed('headers'),
        body: anyNamed('body'),
      )).thenAnswer((_) async => http.Response(
            jsonEncode(responseBody),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ));

      final body = {'title': 'updated', 'body': 'bar', 'userId': 1};
      final response = await client.put(
        'https://example.com/api/posts/1',
        null,
        null,
        utf8.encode(jsonEncode(body)),
      );

      expect(response.getStatusCode(), equals(200));
      expect(
          response.getContentType(), equals('application/json; charset=utf-8'));
      expect(response.getContent(), isNotNull);

      verify(mockHttpClient.put(
        any,
        headers: anyNamed('headers'),
        body: anyNamed('body'),
      )).called(1);
    });

    test('GET request with custom headers', () async {
      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async => http.Response(
            '{}',
            200,
            headers: {'content-type': 'application/json'},
          ));

      await client.get(
        'https://example.com/api/posts',
        null,
        {'Authorization': 'Bearer token123'},
      );

      verify(mockHttpClient.get(
        any,
        headers: argThat(
          predicate<Map<String, String>?>((headers) =>
              headers != null &&
              headers['Authorization'] == 'Bearer token123' &&
              headers['Content-Type'] == 'application/json'),
          named: 'headers',
        ),
      )).called(1);
    });

    test('returns 4xx error without retrying', () async {
      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async => http.Response(
            '{"error": "Not found"}',
            404,
            headers: {'content-type': 'application/json'},
          ));

      final response = await client.get(
        'https://example.com/api/posts/999',
        null,
        null,
      );

      expect(response.getStatusCode(), equals(404));
      verify(mockHttpClient.get(any, headers: anyNamed('headers'))).called(1);
    });

    test('retries on 502 error and succeeds', () async {
      var callCount = 0;
      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async {
        callCount++;
        if (callCount == 1) {
          return http.Response('Bad Gateway', 502);
        }
        return http.Response('{"success": true}', 200,
            headers: {'content-type': 'application/json'});
      });

      final response = await client.get(
        'https://example.com/api/posts',
        null,
        null,
      );

      expect(response.getStatusCode(), equals(200));
      verify(mockHttpClient.get(any, headers: anyNamed('headers'))).called(2);
    });

    test('retries on 503 error and succeeds', () async {
      var callCount = 0;
      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async {
        callCount++;
        if (callCount == 1) {
          return http.Response('Service Unavailable', 503);
        }
        return http.Response('{"success": true}', 200,
            headers: {'content-type': 'application/json'});
      });

      final response = await client.get(
        'https://example.com/api/posts',
        null,
        null,
      );

      expect(response.getStatusCode(), equals(200));
      verify(mockHttpClient.get(any, headers: anyNamed('headers'))).called(2);
    });

    test('stops retrying after max retries', () async {
      final config = DefaultHTTPClientConfig()..setMaxRetries(3);
      final clientWithRetries =
          defaultHTTPClientForTest(config, mockHttpClient);

      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async => http.Response('Bad Gateway', 502));

      final response = await clientWithRetries.get(
        'https://example.com/api/posts',
        null,
        null,
      );

      expect(response.getStatusCode(), equals(502));
      verify(mockHttpClient.get(any, headers: anyNamed('headers'))).called(3);
    });

    test('retries on connection error and succeeds', () async {
      var callCount = 0;
      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenAnswer((_) async {
        callCount++;
        if (callCount == 1) {
          throw Exception('Connection failed');
        }
        return http.Response('{"success": true}', 200,
            headers: {'content-type': 'application/json'});
      });

      final response = await client.get(
        'https://example.com/api/posts',
        null,
        null,
      );

      expect(response.getStatusCode(), equals(200));
      verify(mockHttpClient.get(any, headers: anyNamed('headers'))).called(2);
    });

    test('connects with the configured timeout and keep-alive', () {
      final io = _IoClient();
      HttpOverrides.runZoned(
          () => DefaultHTTPClient.create(DefaultHTTPClientConfig()
              .setConnectTimeout(1234)
              .setConnectionKeepAlive(5678)),
          createHttpClient: (_) => io);
      expect(io.connectionTimeout, const Duration(milliseconds: 1234));
      expect(io.idleTimeout, const Duration(milliseconds: 5678));
    });

    test('waits for the configured interval between retries', () async {
      Future<List<int>> delays(int retryInterval) async {
        final retrying = defaultHTTPClientForTest(
            DefaultHTTPClientConfig()
                .setMaxRetries(2)
                .setRetryInterval(retryInterval),
            mockHttpClient);
        when(mockHttpClient.get(any, headers: anyNamed('headers')))
            .thenAnswer((_) async => http.Response('Bad Gateway', 502));
        final List<int> waited = [];
        await runZoned(
            () => retrying.get('https://example.com/api/posts', null, null),
            zoneSpecification: ZoneSpecification(
                createTimer: (self, parent, zone, duration, callback) {
          waited.add(duration.inMilliseconds);
          return parent.createTimer(zone, Duration.zero, callback);
        }));
        return waited;
      }

      expect(await delays(205), [105]);
      expect(await delays(2005), [1005]);
    });

    test('throws after max retries on connection error', () async {
      final config = DefaultHTTPClientConfig()..setMaxRetries(2);
      final clientWithRetries =
          defaultHTTPClientForTest(config, mockHttpClient);

      when(mockHttpClient.get(
        any,
        headers: anyNamed('headers'),
      )).thenThrow(Exception('Connection failed'));

      await expectLater(
        clientWithRetries.get(
          'https://example.com/api/posts',
          null,
          null,
        ),
        throwsException,
      );
      verify(mockHttpClient.get(any, headers: anyNamed('headers')))
          .called(greaterThan(1));
    });

    test('close calls client.close', () {
      client.close();
      verify(mockHttpClient.close()).called(1);
    });
  });
}
