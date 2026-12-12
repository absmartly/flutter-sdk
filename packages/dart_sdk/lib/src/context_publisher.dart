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
  /// The future of a `context.close()` made here fails if a batch it sends,
  /// or a resend of events put back meanwhile, fails, and may be ignored
  /// without raising an unhandled error.
  Completer<void> publish(Context context, PublishEvent event);
}
