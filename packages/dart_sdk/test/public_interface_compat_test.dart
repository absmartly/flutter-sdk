import 'dart:async';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:absmartly_dart/src/internal/context_counters.dart';
import 'package:test/test.dart';

import 'client_test.mocks.dart';

// Every Dart class is also an interface. These classes implement Client and
// ClientConfig with exactly the members of the released absmartly_sdk 2.1.2,
// so this file stops compiling if either class gains a public member and
// breaks customer code that implements it.
class LegacyClient implements Client {
  @override
  Completer<ContextData> getContextData() =>
      Completer<ContextData>()..complete(ContextData());

  @override
  Completer<void> publish(PublishEvent event) => Completer<void>()..complete();

  @override
  String url_ = 'https://example.com/context';
  @override
  Map<String, String> query_ = const {};
  @override
  Map<String, String> headers_ = const {};
  @override
  HTTPClient httpClient_ = MockHTTPClient();

  @override
  ContextDataDeserializer? deserializer_;
  @override
  ContextEventSerializer? serializer_;
}

class LegacyClientConfig implements ClientConfig {
  @override
  String? getEndpoint() => endpoint_;
  @override
  ClientConfig setEndpoint(String endpoint) => this..endpoint_ = endpoint;
  @override
  String? getAPIKey() => apiKey_;
  @override
  ClientConfig setAPIKey(String apiKey) => this..apiKey_ = apiKey;
  @override
  String? getEnvironment() => environment_;
  @override
  ClientConfig setEnvironment(String environment) =>
      this..environment_ = environment;
  @override
  String? getApplication() => application_;
  @override
  ClientConfig setApplication(String application) =>
      this..application_ = application;
  @override
  ContextDataDeserializer getContextDataDeserializer() =>
      DefaultContextDataDeserializer();
  @override
  ClientConfig setContextDataDeserializer(
          ContextDataDeserializer deserializer) =>
      this..deserializer_ = deserializer;
  @override
  ContextEventSerializer getContextEventSerializer() =>
      DefaultContextEventSerializer();
  @override
  ClientConfig setContextEventSerializer(ContextEventSerializer serializer) =>
      this..serializer_ = serializer;

  @override
  String? endpoint_;
  @override
  String? apiKey_;
  @override
  String? environment_;
  @override
  String? application_;
  @override
  ContextDataDeserializer? deserializer_;
  @override
  ContextEventSerializer? serializer_;
}

// Public instance members of the published 2.1.2 models. Avoid noSuchMethod:
// a new interface member must cause a compile error in this test.
class LegacyExperiment implements Experiment {
  @override
  late int id;
  @override
  late String name;
  @override
  late String unitType;
  @override
  late int iteration;
  @override
  late int seedHi;
  @override
  late int seedLo;
  @override
  late List<double> split;
  @override
  late int trafficSeedHi;
  @override
  late int trafficSeedLo;
  @override
  late List<double> trafficSplit;
  @override
  late int fullOnVariant;
  @override
  late List<ExperimentApplication> applications;
  @override
  late List<ExperimentVariant> variants;
  @override
  late bool audienceStrict;
  @override
  late String? audience;
  @override
  Map<String, dynamic> toMap() => throw UnimplementedError();
}

class LegacyExposure implements Exposure {
  @override
  late int id;
  @override
  late String name;
  @override
  late String? unit;
  @override
  late int variant;
  @override
  late int exposedAt;
  @override
  late bool assigned;
  @override
  late bool eligible;
  @override
  late bool overridden;
  @override
  late bool fullOn;
  @override
  late bool custom;
  @override
  late bool audienceMismatch;
  @override
  Map<String, dynamic> toMap() => throw UnimplementedError();
}

class SubclassedClient extends Client {
  SubclassedClient(ClientConfig config) : super(config, MockHTTPClient());
}

final Map<String, dynamic> experimentMap = {
  'id': 1,
  'name': 'exp',
  'unitType': 'session_id',
  'iteration': 1,
  'seedHi': 0,
  'seedLo': 0,
  'split': [0.5, 0.5],
  'trafficSeedHi': 0,
  'trafficSeedLo': 0,
  'trafficSplit': [0.0, 1.0],
  'fullOnVariant': 0,
  'applications': [],
  'variants': [],
  'audienceStrict': false,
  'audience': null,
};

final Map<String, dynamic> exposureMap = {
  'id': 1,
  'name': 'exp',
  'unit': 'session_id',
  'variant': 1,
  'exposedAt': 1,
  'assigned': true,
  'eligible': true,
  'overridden': false,
  'fullOn': false,
  'custom': false,
  'audienceMismatch': false,
};

