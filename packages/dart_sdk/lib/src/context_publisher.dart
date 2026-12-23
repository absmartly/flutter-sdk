import 'dart:async';

import 'context.dart';
import 'json/publish_event.dart';

abstract class ContextPublisher {
  /// Sends [event]; the returned completer settles when delivery succeeds or
  /// fails. A call to `context.publish()` or `context.close()` made
  /// synchronously inside this method does not wait for this delivery. One
  /// made after an `await` does, so awaiting it before completing the
  /// returned completer never finishes.
  ///
  /// A `context.close()` made here sends what is queued once. Its future fails
  /// if that fails, and may be ignored without raising an unhandled error. One
  /// made while that batch is being handed over completes at once, whether or
  /// not the batch is delivered.
  Completer<void> publish(Context context, PublishEvent event);
}
