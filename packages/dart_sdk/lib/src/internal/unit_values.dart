import 'dart:collection';

/// The units of a [ContextConfig]: UIDs in their string form, plus the number
/// each numeric UID was set as (it keeps its type for hashing). A write or
/// removal through the map itself drops that key's stored number.
class UnitsMap extends MapBase<String, String> {
  final Map<String, String> _strings = {};
  final Map<String, num> _numbers = {};

  /// Stores [uid] for [unitType], as set through `setUnit`.
  void setValue(String unitType, Object uid) {
    if (uid is num) {
      _strings[unitType] = uid.toString();
      _numbers[unitType] = uid;
    } else {
      this[unitType] = uid as String;
    }
  }

  /// The UID of [unitType] as set, or its string when written to the map.
  Object? value(String unitType) => _numbers[unitType] ?? _strings[unitType];

  @override
  String? operator [](Object? key) => _strings[key];

  @override
  void operator []=(String key, String value) {
    _strings[key] = value;
    _numbers.remove(key);
  }

  @override
  void clear() {
    _strings.clear();
    _numbers.clear();
  }

  @override
  Iterable<String> get keys => _strings.keys;

  @override
  String? remove(Object? key) {
    _numbers.remove(key);
    return _strings.remove(key);
  }
}

/// The UID of [unitType] in [units] as set, or its string form when an app's
/// own [ContextConfig] returned another map.
Object? unitValue(Map<String, String> units, String unitType) =>
    units is UnitsMap ? units.value(unitType) : units[unitType];