void main() {
  ClientConfig config() => ClientConfig()
      .setEndpoint('https://example.com')
      .setAPIKey('key')
      .setApplication('website')
      .setEnvironment('production');

  test('a customer Client implementation still creates contexts', () async {
    final sdk = ABSmartly(ABSmartlyConfig.create(client: LegacyClient()));
    final context = sdk.createContext(ContextConfig.create()
      ..setUnit('session_id', 'abc')
      ..setPublishDelay(-1)
      ..setRefreshInterval(0));
    await context.waitUntilReady();

    expect(context.isFailed(), isFalse);
    expect(LegacyClient().getApplication(), isNull);
    expect(LegacyClient().getEnvironment(), isNull);
    expect(LegacyClient().getAgent(), SdkVersion.agent);
  });

  test('a customer ClientConfig implementation configures a Client', () {
    final legacy = LegacyClientConfig()
      ..setEndpoint('https://example.com')
      ..setAPIKey('key')
      ..setApplication('website')
      ..setEnvironment('production')
      ..setApplicationVersion('7');
    final client = Client(legacy, MockHTTPClient());

    expect(client.headers_['X-Application-Version'], '7');
    expect(client.getApplicationVersion(), '7');
  });

  test('a Client subclass keeps the SDK metadata', () {
    final client = SubclassedClient(config());

    expect(client.getApplication(), 'website');
    expect(client.getEnvironment(), 'production');
    expect(client.getApplicationVersion(), '0');
    expect(client.headers_['X-Agent'], SdkVersion.agent);
  });

  test('a customer Experiment implementation keeps the 2.2 fields', () {
    final experiment = LegacyExperiment();
    expect(experiment.assignmentRules, isNull);
    expect(experiment.customFieldValues, isNull);

    experiment.assignmentRules = '{"rules":[]}';
    experiment.customFieldValues = [
      CustomFieldValue(name: 'region', value: 'EU', type: 'string'),
    ];

    expect(experiment.assignmentRules, '{"rules":[]}');
    expect(experiment.customFieldValues!.single.name, 'region');
    expect(LegacyExperiment().assignmentRules, isNull);
  });

  test('a customer Exposure implementation keeps ruleOverride', () {
    final exposure = LegacyExposure();
    expect(exposure.ruleOverride, isFalse);

    exposure.ruleOverride = true;

    expect(exposure.ruleOverride, isTrue);
    expect(LegacyExposure().ruleOverride, isFalse);
  });

  test('contexts are created after a 2.1 caller clears client_', () async {
    final sdk = ABSmartly(ABSmartlyConfig.create(client: LegacyClient()))
      ..client_ = null;
    final contextConfig = ContextConfig.create()
      ..setUnit('session_id', 'abc')
      ..setPublishDelay(-1)
      ..setRefreshInterval(0);

    final created = sdk.createContext(contextConfig);
    await created.waitUntilReady();
    expect(created.isFailed(), isFalse);

    final prefetched = sdk.createContextWith(contextConfig, ContextData());
    await prefetched.waitUntilReady();
    expect(prefetched.isFailed(), isFalse);
  });

  test('a customer model throws at most once, however often it is read', () {
    ContextCounters.reset();
    final exposure = LegacyExposure();
    exposure.ruleOverride = true;
    expect(exposure.ruleOverride, isTrue);
    expect(exposure.ruleOverride, isTrue);
    expect(ContextCounters.modelFieldProbes, 1);

    // Each accessor alone, used twice on a fresh object, probes the private
    // field once through the shared probe. One that probes on its own (a
    // per-access try/catch) records no probe and fails here. The switchback
    // getters share _fields and its setters _writableFields.
    final accessors = <String, void Function(Experiment)>{
      'assignmentRules read': (experiment) {
        expect(experiment.assignmentRules, isNull);
        expect(experiment.assignmentRules, isNull);
      },
      'assignmentRules write': (experiment) {
        experiment.assignmentRules = '{}';
        experiment.assignmentRules = '{}';
      },
      'customFieldValues read': (experiment) {
        expect(experiment.customFieldValues, isNull);
        expect(experiment.customFieldValues, isNull);
      },
      'customFieldValues write': (experiment) {
        experiment.customFieldValues = null;
        experiment.customFieldValues = null;
      },
      'holdoutIds read': (experiment) {
        expect(experiment.holdoutIds, isNull);
        expect(experiment.holdoutIds, isNull);
      },
      'holdoutIds write': (experiment) {
        experiment.holdoutIds = [1];
        experiment.holdoutIds = [1];
      },
      'holdoutType read': (experiment) {
        expect(experiment.holdoutType, isNull);
        expect(experiment.holdoutType, isNull);
      },
      'holdoutType write': (experiment) {
        experiment.holdoutType = 'full';
        experiment.holdoutType = 'full';
      },
      'switchback read': (experiment) {
        expect(experiment.randomizationType, isNull);
        expect(experiment.switchbackPeriodMs, isNull);
      },
      'switchback write': (experiment) {
        experiment.randomizationType = 'switchback';
        experiment.switchbackPeriodMs = 3600000;
      },
      'switchback write then read': (experiment) {
        experiment.randomizationType = 'switchback';
        expect(experiment.randomizationType, 'switchback');
        expect(experiment.switchbackPeriodMs, isNull);
      },
    };
    for (final entry in accessors.entries) {
      ContextCounters.reset();
      entry.value(LegacyExperiment());
      expect(ContextCounters.modelFieldProbes, 1, reason: entry.key);
    }
  });

  test('a model that fakes the SDK runtimeType cannot affect SDK models', () {
    for (final customerFirst in [true, false]) {
      final masquerading = _MasqueradingExperiment();
      final sdk = Experiment.fromMap({
        ...experimentMap,
        'assignmentRules': '{"rules":[]}',
      });
      if (customerFirst) {
        expect(masquerading.assignmentRules, isNull);
        expect(sdk.assignmentRules, '{"rules":[]}');
      } else {
        expect(sdk.assignmentRules, '{"rules":[]}');
        expect(masquerading.assignmentRules, isNull);
      }
      final exposure = _MasqueradingExposure();
      expect(exposure.ruleOverride, isFalse);
      expect(
          Exposure.fromMap({...exposureMap, 'ruleOverride': true}).ruleOverride,
          isTrue);
    }
  });
}

class _MasqueradingExperiment extends LegacyExperiment {
  @override
  Type get runtimeType => Experiment;
}

class _MasqueradingExposure extends LegacyExposure {
  @override
  Type get runtimeType => Exposure;
}
