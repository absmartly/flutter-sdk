// Seeded sequences of goals, exposures, late units, publishes and closes, also
// from inside the publisher and the event logger, against the publish contract.
import 'dart:async';
import 'dart:math';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:test/test.dart';

import 'switchback_test_support.dart';

const int experiments = 24;

// One batch handed to the publisher, by event name.
class _Batch {
  _Batch(this.names, this.units, this.current);

  final List<String> names;
  final int units;
  // The number of units the context had when it was handed over.
  final int current;
  bool delivered = false;
}

class _Run implements ContextPublisher, ContextEventLogger {
  _Run(this.seed) : random = Random(seed);

  final int seed;
  final Random random;
  late final Context context;
  final List<_Batch> batches = [];
  final List<String> problems = [];
  // Events not delivered yet, in queue order, with the number of units each
  // exposure was served with (null for a goal).
  final Map<String, int?> undelivered = {};
  // Per event, the publish() and close() calls that may send it: those running
  // when it was queued or made since. Each may send it once.
  final Map<String, int> chances = {};
  int running = 0;
  final List<Future<void>> settling = [];
  int names = 0;
  int units = 1;
  int open = 0;
  int depth = 0;
  int closes = 0;
  double failure = 0;
  bool scripted = true;
  bool failed = false;

  @override
  Completer<void> publish(Context context, PublishEvent event) {
    final _Batch batch = _Batch([
      for (final exposure in event.exposures) exposure.name,
      for (final goal in event.goals) goal.name
    ], event.units.length, units);
    for (final String name in batch.names) {
      final int sent = batches.where((b) => b.names.contains(name)).length;
      if (!undelivered.containsKey(name)) {
        problems.add('$name is sent after its delivery');
      } else if (sent >= chances[name]!) {
        problems.add('$name is resent by the same call');
      }
      final int? served = undelivered[name];
      if (served != null && served != batch.units) {
        problems.add('$name: $served units, sent with ${batch.units}');
      }
    }
    batches.add(batch);
    ++open;
    final bool fails = random.nextDouble() < failure;
    final int mode = random.nextInt(4);
    Future<void> awaited = Future<void>.value();
    if (scripted && depth < 3) {
      ++depth;
      for (int i = random.nextInt(4); i > 0; --i) {
        final Future<void>? call = operate();
        if (call != null && random.nextBool()) {
          awaited = Future.wait([awaited, call.catchError((_) {})]);
        }
      }
      --depth;
    }
    failed = failed || fails;
    if (fails && mode == 0) {
      --open;
      throw StateError('thrown');
    }
    final Completer<void> delivery =
        mode == 1 ? Completer<void>.sync() : Completer<void>();
    awaited
        .then((_) => mode == 2 ? Future<void>.delayed(Duration.zero) : null)
        .then((_) {
      --open;
      if (fails) {
        delivery.completeError(StateError('failed'));
      } else {
        batch.delivered = true;
        batch.names.forEach(undelivered.remove);
        delivery.complete();
      }
    });
    return delivery;
  }

  @override
  void handleEvent(Context context, EventType type, dynamic data) {
    if (type == EventType.close) {
      ++closes;
    }
    if (scripted && depth < 3 && random.nextInt(6) == 0) {
      ++depth;
      operate();
      --depth;
      if (random.nextInt(4) == 0) {
        throw StateError('logger');
      }
    }
  }

  // The part of [queue] a flush may send next when the context has [units]
  // units: the exposures served with one smaller number of units, the first in
  // the queue unless [first] is given, and everything once there are none.
  static Set<String> next(final Map<String, int?> queue, final int units,
      [final String? first]) {
    final Iterable<int?> earlier =
        queue.values.where((served) => served != null && served != units);
    if (earlier.isEmpty) {
      return queue.keys.toSet();
    }
    final int? served = first == null ? earlier.first : queue[first];
    return {
      for (final entry in queue.entries)
        if (entry.value == served && served != null && served != units)
          entry.key
    };
  }

