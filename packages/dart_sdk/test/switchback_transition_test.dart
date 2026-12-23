// Every sequence of reads of one name, before its switchback's anchor and in
// two periods, each optionally after a refresh, against a model of which reads
// expose.
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/experiment.dart';
import 'package:test/test.dart';

import 'switchback_test_support.dart';

// The slot a switchback read uses: -1 before the anchor, else the period.
const List<int> slots = [-1, 0, 1];

// [Install.restore] installs again the definition the last change replaced, so
// runs of it alternate two definitions.
enum Install { none, equivalent, replace, flip, remove, restore }

enum Kind { switchback, unit, absent }

class Step {
  const Step(this.slot, this.install);

  final int slot;
  final Install install;

  @override
  String toString() => '$slot${install == Install.none ? '' : install.name}';
}

// The installed definition: its kind and id, how many changes came before it,
// and the definition the last one replaced.
class Installed {
  const Installed(this.kind, this.id, [this.changes = 0, this.replaced]);

  final Kind kind;
  final int id;
  final int changes;
  final Installed? replaced;

  Installed _to(Kind kind, int id) => Installed(kind, id, changes + 1, this);

  Installed after(Install install) {
    switch (install) {
      case Install.none:
      case Install.equivalent:
        return this;
      case Install.replace:
        return kind == Kind.absent ? this : _to(kind, 101 + changes);
      case Install.flip:
        return _to(kind == Kind.switchback ? Kind.unit : Kind.switchback,
            101 + changes);
      case Install.remove:
        return kind == Kind.absent ? this : _to(Kind.absent, 0);
      case Install.restore:
        final Installed? before = replaced;
        return before == null ? this : _to(before.kind, before.id);
    }
  }

  ContextData get data {
    final Experiment experiment = sb(2, hour)
      ..id = id
      ..fullOnVariant = 1;
    return dataOf([
      if (kind == Kind.switchback) experiment,
      if (kind == Kind.unit) asUnit(experiment)
    ]);
  }
}

// A decision is compared with the installed definition when it is read, not
// when a refresh installs one, as in java-sdk and javascript-sdk:
// - a switchback exposes once per slot, and a changed one starts afresh;
// - a unit decision is exposed again when its definition differs from the one
//   it was made with, unless overridden: an override outlives a change;
// - with nothing installed, the overridden decision of a unit serves the name,
//   and anything else is one control exposure;
// - a unit decision does not outlive a switchback of that name that was read.
class Model {
  Model(this.installed, {required this.overridden});

  Installed installed;
  final bool overridden;
  final Set<int> exposed = {};
  int? unit;

  int? read(Step step) {
    final Installed next = installed.after(step.install);
    if (next.changes != installed.changes) {
      if (exposed.isNotEmpty) {
        unit = null;
      }
      exposed.clear();
    }
    installed = next;
    if (next.kind == Kind.switchback) {
      return exposed.add(step.slot) ? next.id : null;
    }
    final int id = next.kind == Kind.unit ? next.id : 0;
    final bool exposes = overridden ? unit == null : unit != id;
    unit ??= id;
    if (exposes) {
      unit = id;
    }
    return exposes ? id : null;
  }
}

Future<String?> mismatch(Kind kind, bool overridden, List<Step> steps) async {
  final Harness h = Harness(now: anchor - 1);
  Installed installed = Installed(kind, 100);
  final Context context = await h.create(installed.data);
  if (overridden) {
    context.setOverride('exp_sb', 1);
  }
  final Model model = Model(installed, overridden: overridden);
  final List<int?> expected = [];
  final List<int?> actual = [];
  for (final Step step in steps) {
    h.clock.now = step.slot < 0 ? anchor - 1 : anchor + step.slot * hour + 10;
    if (step.install != Install.none) {
      installed = installed.after(step.install);
      h.dataProvider.next = installed.data;
      await context.refresh();
    }
    expected.add(model.read(step));
    h.capture.exposures.clear();
    context.peekTreatment('exp_sb');
    expect(h.capture.exposures, isEmpty);
    context.getTreatment('exp_sb');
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
  final List<Step> all = [
    for (final int slot in slots)
      for (final Install install in Install.values) Step(slot, install)
  ];
  // One slot, so that longer runs of installs stay affordable.
  final List<Step> installs = [
    for (final Install install in Install.values) Step(0, install)
  ];
  for (final Kind kind in Kind.values) {
    for (final bool overridden in [false, true]) {
      test(
          'serial reads and refreshes expose once '
          '(${kind.name} installed${overridden ? ', overridden' : ''})',
          () async {
        final List<String> failures = [];
        for (final List<Step> steps in [
          ...sequences(all, 3),
          ...sequences(installs, 5)
        ]) {
          final String? failure = await mismatch(kind, overridden, steps);
          if (failure != null) {
            failures.add(failure);
          }
        }
        expect(failures.length, 0, reason: failures.take(5).join('\n'));
      });
    }
  }
}
