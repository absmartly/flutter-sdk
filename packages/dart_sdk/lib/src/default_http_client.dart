import 'dart:core';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/io_client.dart' as http_io;

import 'package:http/http.dart' as http;
import 'http_client.dart';
import 'default_http_client_config.dart';

const int _minRetryInterval = 5;

class DefaultHTTPClient implements HTTPClient {
  factory DefaultHTTPClient.create(final DefaultHTTPClientConfig config) {
    return DefaultHTTPClient(config);
  }

  late int _retryInterval;
  late int _maxRetries;

  late http.Client _client;

  DefaultHTTPClient(DefaultHTTPClientConfig config) : this._(config, null);

  DefaultHTTPClient._(DefaultHTTPClientConfig config, http.Client? httpClient) {
    _client = httpClient ??
        http_io.IOClient(HttpClient()
          ..maxConnectionsPerHost = 20
          ..connectionTimeout =
              Duration(milliseconds: config.getConnectTimeout())
          ..idleTimeout =
              Duration(milliseconds: config.getConnectionKeepAlive()));

    _maxRetries = config.getMaxRetries();
    _retryInterval = config.getRetryInterval();
  }

  @override
  Future<Response> get(
      String url, Map<String, String>? query, Map<String, String>? headers) {
    return _makeRequest(url, query, headers, null, "GET");
  }

  @override
  Future<Response> post(String url, Map<String, String>? query,
      Map<String, String>? headers, List<int>? body) {
    return _makeRequest(url, query, headers, body, "POST");
  }

  @override
  Future<Response> put(String url, Map<String, String>? query,
      Map<String, String>? headers, List<int>? body) {
    return _makeRequest(url, query, headers, body, "PUT");
  }

  Future<Response> _makeRequest(
    String url,
    Map<String, String>? query,
    Map<String, String>? headers,
    List<int>? body,
    String type,
  ) async {
    headers?["Content-Type"] = "application/json";

    Uri parsedUri = Uri.parse(url);
    Uri uri = parsedUri.replace(queryParameters: query ?? {});

    int attempt = 0;

    while (true) {
      attempt++;
      try {
        http.Response response;
        switch (type) {
          case "GET":
            response = await _client.get(
              uri,
              headers: headers,
            );
            break;

          case "POST":
            response = await _client.post(
              uri,
              headers: headers,
              body: body,
            );
            break;

          case "PUT":
            response = await _client.put(
              uri,
              headers: headers,
              body: body,
            );
            break;

          default:
            response = await _client.get(
              uri,
              headers: headers,
            );
            break;
        }

        if (response.statusCode >= 200 && response.statusCode < 300) {
          return _parseHttpResponse(response);
        }

        if (attempt >= _maxRetries ||
            (response.statusCode != 502 && response.statusCode != 503)) {
          return _parseHttpResponse(response);
        }
      } catch (e) {
        if (attempt >= _maxRetries) {
          rethrow;
        }
      }

      final int interval = math.max(
          0, (2 * (_retryInterval - _minRetryInterval)) ~/ (1 << _maxRetries));
      final Duration delay = Duration(
          milliseconds:
              _minRetryInterval + (((1 << (attempt - 1)) * interval)));

      await Future.delayed(delay);
    }
  }

  @override
  close() {
    _client.close();
  }

  Response _parseHttpResponse(http.Response response) {
    var defaultResponse = _DefaultResponse(
        statusCode: response.statusCode,
        statusMessage: response.reasonPhrase,
        contentType: response.headers["content-type"],
        content: response.bodyBytes);
    return defaultResponse;
  }
}

class _DefaultResponse implements Response {
  _DefaultResponse({
    required this.statusCode,
    required this.statusMessage,
    required this.contentType,
    required this.content,
  });

  final int? statusCode;
  final String? statusMessage;
  final String? contentType;
  final List<int>? content;

  @override
  List<int>? getContent() {
    return content;
  }

  @override
  String? getContentType() {
    return contentType;
  }

  @override
  int? getStatusCode() {
    return statusCode;
  }

  @override
  String? getStatusMessage() {
    return statusMessage;
  }
}

/// Test seam: a client sending through [httpClient]. Not exported from the
/// package.
DefaultHTTPClient defaultHTTPClientForTest(
        DefaultHTTPClientConfig config, http.Client httpClient) =>
    DefaultHTTPClient._(config, httpClient);
