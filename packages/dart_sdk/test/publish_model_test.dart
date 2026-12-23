// Seeded sequences of goals, exposures, late units, publishes and closes, also
// from inside the publisher and the event logger, against the publish contract.
import 'dart:async';
import 'dart:math';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:test/test.dart';

import 'switchback_test_support.dart';

const int experiments = 24;
// Unit experiments, each with a holdout its read exposes after it.
const int covered = 8;

// One batch handed to the publisher, by event name.
class _Batch {
  _Batch(this.sender, this.names, this.units, this.current, this.closing);

  final _Call sender;
  final List<String> names;
  final int units;
  // The number of units the context had when it was handed over.
  final int current;
  // Which closing of the context it was sent in, or null.
  final int? closing;
  bool delivered = false;
  final Completer<void> settled = Completer<void>();
  bool out = true;
}

// A publish() or close() call. Its zone tells which call a batch is sent for.
class _Call {
  _Call(this.around, {this.closing});

  // The call whose publisher callback made this one.
  final _Call? around;
  // For a close() made inside the publisher, which closing of the context.
  final int? closing;
  bool settled = false;

  Iterable<_Call> get chain sync* {
    for (_Call? call = this; call != null; call = call.around) {
      yield call;
    }
  }
}

class _Run implements ContextPublisher, ContextEventLogger {
  _Run(this.seed)
      : random = Random(seed),
        timers = seed.isOdd,
        closesOften = seed % 5 == 0;

  final int seed;
  final Random random;
  final bool timers;
  // Whether callbacks close often.
  final bool closesOften;
  late final Context context;
  final List<_Batch> batches = [];
  final List<String> problems = [];
  // The close() made inside the publisher that sent, per closing.
  final Map<int, _Call> closers = {};
  // Deliveries the publisher may settle inside a later call.
  final List<void Function()> held = [];
  // Events not delivered yet, in queue order, with the number of units each
  // exposure was served with (null for a goal).
  final Map<String, int?> undelivered = {};
  // Per event, the calls it was sent for: the one that sent it, and those whose
  // publisher callback made that one.
  final Map<String, Set<_Call>> senders = {};
  // The call whose publisher callback is running.
  _Call? publishing;
  // The calls not settled yet.
  int running = 0;
  final List<Future<void>> settling = [];
  int names = 0;
  int reads = 0;
  int units = 1;
  int open = 0;
  int depth = 0;
  int closes = 0;
  int closings = 0;
  double failure = 0;
  bool scripted = true;
  bool failed = false;

  @override
  Completer<void> publish(Context context, PublishEvent event) {
    final _Call sender = Zone.current[_Call] as _Call? ?? _Call(null);
    final _Batch batch = _Batch(
        sender,
        [
          for (final exposure in event.exposures) exposure.name,
          for (final goal in event.goals) goal.name
        ],
        event.units.length,
        units,
        context.isClosing() ? closings : null);
    for (final String name in batch.names) {
      if (!undelivered.containsKey(name)) {
        problems.add('$name is sent after its delivery');
      } else if (senders[name]?.contains(sender) == true) {
        problems.add('$name is resent by the same call');
      }
      final int? served = undelivered[name];
      if (served != null && served != batch.units) {
        problems.add('$name: $served units, sent with ${batch.units}');
      }
    }
    for (final String name in batch.names) {
      (senders[name] ??= {}).addAll(sender.chain);
    }
    if (sender.closing != null &&
        !identical(closers[sender.closing!] ??= sender, sender)) {
      problems.add('a second close in the publisher sends ${batch.names}');
    }
    final int from = batches.length + 1;
    batches.add(batch);
    ++open;
    final bool fails = random.nextDouble() < failure;
    final int mode = random.nextInt(4);
    Future<void> awaited = Future<void>.value();
    if (scripted && depth < 6) {
      ++depth;
      final _Call? outer = publishing;
      publishing = sender;
      for (int i = random.nextInt(4); i > 0; --i) {
        final Future<void>? call = operate();
        if (call != null && random.nextBool()) {
          awaited = Future.wait([awaited, call.catchError((_) {})]);
        }
      }
      publishing = outer;
      --depth;
    }
    failed = failed || fails;
    if (fails && mode == 0) {
      --open;
      batch.out = false;
      batch.settled.complete();
      throw StateError('thrown');
    }
    // A batch sent earlier may be delivered during this call.
    if (held.isNotEmpty && (closesOften || random.nextInt(4) == 0)) {
      final _Call? outer = publishing;
      publishing = sender;
      held.removeAt(0)();
      publishing = outer;
    }
    final Completer<void> delivery =
        mode.isOdd ? Completer<void>.sync() : Completer<void>();
    // A publisher that sends one request at a time delivers this batch with
    // those handed over meanwhile.
    if (random.nextInt(3) == 0) {
      awaited = Future.wait(
          [awaited, for (final b in batches.skip(from)) b.settled.future]);
    }
    void settle() {
      batch.settled.complete();
      --open;
      batch.out = false;
      if (fails) {
        delivery.completeError(StateError('failed'));
      } else {
        batch.delivered = true;
        batch.names.forEach(undelivered.remove);
        delivery.complete();
      }
    }

    awaited
        .then((_) => mode == 2 ? Future<void>.delayed(Duration.zero) : null)
        .then((_) {
      if (!scripted || !(mode == 3 || closesOften && mode == 1)) {
        settle();
        return;
      }
      held.add(settle);
      Timer(Duration(milliseconds: closesOften ? 1 : 0), () {
        if (held.remove(settle)) {
          settle();
        }
      });
    });
    return delivery;
  }

