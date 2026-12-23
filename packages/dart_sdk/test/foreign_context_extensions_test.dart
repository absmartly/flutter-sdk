// The Context extensions work on a class that implements Context in another
// library, delegating to its public members as in 2.x. Public API only, so
// it also runs against 2.2.0 and compiled to JavaScript.
import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

class _ForeignContext implements Context {
  final Map<String, String> units = {};
  final List<String> calls = [];

  @override
  bool isClosed() {
    calls.add('isClosed');
    return true;
  }

  @override
  bool isClosing() {
    calls.add('isClosing');
    return false;
  }

  @override
  Future<void> close() {
    calls.add('close');
    return Future.value();
  }

  @override
  void setUnit(String unitType, Object uid) {
    calls.add('setUnit');
    units[unitType] = '$uid';
  }

  @override
  String? getUnit(String unitType) => units[unitType];

  @override
  Map<String, String> getUnits() => units;

  ContextData data = ContextData();

  @override
  ContextData getData() => data;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  test('custom fields are read from the data a foreign Context reports', () {
    final context = _ForeignContext();
    final experiment = Experiment.fromMap({
      'id': 1,
      'name': 'exp',
      'unitType': 'user_id',
      'iteration': 1,
      'seedHi': 0,
      'seedLo': 0,
      'trafficSeedHi': 0,
      'trafficSeedLo': 0,
      'fullOnVariant': 0,
      'variants': [],
      'split': [0.5, 0.5],
      'trafficSplit': [0, 1],
    })
      ..customFieldValues = [
        CustomFieldValue(name: 'text', value: 'hello', type: 'text'),
        CustomFieldValue(name: 'broken', value: '{', type: 'json'),
        CustomFieldValue(name: 'future', value: 'x', type: 'new-type'),
      ];
    context.data = ContextData(experiments: [experiment]);
    expect(context.getCustomFieldKeys(), {'text', 'broken', 'future'});
    expect(context.getCustomFieldValue('exp', 'text'), 'hello');
    expect(context.getCustomFieldValue('exp', 'broken'), isNull);
    expect(context.customFieldValue('exp', 'future'), isNull);
  });

  test('the extensions delegate to a foreign Context', () async {
    final context = _ForeignContext();
    expect(context.isFinalized(), isTrue);
    expect(context.isFinalizing(), isFalse);
    context.setUnitValues({'user_id': 'u1', 'store_id': 7});
    await context.finalize();
    expect(context.units, {'user_id': 'u1', 'store_id': '7'});
    expect(context.calls,
        ['isClosed', 'isClosing', 'setUnit', 'setUnit', 'close']);
    expect(context.readyError(), isNull);
  });

  test('unit values are those a foreign Context reports', () {
    final context = _ForeignContext()
      ..units.addAll({'user_id': 'u1', 'store_id': '7'});
    expect(context.getUnitValue('user_id'), 'u1');
    expect(context.getUnitValue('store_id'), '7');
    expect(context.getUnitValue('other'), isNull);
    expect(context.getUnitValues(), {'user_id': 'u1', 'store_id': '7'});

    // A copy, as for a context the SDK made.
    context.getUnitValues()['user_id'] = 'changed';
    expect(context.getUnitValue('user_id'), 'u1');
  });
}
