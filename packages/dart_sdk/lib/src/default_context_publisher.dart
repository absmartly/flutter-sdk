import 'dart:async';

import 'json/publish_event.dart';

import 'context_publisher.dart';
import 'client.dart';
import 'default_context_event_handler.dart';
import 'internal/publish_batches.dart';

class DefaultContextPublisher implements ContextPublisher {
  DefaultContextPublisher(this._client);

  final Client _client;

  @override
  Completer<void> publish(context, PublishEvent event) {
    return _client.publish(event);
  }
}

PublishSender? batchSenderFor(ContextPublisher publisher) {
  if (publisher is DefaultContextPublisher &&
      (publisher.runtimeType == DefaultContextPublisher ||
          publisher.runtimeType == DefaultContextEventHandler)) {
    return defaultPublishSender(publisher._client);
  }
  return null;
}