  @override
  void handleEvent(Context context, EventType type, dynamic data) {
    if (type == EventType.close) {
      ++closes;
    } else if (type == EventType.exposure) {
      final String name = (data as Exposure).name;
      if (name.startsWith('h')) {
        undelivered[name] = null;
      }
    }
    if (scripted &&
        depth < 6 &&
        random.nextInt(type == EventType.error ? 2 : 6) == 0) {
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
    // Outside any call's zone, so a publish timer started here sends for none.
    return runZoned(_operate, zoneValues: {_Call: null});
  }

  Future<void>? _operate() {
    if (context.isClosed()) {
      return null;
    }
    if (context.isClosing()) {
      return random.nextBool() ? call(context.close, false) : null;
    }
    if (closesOften && depth > 0 && random.nextInt(4) == 0) {
      return call(context.close, false);
    }
    final int kind = random.nextInt(10);
    if (kind < 3) {
      final String name = 'g${names++}';
      undelivered[name] = null;
      context.track(name, null);
    } else if (kind < 6) {
      if (names < experiments) {
        final String name = 'e${names++}';
        undelivered[name] = units;
        context.getTreatment(name);
      } else if (reads < covered) {
        context.getTreatment('hx${reads++}');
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
    // With nothing running, a publish timer's flush included, what a publish
    // sends is known in full.
    final bool alone =
        !timers && publishes && depth == 0 && open == 0 && running == 0;
    // A call from a callback answers only for what it sends itself.
    final bool byApp = depth == 0;
    final Map<String, int?> queued = Map.of(undelivered);
    final int from = batches.length;
    if (!publishes && !context.isClosing()) {
      ++closings;
    }
    final int closing = closings;
    ++running;
    final bool nested = publishing != null;
    final _Call call =
        _Call(publishing, closing: nested && !publishes ? closing : null);
    void check(final bool succeeded) {
      --running;
      call.settled = true;
      // A close() the publisher made goes on by itself once it has settled.
      if (!nested &&
          batches.any((b) =>
              b.out &&
              b.sender.chain.contains(call) &&
              (b.sender == call || !b.sender.settled))) {
        problems.add('a call settled with a batch still out');
      }
      // Once a close has failed, another call may send before this runs.
      if (byApp &&
          !publishes &&
          (batches.take(from).any((b) => b.out) ||
              batches.skip(from).any((b) => b.out && b.closing == closing))) {
        problems.add('a close settled with a batch still out');
      }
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

    final Future<void> future = runZoned(start, zoneValues: {_Call: call});
    settling.add(future.then((_) => check(true), onError: (_) => check(false)));
    return future;
  }
}

Future<List<String>> _run(final int seed) async {
  final _Run run = _Run(seed);
  final Context context = Context.create(
      MutableClock(anchor + 10),
      ContextConfig.create()
        ..setPublishDelay(run.timers ? 0 : -1)
        ..setUnit(unitType, uid),
      Completer()
        ..complete(ContextData(experiments: [
          for (int i = 0; i < experiments; ++i)
            switchback(i + 1, 'e$i', 2, hour),
          for (int i = 0; i < covered; ++i)
            asUnit(switchback(100 + i, 'hx$i', 2, hour))..holdoutIds = [200 + i]
        ], holdouts: [
          for (int i = 0; i < covered; ++i)
            ContextHoldout(
                id: 200 + i,
                name: 'hold$i',
                unitType: unitType,
                iteration: 1,
                seedHi: 1,
                seedLo: 2,
                split: [0.0, 1.0],
                holdoutType: 'full')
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
    for (int seed = 0; seed < 4000; ++seed) {
      final List<String> problems = await _run(seed)
          .timeout(const Duration(seconds: 5), onTimeout: () => ['hangs']);
      expect(problems, isEmpty, reason: 'seed $seed');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
