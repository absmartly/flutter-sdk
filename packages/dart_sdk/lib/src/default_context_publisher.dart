import 'dart:async';

import 'json/publish_event.dart';

import 'context_publisher.dart';
import 'client.dart';

class DefaultContextPublisher implements ContextPublisher {
  DefaultContextPublisher(this._client);

  final Client _client;

  @override
  Completer<void> publish(context, PublishEvent event) {
    return _client.publish(event);
  }
}
