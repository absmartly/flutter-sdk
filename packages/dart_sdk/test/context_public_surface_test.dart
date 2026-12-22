// The public surface of Context is that of the Java and JavaScript SDKs: an
// app cannot hook into the steps of a read.
import 'dart:async';

import 'package:absmartly_dart/src/audience_matcher.dart';
import 'package:absmartly_dart/src/context.dart';
import 'package:absmartly_dart/src/context_config.dart';
import 'package:absmartly_dart/src/context_data_provider.dart';
import 'package:absmartly_dart/src/context_publisher.dart';
import 'package:absmartly_dart/src/default_audience_deserializer.dart';
import 'package:absmartly_dart/src/default_variable_parser.dart';
import 'package:absmartly_dart/src/java/time/clock.dart';
import 'package:absmartly_dart/src/json/context_data.dart';
import 'package:absmartly_dart/src/json/publish_event.dart';
import 'package:test/test.dart';

class _NoPublisher implements ContextPublisher {
  @override
  Completer<void> publish(Context context, PublishEvent event) =>
      Completer<void>()..complete();
}

class _NoProvider implements ContextDataProvider {
  @override
  Completer<ContextData> getContextData() => Completer<ContextData>();
}

// Declares the names of the SDK's lookup steps, public and private.
class _Fake implements Context {
  final List<String> hooked = [];

  dynamic getExperiment(String name) => hooked.add('getExperiment');
  dynamic getAssignment(String name) => hooked.add('getAssignment');
  // ignore: unused_element
  dynamic _getAssignment(String name, int? now) => hooked.add('_getAssignment');
  // ignore: unused_element
  dynamic _exposedAssignment(String name) => hooked.add('_exposedAssignment');

  @override
  int getTreatment(String experimentName) => 1;
  @override
  Map<String, List<String>> getVariableKeys() => {
        'price': ['exp'],
        'unset': ['exp'],
        'other': ['another'],
        'shared': ['another', 'exp'],
      };
  @override
  dynamic peekVariableValue(String key, dynamic defaultValue) =>
      const {'price': 20, 'shared': 'of another'}[key] ?? defaultValue;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('Context exposes no step of a read', () async {
    final Context context = Context.create(
        Clock.fixed(0),
        ContextConfig.create()..setPublishDelay(-1),
        Completer<ContextData>()..complete(ContextData()),
        _NoProvider(),
        _NoPublisher(),
        DefaultVariableParser(),
        AudienceMatcher(DefaultAudienceDeserializer()),
        null);
    await context.waitUntilReady();
    final dynamic untyped = context;
    final Map<String, dynamic Function()> removed = {
      'queueExposure': () => untyped.queueExposure(null),
      'getExperiment': () => untyped.getExperiment('exp'),
      'getVariableExperiments': () => untyped.getVariableExperiments('key'),
      'getAssignment': () => untyped.getAssignment('exp'),
      'getVariableAssignment': () => untyped.getVariableAssignment('key'),
      'getUnitHash': () => untyped.getUnitHash('user_id', 'u'),
      'setData': () => untyped.setData(ContextData()),
      'index_': () => untyped.index_,
      'assignmentCache_': () => untyped.assignmentCache_,
    };
    removed.forEach((name, call) {
      expect(call, throwsNoSuchMethodError, reason: name);
    });
  });

  test('a class that implements Context is read through its public members',
      () {
    final context = _Fake();
    final treatment = exposedTreatmentWithVariables(context, 'exp');
    expect(treatment.key, 1);
    expect(treatment.value, {'price': 20});
    expect(context.hooked, isEmpty);
  });
}
