// Every serial sequence of unit, pre-anchor, scheduled and hidden reads of one
// name, each optionally installing data inside its lookup, against a model of
// which reads expose. No lookup reads the context, so no read is nested.
import 'dart:async';

import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_event_logger.dart';
import 'package:absmartly_dart/src/context_publisher.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/experiment.dart';
import 'package:test/test.dart';

import 'switchback_test_support.dart';

enum Read { unit, preAnchor, scheduled, nextPeriod, hidden }

enum Install { none, equivalent, replace, flip, remove }

// Where a step's install happens: inside the lookup of its getTreatment, inside
// that of a peekTreatment made first, or before its read.
enum Timing { inLookup, inPeek, before }

enum Kind { switchback, unit, absent }

class Step {
  const Step(this.read, [this.install = Install.none]);

  final Read read;
  final Install install;

  @override
  String toString() =>
      install == Install.none ? read.name : '${read.name}+${install.name}';
}

const int servedUnitId = 5;
const int servedSwitchbackId = 6;

class _Lookup extends Context {
  _Lookup(
      Clock clock,
      ContextConfig config,
      ContextData data,
      ContextDataProvider provider,
      ContextPublisher publisher,
      ContextEventLogger logger)
      : super(
            clock,
            config,
            Completer<ContextData>()..complete(data),
            provider,
            publisher,
            DefaultVariableParser(),
            AudienceMatcher(DefaultAudienceDeserializer()),
            logger);

  late ExperimentVariables? Function(ExperimentVariables? Function() lookUp)
      lookup;

  @override
  ExperimentVariables? getExperiment(String experimentName) =>
      lookup(() => super.getExperiment(experimentName));
}

// The installed definition: its kind, and an id unique to each replacement.
class Installed {
  Installed(this.kind, this.id);

  final Kind kind;
  final int id;

  Installed after(Install install) {
    switch (install) {
      case Install.none:
      case Install.equivalent:
        return this;
      case Install.replace:
        return kind == Kind.absent ? this : Installed(kind, id + 1);
      case Install.flip:
        return Installed(
            kind == Kind.switchback ? Kind.unit : Kind.switchback, id + 1);
      case Install.remove:
        return kind == Kind.absent ? this : Installed(Kind.absent, id + 1);
    }
  }

  ContextData get data => dataOf([
        if (kind == Kind.switchback) switchbackOf(id),
        if (kind == Kind.unit) unitOf(id)
      ]);
}

Experiment switchbackOf(int id) => sb(2, hour)
  ..id = id
  ..fullOnVariant = 1;

Experiment unitOf(int id) => asUnit(sb(2, hour))
  ..id = id
  ..fullOnVariant = 1;

ExperimentVariables served(Experiment experiment) => ExperimentVariables()
  ..data = experiment
  ..variables = [
    {'sb.arm': 0},
    {'sb.arm': 1}
  ];

// Which reads expose, and under which id:
// - a decision is exposed once while the installed definition is the same,
//   an equivalent install included;
// - a hidden interval exposes one fallback, and a visible read ends it;
// - a changed installed definition exposes every decision afresh, but a read
//   whose own lookup changed it keeps an exposed decision of the unit served;
// - an overridden unit decision outlives a change, and serves the name once
//   nothing is installed, as in 2.x.
class Model {
  Model(this.installed, {required this.overridden, required this.timing});

  Installed installed;
  final bool overridden;
  final Timing timing;
  int? unit;
  final Set<Read> switchback = {};
  bool hidden = false;

  int? read(Step step) {
    final Installed next = installed.after(step.install);
    final bool changed = next.id != installed.id;
    installed = next;
    final int? unitBefore = unit;
    if (changed) {
      switchback.clear();
      hidden = false;
      if (!overridden) {
        unit = null;
      }
    }
    final int? kept = timing == Timing.before ? unit : unitBefore;
    switch (step.read) {
      case Read.hidden:
        if (overridden && unit != null && next.kind == Kind.absent) {
          return null;
        }
        final bool exposes = !hidden;
        hidden = true;
        return exposes ? 0 : null;
      case Read.unit:
        hidden = false;
        final int id = next.kind == Kind.unit ? next.id : servedUnitId;
        final bool exposes = overridden ? kept == null : kept != id;
        unit = id;
        return exposes ? id : null;
      case Read.preAnchor:
      case Read.scheduled:
      case Read.nextPeriod:
        hidden = false;
        if (!switchback.add(step.read)) {
          return null;
        }
        return next.kind == Kind.switchback ? next.id : servedSwitchbackId;
    }
  }
}

