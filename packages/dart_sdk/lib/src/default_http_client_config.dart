import 'http_version_policy.dart';

class DefaultHTTPClientConfig {
  static DefaultHTTPClientConfig create({
    int? connectTimeout,
    int? connectionKeepAlive,
    int? connectionRequestTimeout,
    int? maxRetries,
    int? retryInterval,
    HTTPVersionPolicy? httpVersionPolicy,
  }) {
    final config = DefaultHTTPClientConfig();
    if (connectTimeout != null) config.setConnectTimeout(connectTimeout);
    if (connectionKeepAlive != null) {
      config.setConnectionKeepAlive(connectionKeepAlive);
    }
    if (connectionRequestTimeout != null) {
      config.setConnectionRequestTimeout(connectionRequestTimeout);
    }
    if (maxRetries != null) config.setMaxRetries(maxRetries);
    if (retryInterval != null) config.setRetryInterval(retryInterval);
    if (httpVersionPolicy != null) {
      config.setHTTPVersionPolicy(httpVersionPolicy);
    }
    return config;
  }

  int getConnectTimeout() => _connectTimeout;

  DefaultHTTPClientConfig setConnectTimeout(final int connectTimeoutMs) {
    _connectTimeout = connectTimeoutMs;
    return this;
  }

  int getConnectionKeepAlive() => _connectionKeepAlive;

  DefaultHTTPClientConfig setConnectionKeepAlive(
      final int connectionKeepAliveMs) {
    _connectionKeepAlive = connectionKeepAliveMs;
    return this;
  }

  int getConnectionRequestTimeout() {
    return _connectionRequestTimeout;
  }

  DefaultHTTPClientConfig setConnectionRequestTimeout(
      final int connectionRequestTimeoutMs) {
    _connectionRequestTimeout = connectionRequestTimeoutMs;
    return this;
  }

  int getMaxRetries() {
    return _maxRetries;
  }

  DefaultHTTPClientConfig setMaxRetries(final int maxRetries) {
    _maxRetries = maxRetries;
    return this;
  }

  int getRetryInterval() {
    return _retryInterval;
  }

  DefaultHTTPClientConfig setRetryInterval(final int retryIntervalMs) {
    _retryInterval = retryIntervalMs;
    return this;
  }

  HTTPVersionPolicy getHTTPVersionPolicy() {
    return _httpVersionPolicy;
  }

  DefaultHTTPClientConfig setHTTPVersionPolicy(
      final HTTPVersionPolicy httpVersionPolicy) {
    _httpVersionPolicy = httpVersionPolicy;
    return this;
  }

  int _connectTimeout = 3000;
  int _connectionKeepAlive = 30000;
  int _connectionRequestTimeout = 1000;
  int _retryInterval = 333;
  int _maxRetries = 5;
  HTTPVersionPolicy _httpVersionPolicy = HTTPVersionPolicy.negotiate;
}
