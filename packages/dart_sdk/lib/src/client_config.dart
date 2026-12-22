import 'dart:core';

import 'default_context_data_serializer.dart';

import 'context_data_deserializer.dart';
import 'context_event_serializer.dart';
import 'default_context_event_serializer.dart';

class ClientConfig {
  static ClientConfig create({
    String? endpoint,
    String? apiKey,
    String? environment,
    String? application,
    String? applicationVersion,
    ContextDataDeserializer? contextDataDeserializer,
    ContextEventSerializer? contextEventSerializer,
  }) {
    final config = ClientConfig();
    if (endpoint != null) config.setEndpoint(endpoint);
    if (apiKey != null) config.setAPIKey(apiKey);
    if (environment != null) config.setEnvironment(environment);
    if (application != null) config.setApplication(application);
    if (applicationVersion != null) {
      config.setApplicationVersion(applicationVersion);
    }
    if (contextDataDeserializer != null) {
      config.setContextDataDeserializer(contextDataDeserializer);
    }
    if (contextEventSerializer != null) {
      config.setContextEventSerializer(contextEventSerializer);
    }
    return config;
  }

  static ClientConfig createFromProperties(Map<String, dynamic> properties,
      [String? prefix]) {
    if (prefix == null) {
      return createFromProperties(properties, "");
    } else {
      return create(
        endpoint: properties["${prefix}endpoint"],
        environment: properties["${prefix}environment"],
        application: properties["${prefix}application"],
        applicationVersion: properties["${prefix}applicationVersion"],
        apiKey: properties["${prefix}apikey"],
        contextDataDeserializer: DefaultContextDataDeserializer(),
      );
    }
  }

  ClientConfig();

  String? getEndpoint() {
    return _endpoint;
  }

  ClientConfig setEndpoint(String endpoint) {
    _endpoint = endpoint;
    return this;
  }

  String? getAPIKey() {
    return _apiKey;
  }

  ClientConfig setAPIKey(String apiKey) {
    _apiKey = apiKey;
    return this;
  }

  String? getEnvironment() {
    return _environment;
  }

  ClientConfig setEnvironment(String environment) {
    _environment = environment;
    return this;
  }

  String? getApplication() {
    return _application;
  }

  ClientConfig setApplication(String application) {
    _application = application;
    return this;
  }

  ContextDataDeserializer getContextDataDeserializer() {
    return _deserializer ?? DefaultContextDataDeserializer();
  }

  ClientConfig setContextDataDeserializer(
      ContextDataDeserializer deserializer) {
    _deserializer = deserializer;
    return this;
  }

  ContextEventSerializer getContextEventSerializer() {
    return _serializer ?? DefaultContextEventSerializer();
  }

  ClientConfig setContextEventSerializer(ContextEventSerializer serializer) {
    _serializer = serializer;
    return this;
  }

  String? _endpoint;
  String? _apiKey;
  String? _environment;
  String? _application;

  ContextDataDeserializer? _deserializer;
  ContextEventSerializer? _serializer;
}

// ClientConfig is implementable by customers, so the application version is
// kept outside the class: a new member would break `implements ClientConfig`.
final Expando<String> _applicationVersions = Expando<String>();

/// The application version setting of [ClientConfig]. An extension rather than
/// members of [ClientConfig], so existing `implements ClientConfig` classes
/// keep compiling.
extension ClientConfigApplicationVersion on ClientConfig {
  String? getApplicationVersion() => _applicationVersions[this];

  /// The application's version, e.g. "2.4.1" or "1042". The
  /// X-Application-Version header carries it only when it is a whole number of
  /// at most 18 digits (after trimming), otherwise "0".
  ClientConfig setApplicationVersion(String applicationVersion) {
    _applicationVersions[this] = applicationVersion;
    return this;
  }
}
