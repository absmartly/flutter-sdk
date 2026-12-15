import 'package:collection/collection.dart';

import '../internal/whole_number.dart';

import 'experiment_variant.dart';
import 'experiment_application.dart';
import '../internal/context_counters.dart';

class CustomFieldValue {
  final String name;
  final String value;
  final String type;

  CustomFieldValue(
      {required this.name, required this.value, required this.type});

  factory CustomFieldValue.fromMap(Map<String, dynamic> data) {
    final name = data['name'];
    final value = data['value'];
    final type = data['type'];
    if (name is! String || value is! String || type is! String) {
      throw FormatException('Invalid customFieldValues entry: $data');
    }
    return CustomFieldValue(name: name, value: value, type: type);
  }

  Map<String, dynamic> toMap() {
    return {
      'name': name,
      'value': value,
      'type': type,
    };
  }
}

class Experiment {
  late int id;
  late String name;
  late String unitType;
  late int iteration;
  late int seedHi;
  late int seedLo;
  late List<double> split;
  late int trafficSeedHi;
  late int trafficSeedLo;
  late List<double> trafficSplit;
  late int fullOnVariant;
  late List<ExperimentApplication> applications;
  late List<ExperimentVariant> variants;
  late bool audienceStrict;
  late String? audience;
  String? _assignmentRules;
  List<CustomFieldValue>? _customFieldValues;
  // Library-private, so classes implementing Experiment in other libraries
  // are not required to declare them; read through [ExperimentHoldouts].
  List<int>? _holdoutIdList;
  String? _holdoutTypeValue;
  // The switchback fields, read through [ExperimentSwitchback]; null when the
  // payload has none of them.
  _SwitchbackFields? _switchbackFields;

  Experiment({
    required this.id,
    required this.name,
    required this.unitType,
    required this.iteration,
    required this.seedHi,
    required this.seedLo,
    required this.split,
    required this.trafficSeedHi,
    required this.trafficSeedLo,
    required this.trafficSplit,
    required this.fullOnVariant,
    required this.applications,
    required this.variants,
    required this.audienceStrict,
    required this.audience,
    String? assignmentRules,
    List<CustomFieldValue>? customFieldValues,
    List<int>? holdoutIds,
    String? holdoutType,
    String? randomizationType,
    Map<String, String?>? switchbackClusters,
    List<String>? switchbackClusterValues,
    int? switchbackStartAt,
    int? switchbackPeriodMs,
    int? switchbackCarryoverDurationMs,
    int? switchbackBurnInDurationMs,
    int? switchbackBurnOutDurationMs,
    String? switchbackDesignType,
    String? switchbackEstimand,
  })  : _assignmentRules = assignmentRules,
        _customFieldValues = customFieldValues,
        _holdoutIdList = holdoutIds,
        _holdoutTypeValue = holdoutType {
    if (randomizationType != null ||
        switchbackClusters != null ||
        switchbackClusterValues != null ||
        switchbackStartAt != null ||
        switchbackPeriodMs != null ||
        switchbackCarryoverDurationMs != null ||
        switchbackBurnInDurationMs != null ||
        switchbackBurnOutDurationMs != null ||
        switchbackDesignType != null ||
        switchbackEstimand != null) {
      _switchbackFields = _SwitchbackFields()
        ..randomizationType = randomizationType
        ..clusters = switchbackClusters
        ..clusterValues = switchbackClusterValues
        ..startAt = switchbackStartAt
        ..periodMs = switchbackPeriodMs
        ..carryoverDurationMs = switchbackCarryoverDurationMs
        ..burnInDurationMs = switchbackBurnInDurationMs
        ..burnOutDurationMs = switchbackBurnOutDurationMs
        ..designType = switchbackDesignType
        ..estimand = switchbackEstimand;
    }
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is Experiment &&
            id == other.id &&
            name == other.name &&
            unitType == other.unitType &&
            iteration == other.iteration &&
            seedHi == other.seedHi &&
            seedLo == other.seedLo &&
            trafficSeedHi == other.trafficSeedHi &&
            trafficSeedLo == other.trafficSeedLo &&
            fullOnVariant == other.fullOnVariant &&
            const ListEquality().equals(split, other.split) &&
            const ListEquality().equals(trafficSplit, other.trafficSplit) &&
            const ListEquality().equals(applications, other.applications) &&
            const ListEquality().equals(variants, other.variants) &&
            audienceStrict == other.audienceStrict &&
            audience == other.audience &&
            _assignmentRules == other.assignmentRules &&
            const ListEquality().equals(_holdoutIdList, other.holdoutIds) &&
            _holdoutTypeValue == other.holdoutType &&
            randomizationType == other.randomizationType &&
            switchbackClustersEqual(
                switchbackClusters, other.switchbackClusters) &&
            const ListEquality().equals(
                switchbackClusterValues, other.switchbackClusterValues) &&
            switchbackStartAt == other.switchbackStartAt &&
            switchbackPeriodMs == other.switchbackPeriodMs &&
            switchbackCarryoverDurationMs ==
                other.switchbackCarryoverDurationMs &&
            switchbackBurnInDurationMs == other.switchbackBurnInDurationMs &&
            switchbackBurnOutDurationMs == other.switchbackBurnOutDurationMs &&
            switchbackDesignType == other.switchbackDesignType &&
            switchbackEstimand == other.switchbackEstimand;
  }

