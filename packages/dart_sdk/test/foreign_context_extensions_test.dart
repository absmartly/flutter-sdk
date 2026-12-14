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
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  test('the extensions delegate to a foreign Context', () async {
    final context = _ForeignContext();
    expect(context.isFinalized(), isTrue);
    expect(context.isFinalizing(), isFalse);
    context.setUnitValues({'user_id': 'u1', 'store_id': 7});
    await context.finalize();
    expect(context.units, {'user_id': 'u1', 'store_id': '7'});
    expect(context.calls,
        ['isClosed', 'isClosing', 'setUnit', 'setUnit', 'close']);
  });
}
