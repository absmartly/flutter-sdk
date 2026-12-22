// Every serial sequence of unit, pre-anchor, scheduled and hidden reads of one
// name, each optionally installing data inside its lookup, against a model of
// which reads expose. No lookup reads the context, so no read is nested.
import 'dart:async';
import 'dart:math';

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

enum Read {
  unit,
  preAnchor,
  scheduled,
  nextPeriod,
  hidden,
  // The switchback installed first, kept by the lookup, whatever is installed
  // now; and another switchback the lookup serves.
  heldPreAnchor,
  heldScheduled,
  otherPreAnchor,
  otherScheduled
}

enum Install { none, equivalent, replace, flip, remove }

// Where a step's install happens: inside the lookup of its getTreatment, inside
// that of a peekTreatment made first, or before its read.
enum Timing { inLookup, inPeek, before }

enum Kind { switchback, unit, absent }

// How the app answers a read: from a getExperiment override, with
// definitions carrying the name read or another name two reads share, or by
// replacing index_ of a plain Context.
enum Source { lookup, sharedName, plainIndex }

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
const int otherSwitchbackId = 7;
// The id installed first; each replacement takes the next one.
const int firstId = 100;
// A second name, whose switchback nothing else changes.
const String otherName = 'exp_other';
const int otherNameId = 8;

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
  ExperimentVariables? Function()? otherLookup;

  @override
  ExperimentVariables? getExperiment(String experimentName) =>
      experimentName == otherName
          ? otherLookup!()
          : lookup(() => super.getExperiment(experimentName));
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
// - a name holds the slots of one switchback: reading another definition of it
//   starts afresh, and what the replaced one exposed before the change is
//   exposed again once anything else was read;
// - an overridden unit decision outlives a change, and serves the name once
//   nothing is installed, as in 2.x.
int? switchbackId(Read read, Installed installed) {
  switch (read) {
    case Read.unit:
    case Read.hidden:
      return null;
    case Read.preAnchor:
    case Read.scheduled:
    case Read.nextPeriod:
      return installed.kind == Kind.switchback
          ? installed.id
          : servedSwitchbackId;
    case Read.heldPreAnchor:
    case Read.heldScheduled:
      return firstId;
    case Read.otherPreAnchor:
    case Read.otherScheduled:
      return otherSwitchbackId;
  }
}

// -1 before the anchor, otherwise the period.
int slotOf(Read read) {
  switch (read) {
    case Read.preAnchor:
    case Read.heldPreAnchor:
    case Read.otherPreAnchor:
      return -1;
    case Read.nextPeriod:
      return 1;
    default:
      return 0;
  }
}

class Model {
  Model(this.installed,
      {required this.overridden, required this.timing, required this.copies});

  Installed installed;
  final bool overridden;
  final Timing timing;
  // Whether the lookup rebuilds the definition it kept on every read.
  final bool copies;
  int? unit;
  // The switchback the slots belong to, the install a served one was read
  // under, and the slots exposed.
  int? epoch;
  int epochInstall = 0;
  final Set<int> slots = {};
  // Those of [slots] exposed before the installed definition changed.
  final Set<int> stale = {};
  bool hidden = false;

  int? read(Step step) {
    final Installed next = installed.after(step.install);
    final bool changed = next.id != installed.id;
    final int previous = installed.id;
    installed = next;
    final int? unitBefore = unit;
    if (changed) {
      hidden = false;
      stale.addAll(slots);
      if (next.kind == Kind.absent) {
        epoch = null;
      }
      if (!overridden) {
        unit = null;
      }
    }
    final int? definition = switchbackId(step.read, next);
    if (definition == null) {
      slots.removeAll(stale);
      stale.clear();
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
      default:
        hidden = false;
        // A served definition belongs to the install it is served over. A
        // rebuilt copy of the installed one is the installed one, also for the
        // lookup that replaces it.
        final bool copied = copies && definition != next.id;
        if (copied &&
            changed &&
            timing == Timing.inLookup &&
            definition == previous &&
            epoch == definition &&
            epochInstall == 0 &&
            slots.contains(slotOf(step.read))) {
          return null;
        }
        final int under = definition! >= firstId && !copied ? 0 : next.id;
        if (epoch != definition || epochInstall != under) {
          epoch = definition;
          epochInstall = under;
          slots.clear();
          stale.clear();
        }
        return slots.add(slotOf(step.read)) ? definition : null;
    }
  }
}

