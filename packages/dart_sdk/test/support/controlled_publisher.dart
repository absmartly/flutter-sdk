import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';

// Uses only the public API, so tests built on it also run against 2.2.0.
// The first [held] deliveries stay open until the test settles them through
// [deliveries]; later ones complete, or fail when [failAfterHeld] is set.
// [onPublish] runs inside every callback before it returns; a future it
// returns settles that delivery instead.
class ControlledPublisher implements ContextPublisher {
  ControlledPublisher({this.held = 0, this.failAfterHeld = false});

  final int held;
  final bool failAfterHeld;
  Future<void>? Function(int call)? onPublish;
  final List<PublishEvent> events = [];
  final List<Completer<void>> deliveries = [];

  // The exposure and goal names of each batch, in send order.
  List<List<String>> get sent => [
        for (final event in events)
          [
            for (final exposure in event.exposures) exposure.name,
            for (final goal in event.goals) goal.name,
          ]
      ];

  @override
  Completer<void> publish(Context context, PublishEvent event) {
    events.add(event);
    final Completer<void> delivery = Completer<void>();
    deliveries.add(delivery);
    final Future<void>? awaited = onPublish?.call(events.length);
    if (awaited != null) {
      awaited.then((_) => delivery.complete(), onError: delivery.completeError);
    } else if (events.length > held) {
      if (failAfterHeld) {
        delivery.completeError(Exception('delivery failed again'));
      } else {
        delivery.complete();
      }
    }
    return delivery;
  }
}