Future<String?> mismatch(
    Kind kind, bool overridden, Timing timing, List<Step> steps) async {
  final Harness h = Harness(now: anchor - 1);
  final Experiment servedUnit = unitOf(servedUnitId);
  final Experiment servedSwitchback = switchbackOf(servedSwitchbackId);
  Installed installed = Installed(kind, 100);
  late _Lookup context;
  await h.create(installed.data,
      subclass: (clock, config, data, provider, publisher, logger) =>
          context = _Lookup(clock, config, data, provider, publisher, logger));
  if (overridden) {
    context.setOverride('exp_sb', 1);
  }
  final Model model = Model(installed, overridden: overridden, timing: timing);
  final List<int?> expected = [];
  final List<int?> actual = [];
  for (final Step step in steps) {
    switch (step.read) {
      case Read.preAnchor:
        h.clock.now = anchor - 1;
        break;
      case Read.scheduled:
        h.clock.now = anchor + 10;
        break;
      case Read.nextPeriod:
        h.clock.now = anchor + hour + 10;
        break;
      case Read.unit:
      case Read.hidden:
        break;
    }
    void install() {
      installed = installed.after(step.install);
      context.setData(installed.data);
    }

    bool pending = step.install != Install.none;
    if (pending && timing == Timing.before) {
      pending = false;
      install();
    }
    context.lookup = (lookUp) {
      if (pending) {
        pending = false;
        install();
      }
      switch (step.read) {
        case Read.hidden:
          return null;
        case Read.unit:
          return installed.kind == Kind.unit ? lookUp() : served(servedUnit);
        case Read.preAnchor:
        case Read.scheduled:
        case Read.nextPeriod:
          return installed.kind == Kind.switchback
              ? lookUp()
              : served(servedSwitchback);
      }
    };
    expected.add(model.read(step));
    h.capture.exposures.clear();
    if (timing == Timing.inPeek) {
      context.peekTreatment('exp_sb');
      expect(h.capture.exposures, isEmpty);
    }
    context.getTreatment('exp_sb');
    actual.add(h.capture.exposures.isEmpty
        ? null
        : h.capture.exposures.map((e) => e.id).single);
  }
  return '$expected' == '$actual'
      ? null
      : '$steps\n  expected $expected\n    actual $actual';
}

Iterable<List<Step>> sequences(List<Step> alphabet, int length) sync* {
  if (length == 0) {
    yield const [];
    return;
  }
  for (final List<Step> head in sequences(alphabet, length - 1)) {
    for (final Step step in alphabet) {
      yield [...head, step];
    }
  }
}

void main() {
  const List<Read> switchbackReads = [
    Read.preAnchor,
    Read.scheduled,
    Read.nextPeriod
  ];
  final List<Step> reads = [for (final read in Read.values) Step(read)];
  final List<Step> all = [
    for (final read in Read.values)
      for (final install in Install.values) Step(read, install)
  ];
  // A name that was never a switchback's keeps the one 2.x slot, so the other
  // tables start by serving one under it.
  Iterable<List<Step>> served(Kind kind, Iterable<List<Step>> sequences) sync* {
    for (final List<Step> sequence in sequences) {
      yield [
        if (kind != Kind.switchback) const Step(Read.preAnchor),
        ...sequence
      ];
    }
  }

  // One read in the 2.x slot, a read that makes the name a switchback's by
  // serving or installing one, then any two reads.
  Iterable<List<Step>> becoming() sync* {
    for (final Read first in [Read.unit, Read.hidden]) {
      for (final Step second in [
        for (final Read read in switchbackReads) Step(read),
        for (final Read read in Read.values) Step(read, Install.flip)
      ]) {
        for (final List<Step> rest in sequences(reads, 2)) {
          yield [Step(first), second, ...rest];
        }
      }
    }
  }

  for (final Kind kind in Kind.values) {
    final Map<String, Iterable<List<Step>>> tables = {
      'three reads, any install': served(kind, sequences(all, 3)),
      'five reads, no install': served(kind, sequences(reads, 5)),
      if (kind != Kind.switchback) 'becoming a switchback': becoming(),
    };
    for (final String table in tables.keys) {
      for (final bool overridden in [false, true]) {
        for (final Timing timing in Timing.values) {
          test(
              'serial transitions expose once (${kind.name} installed, $table'
              '${overridden ? ', overridden' : ''}'
              ', installs ${timing.name})', () async {
            final List<String> failures = [];
            int count = 0;
            for (final List<Step> steps in tables[table]!) {
              ++count;
              final String? failure =
                  await mismatch(kind, overridden, timing, steps);
              if (failure != null) {
                failures.add(failure);
              }
            }
            expect(failures.length, 0,
                reason: '${failures.length} of $count sequences differ:\n'
                    '${failures.take(5).join('\n')}');
          });
        }
      }
    }
  }
}