  // One operation; the future of a publish or close, or null.
  Future<void>? operate() {
    if (context.isClosed() || context.isClosing()) {
      return null;
    }
    final int kind = random.nextInt(10);
    if (kind < 3) {
      final String name = 'g${names++}';
      undelivered[name] = null;
      chances[name] = running;
      context.track(name, null);
    } else if (kind < 6) {
      if (names < experiments) {
        final String name = 'e${names++}';
        undelivered[name] = units;
        chances[name] = running;
        context.getTreatment(name);
      }
    } else if (kind == 6) {
      context.setUnit('late$units', 'u');
      ++units;
    } else if (kind < 9 || random.nextInt(4) > 0) {
      return call(context.publish, true);
    } else {
      return call(random.nextBool() ? context.close : context.finalize, false);
    }
    return null;
  }

  Future<void> call(Future<void> Function() start, final bool publishes) {
    // With nothing running, what a publish sends is known in full.
    final bool alone = publishes && depth == 0 && open == 0 && running == 0;
    // A call from a callback answers only for what it sends itself.
    final bool byApp = depth == 0;
    final Map<String, int?> queued = Map.of(undelivered);
    final int from = batches.length;
    chances.updateAll((_, calls) => calls + 1);
    ++running;
    void check(final bool succeeded) {
      --running;
      if (succeeded && byApp) {
        final Iterable<String> left =
            queued.keys.where(undelivered.containsKey);
        if (left.isNotEmpty) {
          problems.add('a call succeeded with $left undelivered');
        }
      }
      if (!alone) {
        return;
      }
      final Map<String, int?> left = Map.of(queued);
      for (final _Batch batch in batches.skip(from)) {
        if (!batch.names.any(queued.containsKey)) {
          continue;
        }
        // Batches that fail out of order each go back to the front, as in
        // java-sdk, so the order of the groups is known until one fails.
        final Set<String> due =
            next(left, batch.current, failed ? batch.names.first : null);
        if (batch.names.length != due.length || !due.containsAll(batch.names)) {
          problems.add('sent ${batch.names} for $due');
        }
        if (!batch.delivered) {
          // Held back with all those after it. A call a callback made may have
          // sent them since.
          if (succeeded) {
            problems.add('a publish succeeded without ${batch.names}');
          }
          return;
        }
        batch.names.forEach(left.remove);
      }
      if (succeeded && left.isNotEmpty) {
        problems.add('a publish succeeded without sending ${left.keys}');
      }
    }

    final Future<void> future = start();
    settling.add(future.then((_) => check(true), onError: (_) => check(false)));
    return future;
  }
}

Future<List<String>> _run(final int seed) async {
  final _Run run = _Run(seed);
  final Context context = Context.create(
      MutableClock(anchor + 10),
      ContextConfig.create()
        ..setPublishDelay(-1)
        ..setUnit(unitType, uid),
      Completer()
        ..complete(dataOf([
          for (int i = 0; i < experiments; ++i)
            switchback(i + 1, 'e$i', 2, hour)
        ])),
      QueuedDataProvider(),
      run,
      DefaultVariableParser(),
      AudienceMatcher(DefaultAudienceDeserializer()),
      run);
  run.context = context;
  run.scripted = false;
  context.setAttribute(clusterPath, clusterKey);
  await context.waitUntilReady();
  run
    ..scripted = true
    ..failure = [0.0, 0.3, 0.6][seed % 3];
  for (int i = 0; i < 25; ++i) {
    final Future<void>? call = run.operate();
    if (run.random.nextInt(3) == 0) {
      await call?.then((_) {}, onError: (_) {});
    } else if (run.random.nextInt(3) == 0) {
      await Future<void>.delayed(Duration.zero);
    }
  }
  run
    ..scripted = false
    ..failure = 0;
  for (int i = 0; i < 20 && !context.isClosed(); ++i) {
    await run.call(context.close, false).then((_) {}, onError: (_) {});
  }
  await Future.wait(run.settling);
  if (!context.isClosed() || run.closes != 1) {
    run.problems.add('closed: ${context.isClosed()}, ${run.closes} events');
  }
  if (run.undelivered.isNotEmpty || context.getPendingCount() != 0) {
    run.problems.add('left ${run.undelivered.keys}');
  }
  return run.problems;
}

void main() {
  test('publishes keep their contract in any sequence', () async {
    for (int seed = 0; seed < 1500; ++seed) {
      final List<String> problems = await _run(seed)
          .timeout(const Duration(seconds: 5), onTimeout: () => ['hangs']);
      expect(problems, isEmpty, reason: 'seed $seed');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
