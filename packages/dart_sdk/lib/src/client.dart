import 'dart:async';
import 'dart:typed_data';
import 'default_http_client.dart';
import 'default_context_event_serializer.dart';
import 'internal/publish_batches.dart';
import 'client_config.dart';
import 'default_http_client_config.dart';
import 'context_data_deserializer.dart';
import 'context_event_serializer.dart';
import 'http_client.dart';
import 'json/context_data.dart';
import 'json/publish_event.dart';
import 'sdk_version.dart';

class Client {
  static Client create(ClientConfig config, {HTTPClient? httpClient}) {
    if (httpClient == null) {
      return Client(
          config, DefaultHTTPClient.create(DefaultHTTPClientConfig.create()));
    } else {
      return Client(config, httpClient);
    }
  }

  Client(ClientConfig config, HTTPClient httpClient) {
    final String? endpoint = config.getEndpoint();

    if ((endpoint == null) || endpoint.isEmpty) {
      throw ArgumentError("Missing Endpoint configuration");
    }

    final String? apiKey = config.getAPIKey();
    if ((apiKey == null) || apiKey.isEmpty) {
      throw ArgumentError("Missing APIKey configuration");
    }

    final String? application = config.getApplication();
    if ((application == null) || application.isEmpty) {
      throw ArgumentError("Missing Application configuration");
    }

    final String? environment = config.getEnvironment();
    if ((environment == null) || environment.isEmpty) {
      throw ArgumentError("Missing Environment configuration");
    }

    final String applicationVersion = config.getApplicationVersion() ?? "0";
    _metadata[this] =
        _ClientMetadata(application, environment, applicationVersion);

    _url = "$endpoint/context";
    _httpClient = httpClient;
    _deserializer = config.getContextDataDeserializer();
    _serializer = config.getContextEventSerializer();

    _headers = {
      "X-API-Key": apiKey,
      "X-Application": application,
      "X-Environment": environment,
      // The collector parses X-Application-Version as a whole number and
      // rejects the request otherwise, so a version such as "2.4.1" is sent
      // as "0".
      "X-Application-Version": _applicationVersionHeader(applicationVersion),
      "X-Agent": SdkVersion.agent,
    };

    _query = {
      "application": application,
      "environment": environment,
    };
  }

  Completer<ContextData> getContextData() {
    Completer<ContextData> dataFuture = Completer<ContextData>();

    _httpClient.get(_url, _query, _headers).then((response) {
      final int code = response.getStatusCode() ?? 0;
      if ((code / 100) == 2) {
        final Uint8List content =
            Uint8List.fromList(response.getContent() ?? []);
        final ContextData? data =
            _deserializer.deserialize(content, 0, content.length);
        if (data != null) {
          dataFuture.complete(data);
        } else {
          dataFuture.completeError(
              Exception('Failed to deserialize context data response'));
        }
      } else {
        dataFuture.completeError(Exception(response.getStatusMessage()));
      }
    }).catchError((exception) {
      dataFuture.completeError(exception);
    });

    return dataFuture;
  }

  // The collector binds X-Application-Version as a Long, so after trimming
  // only 1 to 18 ASCII digits are sent; anything else is sent as "0" (Java
  // Client.applicationVersionHeader).
  static String _applicationVersionHeader(String applicationVersion) {
    final String trimmed = applicationVersion.trim();
    if (trimmed.isEmpty ||
        trimmed.length > 18 ||
        !RegExp(r'^[0-9]+$').hasMatch(trimmed)) {
      return "0";
    }
    return trimmed;
  }

  Completer<void> publish(final PublishEvent event) {
    Completer<void> publishFuture = Completer<void>();

    var content = _serializer.serialize(event);

    _httpClient.put(_url, null, _headers, content).then((response) {
      final int code = response.getStatusCode() ?? 0;
      if ((code / 100) == 2) {
        publishFuture.complete();
      } else {
        publishFuture
            .completeError(Exception(response.getStatusMessage() ?? ""));
      }
    }).catchError((exception) {
      publishFuture.completeError(exception);
    });

    return publishFuture;
  }

  late final String _url;
  late final Map<String, String> _query;
  late final Map<String, String> _headers;
  late final HTTPClient _httpClient;

  late final ContextDataDeserializer _deserializer;
  late final ContextEventSerializer _serializer;
}

// Client is implementable by customers, so the configuration it keeps for the
// SDK lives outside the class: new members would break `implements Client`.
final Expando<_ClientMetadata> _metadata = Expando<_ClientMetadata>();

class _ClientMetadata {
  _ClientMetadata(this.application, this.environment, this.applicationVersion);

  final String application;
  final String environment;
  final String applicationVersion;
}

/// SDK metadata of a [Client] created by the SDK. An extension rather than
/// members of [Client], so existing `implements Client` classes keep
/// compiling; for those the configuration getters return null.
extension ClientMetadata on Client {
  /// The configured application name, read by audience filters as the
  /// `application` attribute.
  String? getApplication() => _metadata[this]?.application;

  /// The configured environment name, read by audience filters as the
  /// `environment` attribute and used to scope assignment rules.
  String? getEnvironment() => _metadata[this]?.environment;

  /// The configured application version, or "0" when none is set.
  String? getApplicationVersion() => _metadata[this]?.applicationVersion;

  /// The SDK name without version: "absmartly-dart-sdk".
  String getAgentName() => SdkVersion.name;

  /// The SDK version, e.g. "3.0.0".
  String getAgentVersion() => SdkVersion.version;

  /// The X-Agent header value: "<name>/<version>".
  String getAgent() => SdkVersion.agent;
}

PublishSender? defaultPublishSender(Client client) {
  if (client.runtimeType != Client ||
      client._serializer.runtimeType != DefaultContextEventSerializer) {
    return null;
  }
  return (body) =>
      client._httpClient.put(client._url, null, client._headers, body);
}