Future<String?> mismatch(
    Kind kind, bool overridden, Timing timing, List<Step> steps,
    {required bool copies, required Source source}) async {
  final Harness h = Harness(now: anchor - 1);
  final Experiment servedUnit = unitOf(servedUnitId);
  final Experiment servedSwitchback = switchbackOf(servedSwitchbackId);
  final Experiment otherSwitchback = switchbackOf(otherSwitchbackId);
  Installed installed = Installed(kind, firstId);
  final bool plain = source == Source.plainIndex;
  _Lookup? overriding;
  final Context context = await h.create(installed.data,
      subclass: plain
          ? null
          : (clock, config, data, provider, publisher, logger) => overriding =
              _Lookup(clock, config, data, provider, publisher, logger));
  final Experiment onOtherName = switchbackOf(otherNameId);
  final Set<int> otherSlots = {};
  if (source == Source.sharedName) {
    for (final Experiment experiment in [
      servedSwitchback,
      otherSwitchback,
      onOtherName
    ]) {
      experiment.name = 'exp_shared';
    }
    overriding!.otherLookup = () => served(onOtherName);
  }
  if (overridden) {
    context.setOverride('exp_sb', 1);
  }
  final ExperimentVariables? held = context.index_['exp_sb'];
  final Model model =
      Model(installed, overridden: overridden, timing: timing, copies: copies);
  final List<int?> expected = [];
  final List<int?> actual = [];
  for (final Step step in steps) {
    if (switchbackId(step.read, installed) != null) {
      final int slot = slotOf(step.read);
      h.clock.now = slot < 0 ? anchor - 1 : anchor + slot * hour + 10;
    }
    void install() {
      installed = installed.after(step.install);
      context.setData(installed.data);
    }

    void Function()? restore;
    bool pending = step.install != Install.none;
    if (pending && timing == Timing.before) {
      pending = false;
      install();
    }
    ExperimentVariables? answer(ExperimentVariables? Function() lookUp) {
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
        case Read.heldPreAnchor:
        case Read.heldScheduled:
          return copies ? served(Experiment.fromMap(held!.data.toMap())) : held;
        case Read.otherPreAnchor:
        case Read.otherScheduled:
          return served(otherSwitchback);
      }
    }

    if (plain) {
      final Map<String, ExperimentVariables> index = context.index_;
      final ExperimentVariables? installedNow = index['exp_sb'];
      final ExperimentVariables? answered = answer(() => installedNow);
      if (!identical(answered, installedNow)) {
        context.index_ = {if (answered != null) 'exp_sb': answered};
      }
      restore = () => context.index_ = index;
    } else {
      overriding!.lookup = answer;
    }
    if (source == Source.sharedName) {
      h.capture.exposures.clear();
      context.getTreatment(otherName);
      final int now = h.clock.now;
      final int slot = now < anchor ? -1 : (now - anchor) ~/ hour;
      expect(h.capture.exposures.map((e) => e.id),
          otherSlots.add(slot) ? [otherNameId] : isEmpty,
          reason: '$otherName before $step in $steps');
    }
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
    restore?.call();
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
  const List<Read> oneOfEach = [Read.unit, ...switchbackReads, Read.hidden];
  List<Step> stepsOf(List<Read> reads, [List<Install>? installs]) => [
        for (final read in reads)
          for (final install in installs ?? [Install.none]) Step(read, install)
      ];
  final List<Step> reads = stepsOf(oneOfEach);
  final List<Step> all = stepsOf(oneOfEach, Install.values);
  // Two switchbacks under one name, one of them possibly replaced.
  final List<Step> several = stepsOf([
    Read.unit,
    Read.preAnchor,
    Read.scheduled,
    Read.hidden,
    Read.heldPreAnchor,
    Read.heldScheduled,
    Read.otherPreAnchor,
    Read.otherScheduled
  ], [
    Install.none,
    Install.replace,
    Install.flip
  ]);
  final List<Step> kept = [
    ...stepsOf([Read.unit, Read.hidden, Read.preAnchor]),
    ...stepsOf([Read.heldPreAnchor, Read.heldScheduled],
        [Install.none, Install.replace])
  ];
  // Two periods and the pre-anchor slot are all a name holds, so the walks
  // never evict one.
  final List<Step> any = stepsOf(Read.values, Install.values);
  Iterable<List<Step>> walks(int count, int length) sync* {
    final Random random = Random(36);
    for (int i = 0; i < count; ++i) {
      yield [
        for (int j = 0; j < length; ++j)
          // Mostly plain reads, so that something is left to deduplicate.
          random.nextInt(3) == 0
              ? any[random.nextInt(any.length)]
              : Step(Read.values[random.nextInt(Read.values.length)])
      ];
    }
  }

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
  // serving or installing one, then any reads, a unit installed again included.
  Iterable<List<Step>> becoming([int length = 4]) sync* {
    for (final Read first in [Read.unit, Read.hidden]) {
      for (final Step second in [
        for (final Read read in switchbackReads) Step(read),
        ...stepsOf(oneOfEach, [Install.flip])
      ]) {
        for (final List<Step> rest in sequences(
            [...reads, const Step(Read.unit, Install.flip)], length - 2)) {
          yield [Step(first), second, ...rest];
        }
      }
    }
  }

  for (final Kind kind in Kind.values) {
    for (final Source source in [Source.sharedName, Source.plainIndex]) {
      for (final bool overridden in [false, true]) {
        test(
            'serial transitions expose once (${kind.name} installed, '
            '${source.name}${overridden ? ', overridden' : ''})', () async {
          final List<String> failures = [];
          for (final List<Step> steps in [
            ...served(kind, sequences(all, 2)),
            ...served(kind, sequences(reads, 4)),
            if (kind == Kind.switchback) ...walks(3000, 12) else ...becoming(5)
          ]) {
            final String? failure = await mismatch(
                kind, overridden, Timing.before, steps,
                copies: false, source: source);
            if (failure != null) {
              failures.add(failure);
            }
          }
          expect(failures.length, 0, reason: failures.take(5).join('\n'));
        });
      }
    }
    final Map<String, Iterable<List<Step>>> tables = {
      'three reads, any install': served(kind, sequences(all, 3)),
      'five reads, no install': served(kind, sequences(reads, 5)),
      if (kind == Kind.switchback)
        for (final source in ['kept', 'rebuilt']) ...{
          'several switchbacks, $source': sequences(several, 3),
          'five reads around a replacement, $source': sequences(kept, 5),
          'long walks, $source': walks(4000, 12),
        }
      else
        'becoming a switchback': becoming(),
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
              final String? failure = await mismatch(
                  kind, overridden, timing, steps,
                  copies: table.endsWith('rebuilt'), source: Source.lookup);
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