  /// Whether two `switchbackClusters` maps hold the same entries in the same
  /// order. The order is semantic: the first linked unit, in declared order,
  /// whose path yields a value serves the experiment.
  static bool switchbackClustersEqual(
      final Map<String, String?>? a, final Map<String, String?>? b) {
    if (identical(a, b)) {
      return true;
    }
    if (a == null || b == null || a.length != b.length) {
      return false;
    }
    final Iterator<MapEntry<String, String?>> ia = a.entries.iterator;
    final Iterator<MapEntry<String, String?>> ib = b.entries.iterator;
    while (ia.moveNext() && ib.moveNext()) {
      if (ia.current.key != ib.current.key ||
          ia.current.value != ib.current.value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode {
    const listEquality = ListEquality();
    final int hash = Object.hash(
      id,
      name,
      unitType,
      iteration,
      seedHi,
      seedLo,
      trafficSeedHi,
      trafficSeedLo,
      fullOnVariant,
      audienceStrict,
      audience,
      _assignmentRules,
      listEquality.hash(split),
      listEquality.hash(trafficSplit),
      listEquality.hash(applications),
      listEquality.hash(variants),
    );
    // Unchanged for an experiment whose switchback fields are all absent,
    // however they are stored, so equal experiments hash equally.
    return _switchbackFields?.isEmpty ?? true
        ? hash
        : Object.hash(hash, _switchbackHash(this));
  }

  static int _switchbackHash(final Experiment e) {
    final Map<String, String?>? clusters = e.switchbackClusters;
    return Object.hash(
      e.randomizationType,
      clusters == null
          ? null
          : Object.hashAll([
              for (final entry in clusters.entries) ...[entry.key, entry.value]
            ]),
      const ListEquality().hash(e.switchbackClusterValues),
      e.switchbackStartAt,
      e.switchbackPeriodMs,
      e.switchbackCarryoverDurationMs,
      e.switchbackBurnInDurationMs,
      e.switchbackBurnOutDurationMs,
      e.switchbackDesignType,
      e.switchbackEstimand,
    );
  }

  @override
  String toString() {
    return "ContextExperiment{id=$id, name='$name', unitType='$unitType', iteration=$iteration, seedHi=$seedHi, seedLo=$seedLo, split=$split, trafficSeedHi=$trafficSeedHi, trafficSeedLo=$trafficSeedLo, trafficSplit=$trafficSplit, fullOnVariant=$fullOnVariant, applications=$applications, variants=$variants, audienceStrict=$audienceStrict, audience='$audience', assignmentRules='$_assignmentRules'${_switchbackFields?.isEmpty ?? true ? "" : ", randomizationType='$randomizationType', switchbackClusters=$switchbackClusters, switchbackClusterValues=$switchbackClusterValues, switchbackStartAt=$switchbackStartAt, switchbackPeriodMs=$switchbackPeriodMs, switchbackCarryoverDurationMs=$switchbackCarryoverDurationMs, switchbackBurnInDurationMs=$switchbackBurnInDurationMs, switchbackBurnOutDurationMs=$switchbackBurnOutDurationMs, switchbackDesignType='$switchbackDesignType', switchbackEstimand='$switchbackEstimand'"}}";
  }

  Experiment.fromMap(Map<String, dynamic> data) {
    id = data["id"];
    name = data["name"];
    unitType = data["unitType"];
    iteration = data["iteration"];
    seedHi = data["seedHi"];
    seedLo = data["seedLo"];
    split = _parseDoubleList(data, 'split');
    trafficSeedHi = data["trafficSeedHi"];
    trafficSeedLo = data["trafficSeedLo"];
    trafficSplit = _parseDoubleList(data, 'trafficSplit');
    fullOnVariant = data["fullOnVariant"];
    List applications = data["applications"] ?? [];
    this.applications = List.generate(applications.length,
        (index) => ExperimentApplication.fromMap(applications[index]));

    List variants = data["variants"];
    this.variants = List.generate(
        variants.length, (index) => ExperimentVariant.fromMap(variants[index]));

    audienceStrict = data["audienceStrict"] ?? false;
    audience = data["audience"];
    _assignmentRules = _parseAssignmentRules(data["assignmentRules"]);
    _customFieldValues = _parseCustomFieldValues(data["customFieldValues"]);
    final rawHoldoutIds = data['holdoutIds'];
    if (rawHoldoutIds is List) {
      _holdoutIdList = _parseHoldoutIds(rawHoldoutIds);
    }
    final rawHoldoutType = data['holdoutType'];
    if (rawHoldoutType is String) {
      _holdoutTypeValue = rawHoldoutType;
    }
    _switchbackFields = _SwitchbackFields.fromMap(data);
  }

  static List<int> _parseHoldoutIds(List value) {
    final List<int> ids = [];
    for (final element in value) {
      final int? id = wholeNumber(element);
      if (id != null) {
        ids.add(id);
      }
    }
    return ids;
  }

  // 2.1 ignored customFieldValues, so a malformed field or entry must not fail
  // the context: an entry that is not a name/value/type object of strings is
  // skipped, and a value that is not a list means no custom fields.
  static List<CustomFieldValue>? _parseCustomFieldValues(dynamic value) {
    if (value is! List) {
      return null;
    }
    final List<CustomFieldValue> fields = [];
    for (final entry in value) {
      if (entry is Map<String, dynamic> &&
          entry['name'] is String &&
          entry['value'] is String &&
          entry['type'] is String) {
        fields.add(CustomFieldValue.fromMap(entry));
      }
    }
    return fields;
  }

  // The API sends assignmentRules as a JSON string. An object or array in its
  // place only drops this experiment's rules instead of failing the whole
  // context; other scalars are kept in their string form (Java
  // AssignmentRulesDeserializer).
  static String? _parseAssignmentRules(dynamic value) {
    if (value == null || value is String) {
      return value;
    }
    if (value is Map || value is List) {
      return null;
    }
    return value.toString();
  }

  // JSON has a single number type, so a producer may legitimately encode a
  // whole-number split weight as `1` instead of `1.0`. jsonDecode yields an
  // int for those on the VM, which cannot be stored in a List<double> as-is.
  static List<double> _parseDoubleList(Map<String, dynamic> data, String key) {
    final value = data[key];
    if (value is! List) {
      throw FormatException('Invalid experiment $key: $value');
    }
    return List<double>.generate(value.length, (index) {
      final element = value[index];
      if (element is! num) {
        throw FormatException('Invalid experiment $key element: $element');
      }
      return element.toDouble();
    });
  }

  Map<String, dynamic> toMap() {
    List applications = List.generate(
        this.applications.length, (index) => this.applications[index].toMap());
    List variants = List.generate(
        this.variants.length, (index) => this.variants[index].toMap());

    return {
      "id": id,
      "name": name,
      "unitType": unitType,
      "iteration": iteration,
      "seedHi": seedHi,
      "seedLo": seedLo,
      "split": split,
      "trafficSeedHi": trafficSeedHi,
      "trafficSeedLo": trafficSeedLo,
      "trafficSplit": trafficSplit,
      "fullOnVariant": fullOnVariant,
      "applications": applications,
      "variants": variants,
      "audienceStrict": audienceStrict,
      "audience": audience,
      if (_assignmentRules != null) "assignmentRules": _assignmentRules,
      if (_customFieldValues != null)
        "customFieldValues": _customFieldValues!.map((e) => e.toMap()).toList(),
      if (_holdoutIdList != null) 'holdoutIds': _holdoutIdList,
      if (_holdoutTypeValue != null) 'holdoutType': _holdoutTypeValue,
      ...?_switchbackFields?.toMap(),
    };
  }
}

// Experiment is implementable by customers, so the fields added after 2.1 are
// private: a public member would break `implements Experiment`. Private
// fields, unlike an Expando, survive copying the object to another isolate
// (prefetched data decoded in a worker). A class from another library that
// implements Experiment has no such fields; its values live in an Expando.
final Expando<String> _implAssignmentRules = Expando<String>();
final Expando<List<CustomFieldValue>> _implCustomFieldValues =
    Expando<List<CustomFieldValue>>();

// Objects from another library that implements Experiment, which have no
// private fields. Remembered per object (a type could be faked through an
// overridden runtimeType), so each such object throws at most once.
final Expando<bool> _foreignExperiments = Expando<bool>();

bool _ownsExperimentFields(Experiment experiment) {
  if (_foreignExperiments[experiment] == true) {
    return false;
  }
  try {
    experiment._assignmentRules;
    return true;
  } on NoSuchMethodError {
    ContextCounters.modelFieldProbes++;
    _foreignExperiments[experiment] = true;
    return false;
  }
}

/// The inputs of a switchback's grid, rules and schedule, read in one pass.
/// Internal to the SDK; not exported from the package.
class SwitchbackInputs {
  SwitchbackInputs._(this.rules, this.clusters, this.clusterValues,
      this.startAt, this.periodMs, this.designType);

  final String? rules;
  final Map<String, String?>? clusters;
  final List<String>? clusterValues;
  final int? startAt;
  final int? periodMs;
  final String? designType;
}

/// Reads [experiment]'s switchback inputs with one ownership check.
SwitchbackInputs switchbackInputsOf(final Experiment experiment) {
  final bool owned = _ownsExperimentFields(experiment);
  final _SwitchbackFields? fields = owned
      ? experiment._switchbackFields
      : _foreignSwitchbackFields[experiment];
  return SwitchbackInputs._(
      owned ? experiment._assignmentRules : _implAssignmentRules[experiment],
      fields?.clusters,
      fields?.clusterValues,
      fields?.startAt,
      fields?.periodMs,
      fields?.designType);
}

/// The experiment's assignment rules (a JSON string) and custom field values.
/// An extension rather than fields of [Experiment], so existing
/// `implements Experiment` classes keep compiling.
extension ExperimentFields on Experiment {
  String? get assignmentRules => _ownsExperimentFields(this)
      ? _assignmentRules
      : _implAssignmentRules[this];

  set assignmentRules(String? value) {
    if (_ownsExperimentFields(this)) {
      _assignmentRules = value;
    } else {
      _implAssignmentRules[this] = value;
    }
  }

  List<CustomFieldValue>? get customFieldValues => _ownsExperimentFields(this)
      ? _customFieldValues
      : _implCustomFieldValues[this];

  set customFieldValues(List<CustomFieldValue>? value) {
    if (_ownsExperimentFields(this)) {
      _customFieldValues = value;
    } else {
      _implCustomFieldValues[this] = value;
    }
  }
}

final Expando<List<int>> _implHoldoutIds = Expando<List<int>>();
final Expando<String> _implHoldoutTypes = Expando<String>();

extension ExperimentHoldouts on Experiment {
  /// The ids of the holdouts (in the payload's `holdouts`) that cover this
  /// experiment. Null or empty when it is not covered.
  List<int>? get holdoutIds =>
      _ownsExperimentFields(this) ? _holdoutIdList : _implHoldoutIds[this];

  set holdoutIds(List<int>? holdoutIds) {
    if (_ownsExperimentFields(this)) {
      _holdoutIdList = holdoutIds;
    } else {
      _implHoldoutIds[this] = holdoutIds;
    }
  }

  /// Set only on holdout entries sent in the legacy experiment shape
  /// (`"full"`, `"all_full_on"`). Informational: the SDK derives a holdout's
  /// arm count from its split.
  String? get holdoutType =>
      _ownsExperimentFields(this) ? _holdoutTypeValue : _implHoldoutTypes[this];

  set holdoutType(String? holdoutType) {
    if (_ownsExperimentFields(this)) {
      _holdoutTypeValue = holdoutType;
    } else {
      _implHoldoutTypes[this] = holdoutType;
    }
  }
}

// The switchback wire fields. Instants and durations are epoch and duration
// milliseconds.
class _SwitchbackFields {
  _SwitchbackFields();

  String? randomizationType;
  Map<String, String?>? clusters;
  List<String>? clusterValues;
  int? startAt;
  int? periodMs;
  int? carryoverDurationMs;
  int? burnInDurationMs;
  int? burnOutDurationMs;
  String? designType;
  String? estimand;

  // Null when the payload has none of the fields, so an experiment without
  // them carries nothing. A field of the wrong type reads as absent; it never
  // fails the context.
  static _SwitchbackFields? fromMap(final Map<String, dynamic> data) {
    final randomizationType = data['randomizationType'];
    final clusters = data['switchbackClusters'];
    final clusterValues = data['switchbackClusterValues'];
    final startAt = data['switchbackStartAt'];
    final periodMs = data['switchbackPeriodMs'];
    final carryover = data['switchbackCarryoverDurationMs'];
    final burnIn = data['switchbackBurnInDurationMs'];
    final burnOut = data['switchbackBurnOutDurationMs'];
    final designType = data['switchbackDesignType'];
    final estimand = data['switchbackEstimand'];
    if (randomizationType == null &&
        clusters == null &&
        clusterValues == null &&
        startAt == null &&
        periodMs == null &&
        carryover == null &&
        burnIn == null &&
        burnOut == null &&
        designType == null &&
        estimand == null) {
      return null;
    }
    return _SwitchbackFields()
      ..randomizationType =
          randomizationType is String ? randomizationType : null
      ..clusters = _parseClusters(clusters)
      ..clusterValues = _parseClusterValues(clusterValues)
      ..startAt = _parseMillis(startAt)
      ..periodMs = _parseMillis(periodMs)
      ..carryoverDurationMs = _parseMillis(carryover)
      ..burnInDurationMs = _parseMillis(burnIn)
      ..burnOutDurationMs = _parseMillis(burnOut)
      ..designType = designType is String ? designType : null
      ..estimand = estimand is String ? estimand : null;
  }

  // Kept in the payload's key order, which is semantic. A number or boolean
  // path is read as its text, as Java's decoder does; any other non-string
  // path reads as null, which makes the map unreadable (the legacy path).
  static Map<String, String?>? _parseClusters(final dynamic value) {
    if (value is! Map) {
      return null;
    }
    final Map<String, String?> clusters = <String, String?>{};
    value.forEach((key, path) {
      clusters[key.toString()] =
          (path is String || path is num || path is bool) ? '$path' : null;
    });
    return Map.unmodifiable(clusters);
  }

  // A non-string entry is kept rather than dropped, so a malformed
  // allow-list never widens into "every value": a scalar in its text form,
  // anything else (not stringified, however deeply nested) as '', which no
  // cluster key equals.
  static List<String>? _parseClusterValues(final dynamic value) {
    if (value is! List) {
      return null;
    }
    return List.unmodifiable([
      for (final element in value)
        element is String
            ? element
            : (element == null || element is num || element is bool)
                ? '$element'
                : ''
    ]);
  }

  // A whole number of milliseconds that a Java long holds. Infinity (an
  // overflowing JSON number) is rejected first: on the web it is also an int.
  // A double outside the signed 64-bit range is rejected too, as toInt()
  // would saturate it to a valid value on the VM (on the web every number is
  // a double, and none in range is above 2^63 - 1).
  static int? _parseMillis(final dynamic value) {
    if (value is! num || !value.isFinite) {
      return null;
    }
    if (value is double && (value >= _twoTo63 || value < -_twoTo63)) {
      return null;
    }
    if (value is int) {
      return value;
    }
    return value == value.truncateToDouble() ? value.toInt() : null;
  }

  static const double _twoTo63 = 9223372036854775808.0;

  bool get isEmpty =>
      randomizationType == null &&
      clusters == null &&
      clusterValues == null &&
      startAt == null &&
      periodMs == null &&
      carryoverDurationMs == null &&
      burnInDurationMs == null &&
      burnOutDurationMs == null &&
      designType == null &&
      estimand == null;

  Map<String, dynamic> toMap() {
    return {
      if (randomizationType != null) 'randomizationType': randomizationType,
      if (clusters != null) 'switchbackClusters': clusters,
      if (clusterValues != null) 'switchbackClusterValues': clusterValues,
      if (startAt != null) 'switchbackStartAt': startAt,
      if (periodMs != null) 'switchbackPeriodMs': periodMs,
      if (carryoverDurationMs != null)
        'switchbackCarryoverDurationMs': carryoverDurationMs,
      if (burnInDurationMs != null)
        'switchbackBurnInDurationMs': burnInDurationMs,
      if (burnOutDurationMs != null)
        'switchbackBurnOutDurationMs': burnOutDurationMs,
      if (designType != null) 'switchbackDesignType': designType,
      if (estimand != null) 'switchbackEstimand': estimand,
    };
  }
}

// Switchback fields of a customer class that implements Experiment, which has
// no private field to hold them.
final Expando<_SwitchbackFields> _foreignSwitchbackFields =
    Expando<_SwitchbackFields>();

/// The switchback fields of an [Experiment]. An extension rather than members
/// of [Experiment], so existing classes that implement it keep compiling.
///
/// A switchback experiment (`randomizationType == "switchback"`) is
/// randomized over clusters and time: see "Switchback experiments" in the
/// README.
extension ExperimentSwitchback on Experiment {
  _SwitchbackFields? get _fields => _ownsExperimentFields(this)
      ? _switchbackFields
      : _foreignSwitchbackFields[this];

  _SwitchbackFields get _writableFields => _ownsExperimentFields(this)
      ? _switchbackFields ??= _SwitchbackFields()
      : _foreignSwitchbackFields[this] ??= _SwitchbackFields();

  /// `"unit"` or `"switchback"`; null means a unit experiment.
  String? get randomizationType => _fields?.randomizationType;
  set randomizationType(String? value) =>
      _writableFields.randomizationType = value;

  /// Unit type name to cluster attribute path, in the served order. The
  /// order is semantic and is kept as received.
  Map<String, String?>? get switchbackClusters => _fields?.clusters;
  set switchbackClusters(Map<String, String?>? value) =>
      _writableFields.clusters = value;

  /// Allowed cluster values; null or empty allows every value.
  List<String>? get switchbackClusterValues => _fields?.clusterValues;
  set switchbackClusterValues(List<String>? value) =>
      _writableFields.clusterValues = value;

  /// Start of the period grid (the anchor), in epoch milliseconds.
  int? get switchbackStartAt => _fields?.startAt;
  set switchbackStartAt(int? value) => _writableFields.startAt = value;

  /// Period length in milliseconds.
  int? get switchbackPeriodMs => _fields?.periodMs;
  set switchbackPeriodMs(int? value) => _writableFields.periodMs = value;

  /// Analysis only; not used for assignment.
  int? get switchbackCarryoverDurationMs => _fields?.carryoverDurationMs;
  set switchbackCarryoverDurationMs(int? value) =>
      _writableFields.carryoverDurationMs = value;

  /// Analysis only; not used for assignment.
  int? get switchbackBurnInDurationMs => _fields?.burnInDurationMs;
  set switchbackBurnInDurationMs(int? value) =>
      _writableFields.burnInDurationMs = value;

  /// Analysis only; not used for assignment.
  int? get switchbackBurnOutDurationMs => _fields?.burnOutDurationMs;
  set switchbackBurnOutDurationMs(int? value) =>
      _writableFields.burnOutDurationMs = value;

  String? get switchbackDesignType => _fields?.designType;
  set switchbackDesignType(String? value) => _writableFields.designType = value;

  /// Analysis only; not used for assignment.
  String? get switchbackEstimand => _fields?.estimand;
  set switchbackEstimand(String? value) => _writableFields.estimand = value;
}
