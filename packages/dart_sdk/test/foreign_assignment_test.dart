// A Context subclass may return an Assignment that implements it in another
// library: reads use its public members only, as in 2.x, so peeks and reads
// of an already-exposed one return its variant and variables. No dart:io, so
// it also runs compiled to JavaScript.
import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:test/test.dart';

import 'switchback_test_support.dart';

class _ExternalAssignment implements Assignment {
  @override
  int variant = 7;
  @override
  Map<String, dynamic> variables = {'sb.arm': 7};
  @override
  bool exposed = true;
  @override
  bool assigned = true;
  @override
  bool overridden = false;
  @override
  String name = 'exp_sb';
  @override
  String? unitType = 'user_id';

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _ExternalAssignmentContext extends Context {
  _ExternalAssignmentContext(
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

  final Assignment external = _ExternalAssignment();

  @override
  Assignment getAssignment(String experimentName) {
    super.getAssignment(experimentName);
    return external;
  }
}

void main() {
  test('refresh retains an external overridden cached assignment', () async {
    final h = Harness();
    final context = await h.create(dataOf([asUnit(sb(2, hour))]));
    final assignment = _ExternalAssignment()..overridden = true;
    context.assignmentCache_['exp_sb'] = assignment;

    await h.refreshTo(context, [asUnit(sb(2, hour))]);

    expect(context.assignmentCache_['exp_sb'], same(assignment));
  });

  test('an exposed external override remains readable after refresh', () async {
    final h = Harness();
    final context = await h.create(dataOf([asUnit(sb(2, hour))]));
    final assignment = _ExternalAssignment()
      ..name = 'missing'
      ..overridden = true;
    context.setOverride('missing', 7);
    context.assignmentCache_['missing'] = assignment;
    await h.refreshTo(context, [asUnit(sb(2, hour))]);

    expect(context.getTreatment('missing'), 7);
    expect(context.assignmentCache_['missing'], same(assignment));
    expect(context.getPendingCount(), 0);
  });

  test('retiring a switchback keeps an exposed external override', () async {
    final h = Harness();
    final context = await h.create(dataOf([sb(2, hour)]));
    h.clock.now = anchor + 10;
    context.getTreatment('exp_sb');
    expect(await h.publishExposures(context), hasLength(1));
    expect(context.assignmentCache_, hasLength(1));
    expect(context.assignmentCache_.containsKey('exp_sb'), isFalse);

    final assignment = _ExternalAssignment()..overridden = true;
    context.setOverride('exp_sb', assignment.variant);
    context.assignmentCache_['exp_sb'] = assignment;

    await h.refreshTo(context, []);

    expect(context.getTreatment('exp_sb'), 7);
    expect(await h.publishExposures(context), isEmpty);
    expect(context.assignmentCache_, hasLength(1));
    expect(context.assignmentCache_['exp_sb'], same(assignment));
  });

  test('retiring a pre-anchor switchback clears its slot', () async {
    final h = Harness(now: anchor - 1);
    final context = await h.create(dataOf([sb(2, hour)]));
    context.setOverride('exp_sb', 1);
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), hasLength(1));
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);

    await h.refreshTo(context, []);
    await h.refreshTo(context, [sb(2, hour)]);

    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), hasLength(1));
    expect(context.assignmentCache_, isEmpty);
  });

  test('a pre-anchor switchback leaves an external override in place',
      () async {
    final h = Harness(now: anchor - 1);
    final context = await h.create(dataOf([sb(2, hour)..fullOnVariant = 1]));
    final assignment = _ExternalAssignment()..overridden = true;
    context.assignmentCache_['exp_sb'] = assignment;

    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), hasLength(1));
    expect(context.getTreatment('exp_sb'), 1);
    expect(await h.publishExposures(context), isEmpty);
    expect(context.assignmentCache_['exp_sb'], same(assignment));

    await h.refreshTo(context, []);
    context.setOverride('exp_sb', assignment.variant);
    expect(context.getTreatment('exp_sb'), 7);
    expect(await h.publishExposures(context), isEmpty);
    expect(context.assignmentCache_['exp_sb'], same(assignment));
  });

  test('a name that becomes a switchback keeps an external assignment',
      () async {
    final h = Harness();
    final context = await h.create(dataOf([]));
    final assignment = _ExternalAssignment()
      ..unitType = null
      ..overridden = true;
    context.assignmentCache_['exp_sb'] = assignment;
    await h.refreshTo(context, [sb(2, hour)]);
    expect(context.assignmentCache_['exp_sb'], same(assignment));
  });

  test('adding an unrelated unit preserves external cached assignments',
      () async {
    final h = Harness();
    final context = await h.create(dataOf([asUnit(sb(2, hour))]));
    final assignment = _ExternalAssignment()..overridden = true;
    context.assignmentCache_['exp_sb'] = assignment;

    context.setUnit('extra', 'user-42');

    expect(context.getUnit('extra'), 'user-42');
    expect(context.assignmentCache_['exp_sb'], same(assignment));
  });

  for (final switchback in [false, true]) {
    test(
        'reads return an external, already-exposed assignment '
        '(${switchback ? 'switchback' : 'unit experiment'})', () async {
      final h = Harness();
      final experiment = sb(2, hour);
      final context = await h.create(
          dataOf([switchback ? experiment : asUnit(experiment)]),
          subclass: (clock, config, data, provider, publisher, logger) =>
              _ExternalAssignmentContext(
                  clock, config, data, provider, publisher, logger));
      h.clock.now = anchor + 10;
      expect(context.peekTreatment('exp_sb'), 7);
      expect(context.peekVariableValue('sb.arm', -1), 7);
      expect(context.getTreatment('exp_sb'), 7);
      expect(context.getVariableValue('sb.arm', -1), 7);
      expect(context.getPendingCount(), 0);
    });
  }

  for (final change in ['removed', 'replaced']) {
    test(
        'a $change pre-anchor switchback leaves a caller entry whose name matches its slot',
        () async {
      final h = Harness(now: anchor - 1);
      final context = await h.create(dataOf([sb(2, hour)]));
      context.getTreatment('exp_sb');
      const name = 'exp_sb\u001funscheduled';
      final own = Assignment()
        ..name = name
        ..overridden = true
        ..variant = 1;
      context.assignmentCache_[name] = own;
      await h.refreshTo(context, change == 'removed' ? [] : [sb(2, day)]);
      context.getTreatment('exp_sb');
      expect(context.assignmentCache_[name], same(own));
    });
  }
}
