import 'package:absmartly_sdk/absmartly.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('full API exposes ContextDataHoldouts', () {
    final data = ContextData();
    expect(ContextDataHoldouts(data).holdouts, isEmpty);
  });
}
