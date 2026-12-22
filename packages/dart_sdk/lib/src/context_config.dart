import 'context_event_logger.dart';
import 'internal/unit_values.dart';

class ContextConfig {
  ContextConfig();

  static ContextConfig create({
    Map<String, Object>? units,
    Map<String, dynamic>? attributes,
    Map<String, int>? overrides,
    Map<String, int>? customAssignments,
    int? publishDelay,
    int? refreshInterval,
    ContextEventLogger? contextEventLogger,
  }) {
    final config = ContextConfig();
    if (units != null) config.setUnitValues(units);
    if (attributes != null) config.setAttributes(attributes);
    if (overrides != null) config.setOverrides(overrides);
    if (customAssignments != null)
      config.setCustomAssignments(customAssignments);
    if (publishDelay != null) config.setPublishDelay(publishDelay);
    if (refreshInterval != null) config.setRefreshInterval(refreshInterval);
    if (contextEventLogger != null) {
      config.setContextEventLogger(contextEventLogger);
    }
    return config;
  }

  /// Sets the UID of [unitType]: a [String], or a [num] for a numeric UID.
  /// [getUnit] and [getUnits] return it as a string, as in 2.1;
  /// [ContextConfigUnitValues.getUnitValue] returns it as set.
  ContextConfig setUnit(final String unitType, covariant final Object uid) {
    if (uid is! String && uid is! num) {
      throw Exception("Unit '$unitType' must be a string or a number.");
    }
    _units.setValue(unitType, uid);
    return this;
  }

  ContextConfig setUnits(final Map<String, String> units) {
    for (final entry in units.entries) {
      setUnit(entry.key, entry.value);
    }
    return this;
  }

  String? getUnit(final String unitType) => _units[unitType];

  Map<String, String> getUnits() => _units;

  ContextConfig setAttribute(final String name, final Object value) {
    _attributes[name] = value;
    return this;
  }

  ContextConfig setAttributes(final Map<String, dynamic> attributes) {
    _attributes.addAll(attributes);
    return this;
  }

  dynamic getAttribute(final String name) => _attributes[name];

  Map<String, dynamic> getAttributes() => _attributes;

  ContextConfig setOverride(final String experimentName, int variant) {
    _overrides[experimentName] = variant;
    return this;
  }

  ContextConfig setOverrides(final Map<String, int> overrides) {
    _overrides.addAll(overrides);
    return this;
  }

  dynamic getOverride(String experimentName) => _overrides[experimentName];

  Map<String, int> getOverrides() => _overrides;

  ContextConfig setCustomAssignment(String experimentName, int variant) {
    _customAssignments[experimentName] = variant;
    return this;
  }

  ContextConfig setCustomAssignments(Map<String, int> customAssignments) {
    _customAssignments.addAll(customAssignments);
    return this;
  }

  dynamic getCustomAssignment(String experimentName) =>
      _customAssignments[experimentName];

  Map<String, int> getCustomAssignments() => _customAssignments;

  ContextConfig setPublishDelay(int delayMs) {
    _publishDelay = delayMs;
    return this;
  }

  int getPublishDelay() => _publishDelay;

  ContextConfig setRefreshInterval(int intervalMs) {
    _refreshInterval = intervalMs;
    return this;
  }

  ContextEventLogger? getContextEventLogger() {
    return _logger;
  }

  void setContextEventLogger(ContextEventLogger logger) {
    _logger = logger;
  }

  int getRefreshInterval() => _refreshInterval;

  // UIDs in their `toString()` form, plus the value each was set as.
  final UnitsMap _units = UnitsMap();

  final Map<String, dynamic> _attributes = {};
  final Map<String, int> _overrides = {};
  final Map<String, int> _customAssignments = {};
  int _publishDelay = 100;
  int _refreshInterval = 0;

  ContextEventLogger? _logger;
}

/// The units of a [ContextConfig] as they were set, numbers included. An
/// extension rather than members of [ContextConfig], so existing
/// `implements ContextConfig` classes keep compiling.
extension ContextConfigUnitValues on ContextConfig {
  /// Sets several units at once, each a [String] or a [num]. [setUnits]
  /// keeps its 2.1 `Map<String, String>` parameter.
  ContextConfig setUnitValues(final Map<String, Object> units) {
    for (final entry in units.entries) {
      setUnit(entry.key, entry.value);
    }
    return this;
  }

  /// The UID of [unitType] as set: a [String] or a [num].
  ///
  /// The values come from the map [ContextConfig.getUnits] returns, so an
  /// override that returns a copy reports each UID in its string form.
  Object? getUnitValue(final String unitType) =>
      unitValue(getUnits(), unitType);

  /// Every unit as set.
  Map<String, Object> getUnitValues() {
    final Map<String, String> units = getUnits();
    return units.map(
        (unitType, uid) => MapEntry(unitType, unitValue(units, unitType)!));
  }
}
