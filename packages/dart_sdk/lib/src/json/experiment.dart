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
  })  : _assignmentRules = assignmentRules,
        _customFieldValues = customFieldValues,
        _holdoutIdList = holdoutIds,
        _holdoutTypeValue = holdoutType;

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
            _holdoutTypeValue == other.holdoutType;
  }

  @override
  int get hashCode {
    const listEquality = ListEquality();
    return Object.hash(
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
  }

  @override
  String toString() {
    return "ContextExperiment{id=$id, name='$name', unitType='$unitType', iteration=$iteration, seedHi=$seedHi, seedLo=$seedLo, split=$split, trafficSeedHi=$trafficSeedHi, trafficSeedLo=$trafficSeedLo, trafficSplit=$trafficSplit, fullOnVariant=$fullOnVariant, applications=$applications, variants=$variants, audienceStrict=$audienceStrict, audience='$audience', assignmentRules='$_assignmentRules'}";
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

// Holdout fields of a class from another library that implements Experiment.
final Expando<List<int>> _implHoldoutIds = Expando<List<int>>();
final Expando<String> _implHoldoutTypes = Expando<String>();

/// The holdout fields of an [Experiment]. An extension rather than members of
/// [Experiment], so existing classes that implement it keep compiling.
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
