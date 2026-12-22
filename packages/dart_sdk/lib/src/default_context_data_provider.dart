import 'dart:async';
import 'context_data_provider.dart';
import 'client.dart';
import 'json/context_data.dart';

class DefaultContextDataProvider implements ContextDataProvider {
  DefaultContextDataProvider(this._client);

  @override
  Completer<ContextData> getContextData() {
    return _client.getContextData();
  }

  final Client _client;
}
