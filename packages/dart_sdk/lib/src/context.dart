import 'dart:async';
import 'dart:convert';
import 'dart:core';
import 'dart:typed_data';

import 'variable_parser.dart';
import 'package:collection/collection.dart';

import 'audience_matcher.dart';
import 'context_config.dart';
import 'context_data_provider.dart';
import 'context_publisher.dart';
import 'context_event_logger.dart';
import 'internal/context_counters.dart';
import 'internal/sdk_call_depth.dart';
import 'internal/unit_values.dart';
import 'internal/hashing/hashing.dart';
import 'internal/java_trim.dart';
import 'internal/switchback_assigner.dart';
import 'internal/switchback_attribute_path.dart';
import 'internal/switchback_serving.dart';
import 'internal/variant_assigner.dart';
import 'java/time/clock.dart';
import 'json/attribute.dart';
import 'json/context_data.dart';
import 'json/context_holdout.dart';
import 'json/experiment.dart';
import 'json/experiment_variant.dart';
import 'json/exposure.dart';
import 'json/goal_achievement.dart';
import 'json/publish_event.dart';
import 'json/unit.dart';

class Context {
  factory Context.create(
      Clock clock,
      final ContextConfig config,
      final Completer<ContextData> dataFuture,
      final ContextDataProvider dataProvider,
      final ContextPublisher eventHandler,
      final VariableParser variableParser,
      AudienceMatcher audienceMatcher,
      ContextEventLogger? eventLogger,
      {String? application,
      String? environment}) {
    return Context(clock, config, dataFuture, dataProvider, eventHandler,
        variableParser, audienceMatcher, eventLogger,
        application: application, environment: environment);
  }

  Context(
      Clock clock,
      ContextConfig config,
      Completer<ContextData> dataFuture,
      ContextDataProvider dataProvider,
      ContextPublisher eventHandler,
      VariableParser variableParser,
      AudienceMatcher audienceMatcher,
      ContextEventLogger? eventLogger,
      {String? application,
      String? environment}) {
    ++sdkCallDepth;
    try {
      // Object's runtimeType, which a subclass cannot override.
      _exact = super.runtimeType == Context;
      clock_ = clock;

      publishDelay_ = config.getPublishDelay();
      refreshInterval_ = config.getRefreshInterval();
      eventHandler_ = eventHandler;
      dataProvider_ = dataProvider;
      variableParser_ = variableParser;
      audienceMatcher_ = audienceMatcher;
      eventLogger_ = eventLogger;

      // System attributes (the application and environment names configured on
      // the client) are always evaluated by audiences, no opt-in. The collector
      // attaches the same values to every exposure server-side, so nothing extra
      // is published. Skip null/empty values so a missing config leaves the key
      // out of the evaluation map.
      if ((application != null) && application.isNotEmpty) {
        _systemAttributes["application"] = application;
      }
      if ((environment != null) && environment.isNotEmpty) {
        _systemAttributes["environment"] = environment;
        _environmentName = environment;
      }

      final Map<String, String> configUnits = config.getUnits();
      setUnits(configUnits);
      // Numeric UIDs reach setUnits() in their string form, as in 2.1, so a
      // subclass overriding setUnits(Map<String, String>) still works; keep the
      // numbers they were set as for hashing.
      for (final unitType in configUnits.keys) {
        final Object? uid = unitValue(configUnits, unitType);
        if (uid is num && units_[unitType] == uid.toString()) {
          _setUnitValue(unitType, uid);
        }
      }
      setAttributes(config.getAttributes());
      setOverrides(config.getOverrides());
      setCustomAssignments(config.getCustomAssignments());

      readyFuture_ = Completer<void>();
      // The callbacks run one level deeper too: a future completed
      // synchronously may run them inside a capture.
      dataFuture.future.then((data) {
        ++sdkCallDepth;
        try {
          // As in 2.1, ready carries the fetched data, even when a setData
          // override installs something else; a refresh that won carries its
          // own.
          final bool refreshWon = _refreshInstalled;
          if (!refreshWon) {
            setData(data);
          }
          _completeReady();

          _logEvent(EventType.ready, refreshWon ? data_ : data);

          if (!_refreshInstalled && getPendingCount() > 0) {
            setTimeout();
          }
        } finally {
          --sdkCallDepth;
        }
      }).catchError((exception) {
        ++sdkCallDepth;
        try {
          if (!_refreshInstalled) {
            setDataFailed(exception);
          }
          _completeReady();
          _logError(exception);
        } finally {
          --sdkCallDepth;
        }
      });
    } finally {
      --sdkCallDepth;
    }
  }

  void _completeReady() {
    final Completer<void>? ready = readyFuture_;
    readyFuture_ = null;
    if (ready != null && !ready.isCompleted) {
      ready.complete();
    }
  }

  bool isReady() {
    return data_ != null;
  }

  bool isFailed() {
    return failed_;
  }

  bool isClosed() {
    return closed_;
  }

  bool isClosing() {
    return !closed_ && closing_;
  }

  Future<Context> waitUntilReady() async {
    final Completer<void>? ready = readyFuture_;
    ++sdkCallDepth;
    final bool readyNow;
    try {
      readyNow = isReady();
    } finally {
      --sdkCallDepth;
    }
    if (readyNow || ready == null) {
      return Future.value(this);
    }

    return ready.future.then((_) {
      return this;
    });
  }

  List<String> getExperiments() {
    ++sdkCallDepth;
    try {
      checkReady(true);

      return List.generate(
          data_!.experiments.length, (index) => data_!.experiments[index].name);
    } finally {
      --sdkCallDepth;
    }
  }

  ContextData getData() {
    ++sdkCallDepth;
    try {
      checkReady(true);

      return data_!;
    } finally {
      --sdkCallDepth;
    }
  }

  void setOverride(final String experimentName, final int variant) {
    overrides_[experimentName] = variant;
  }

  int? getOverride(final String experimentName) {
    return overrides_[experimentName];
  }

  void setOverrides(Map<String, int> overrides) {
    ++sdkCallDepth;
    try {
      for (final entry in overrides.entries) {
        setOverride(entry.key, entry.value);
      }
    } finally {
      --sdkCallDepth;
    }
  }

  void setCustomAssignment(String experimentName, int variant) {
    ++sdkCallDepth;
    try {
      checkNotClosed();

      cassignments_[experimentName] = variant;
    } finally {
      --sdkCallDepth;
    }
  }

  int? getCustomAssignment(String experimentName) {
    return cassignments_[experimentName];
  }

  void setCustomAssignments(Map<String, int> customAssignments) {
    ++sdkCallDepth;
    try {
      for (final entry in customAssignments.entries) {
        setCustomAssignment(entry.key, entry.value);
      }
    } finally {
      --sdkCallDepth;
    }
  }

  /// The UID of [unitType] as a string. A numeric UID is returned in its
  /// `toString()` form; [ContextExtensions.getUnitValue] returns it as set.
  String? getUnit(final String unitType) {
    return units_[unitType];
  }

  /// Sets the UID of [unitType]. [uid] is a [String] or a [num]; a number
  /// keeps its type for hashing (JS context.ts unit()).
  void setUnit(final String unitType, covariant final Object uid) {
    ++sdkCallDepth;
    try {
      checkNotClosed();

      if (uid is! String && uid is! num) {
        throw Exception("Unit '$unitType' must be a string or a number.");
      }
      final Object? previous = _unitValue(unitType);
      // Compared with the UID as passed, before trimming, as in 2.1.
      if ((previous != null) && !(previous == uid)) {
        throw Exception("Unit $unitType already set.");
      }

      final Object value = uid is String ? javaTrim(uid) : uid;

      if (value is String && value.isEmpty) {
        throw Exception("Unit $unitType UID must not be blank.");
      }

      // Mixed numeric equality can hide a rounded identity change.
      _setUnitValue(unitType, previous is num ? previous : value);

      _invalidateAssignmentsPinnedWithMissingUnit(unitType);
    } finally {
      --sdkCallDepth;
    }
  }

  // A split rule resolved without its unit gave the experiment's no-unit
  // result, and a null holdout entry means a holdout could not be resolved
  // without it. Evict those so getAssignment() hashes the unit now; an exposed
  // one is kept, since re-resolving would queue a second, conflicting exposure
  // (JS context.ts _invalidateAssignmentsPinnedWithMissingUnit).
  //
  // A switchback resolved before any linked unit was set is re-resolved now
  // that one may be. A non-overridden one never published anything, so it is
  // dropped even if exposed (java-sdk Context.setUnit).
  void _invalidateAssignmentsPinnedWithMissingUnit(final String unitType) {
    bool resolvedWithoutUnit(final Assignment assignment) =>
        assignment._switchbackServing?.status == SwitchbackStatus.absent &&
        (!assignment.overridden || !assignment.exposed);
    _unscheduledSlots.removeWhere((_, slot) => resolvedWithoutUnit(slot));
    assignmentCache_.removeWhere((_, assignment) {
      if (assignment._switchback) {
        return resolvedWithoutUnit(assignment);
      }
      return assignment.unitType == unitType &&
          !assignment.exposed &&
          (assignment._isRuleMissingUnit ||
              (assignment._holdoutAssignments?.contains(null) ?? false));
    });
  }

  /// A copy of the units, numeric UIDs in their `toString()` form.
  Map<String, String> getUnits() {
    return Map<String, String>.of(units_);
  }

  Object? _unitValue(final String unitType) => unitValue(units_, unitType);

  void _setUnitValue(final String unitType, final Object uid) =>
      setUnitValue(units_, unitType, uid);

  void setUnits(Map<String, String> units) {
    ++sdkCallDepth;
    try {
      for (final entry in units.entries) {
        setUnit(entry.key, entry.value);
      }
    } finally {
      --sdkCallDepth;
    }
  }

  dynamic getAttribute(final String name) {
    for (int i = attributes_.length; i-- > 0;) {
      final Attribute attr = attributes_[i];
      if (name == attr.name) {
        return attr.value;
      }
    }

    return null;
  }

  void setAttribute(String name, dynamic value) {
    ++sdkCallDepth;
    try {
      checkNotClosed();

      attributes_
          .add(Attribute(name: name, value: value, setAt: clock_.millis()));
      _attrsSeq++;
    } finally {
      --sdkCallDepth;
    }
  }

  Map<String, dynamic> getAttributes() {
    final Map<String, dynamic> result = {};

    for (final Attribute attr in attributes_) {
      result[attr.name] = attr.value;
    }
    return result;
  }

  void setAttributes(final Map<String, dynamic> attributes) {
    ++sdkCallDepth;
    try {
      for (final entry in attributes.entries) {
        setAttribute(entry.key, entry.value);
      }
    } finally {
      --sdkCallDepth;
    }
  }

  int getTreatment(final String experimentName) {
    // A warm, exposed unit slot of an exact Context: nothing overridable
    // runs and nothing is queued, so only readiness is checked, as below,
    // unless exposedTreatmentWithVariables is capturing the read.
    if (_exact && !closed_ && !closing_ && data_ != null) {
      final Assignment? hit = _plainUnitSlot(experimentName);
      if (hit != null && hit.exposed && _guard.capture == null) {
        ContextCounters.assignmentLookups++;
        ContextCounters.plainUnitHits++;
        return hit.variant;
      }
    }
    // Reads made while this one runs (from a checkReady, getAssignment or
    // getExperiment override, or an event hook) are nested: only a read made
    // directly by the caller of exposedTreatmentWithVariables supplies its
    // variables.
    final _Guard guard = _guard;
    final _Capture? capture = guard.capture;
    final bool direct = capture != null && sdkCallDepth == capture.depth;
    ++sdkCallDepth;
    final int variant;
    try {
      checkReady(true);
      Assignment? assignment = _plainUnitHit(experimentName);
      int? resolvedAt;
      if (assignment == null && _exact) {
        assignment = getAssignment(experimentName);
      } else if (assignment == null) {
        final int outerDepth = guard.frameDepth;
        final int outerStart = guard.frameStart;
        guard.open(sdkCallDepth);
        try {
          assignment = getAssignment(experimentName);
          resolvedAt = guard.take(assignment);
        } finally {
          guard.close(outerDepth, outerStart);
        }
      }

      if (!assignment.exposed) {
        _triggerExposures(assignment, resolvedAt ?? assignment._resolvedAt);
      }
      variant = assignment.variant;
      // Read here too, at the depth of this call, in case an Assignment a
      // subclass returns computes them.
      if (direct && capture.name == experimentName) {
        capture.variablesByVariant[variant] = assignment.variables;
      }
    } finally {
      --sdkCallDepth;
    }

    return variant;
  }

  // [resolvedAt] is the clock reading of the read exposing [assignment],
  // taken when its getAssignment returned: a read nested in it (a peek in an
  // override, say) may resolve the same slot again at another reading.
  void _triggerExposures(final Assignment assignment, final int resolvedAt) {
    if (!assignment._suppressed ||
        assignment.overridden ||
        assignment._ruleOverride) {
      _queueExposure(assignment, resolvedAt);
    } else {
      assignment.exposed = true;
    }

    final List<_HoldoutAssignment?>? holdoutAssignments =
        assignment._holdoutAssignments;
    if (holdoutAssignments != null) {
      _triggerHoldoutExposures(assignment._holdouts!, holdoutAssignments);
    }
  }

  // Fires the holdout decisions pinned when the assignment was resolved, not
  // a live re-resolution, so a refresh in between cannot publish a holdout
  // exposure from another epoch. Each holdout is exposed once per unit type
  // and iteration, in holdout id order.
  void _triggerHoldoutExposures(final List<ContextHoldout> holdouts,
      final List<_HoldoutAssignment?> holdoutAssignments) {
    for (int i = 0; i < holdoutAssignments.length; i++) {
      final _HoldoutAssignment? holdoutAssignment = holdoutAssignments[i];
      if (holdoutAssignment == null || holdoutAssignment.exposed) {
        continue;
      }
      holdoutAssignment.exposed = true;

      final Exposure exposure = Exposure(
          id: holdoutAssignment.id,
          name: holdouts[i].name,
          unit: holdoutAssignment.unitType,
          variant: holdoutAssignment.variant,
          exposedAt: clock_.millis(),
          assigned: true,
          eligible: true,
          overridden: false,
          fullOn: false,
          custom: false,
          audienceMismatch: false,
          ruleOverride: false);

      _queue(exposure);
    }
  }

  // A switchback exposure is stamped with the clock reading of the call that
  // resolved it, which selected its period (java-sdk). The Collector re-reads
  // the cluster from the published attributes (and the request's units) at
  // exposedAt. When an attribute set since the slot read its cluster would
  // make it resolve another serving unit or key at that reading, but the read
  // instant, in the same period, still resolves the served one, the exposure
  // carries the read instant. java-sdk stamps the later reading in that case.
  // A read instant after the exposing call (a clock that went back) is never
  // used, so an exposure is not stamped later than the call that exposed it.
  int _switchbackExposedAt(final Assignment assignment, final int resolvedAt) {
    final SwitchbackServing? served = assignment._switchbackServing;
    final ExperimentVariables? entry = _sdkIndex[assignment.name];
    if (served == null || served.readAt >= resolvedAt || entry == null) {
      return resolvedAt;
    }
    // Published with the units it was served with, whatever was set since.
    if (_resolveSwitchbackServing(entry, resolvedAt, served.units)
        .servesSameAs(served)) {
      return resolvedAt;
    }
    return _resolveSwitchbackServing(entry, served.readAt, served.units)
            .servesSameAs(served)
        ? served.readAt
        : resolvedAt;
  }

  void _queue(final Exposure exposure) {
    pendingCount_++;
    exposures_.add(exposure);

    _logEvent(EventType.exposure, exposure);

    setTimeout();
  }

  void _queueExposure(final Assignment assignment, final int resolvedAt) {
    if (!assignment.exposed) {
      assignment.exposed = true;
      // A switchback the Collector records nothing for publishes nothing.
      if (assignment._switchbackSilent) {
        return;
      }
      final Exposure exposure = Exposure(
          id: assignment.id,
          name: assignment.name,
          unit: assignment.unitType,
          variant: assignment.variant,
          exposedAt: assignment._switchback
              ? _switchbackExposedAt(assignment, resolvedAt)
              : clock_.millis(),
          assigned: assignment.assigned,
          eligible: assignment.eligible,
          overridden: assignment.overridden,
          fullOn: assignment.fullOn,
          custom: assignment.custom,
          audienceMismatch: assignment.audienceMismatch,
          ruleOverride: assignment._ruleOverride);

      final SwitchbackServing? serving = assignment._switchbackServing;
      // Without a linked unit there is nothing to protect: a unit set since is
      // what lets the Collector record the exposure.
      if (serving != null && serving.status != SwitchbackStatus.absent) {
        _servedUnits[exposure] = serving.units;
      }
      _queue(exposure);
    }
  }

  int peekTreatment(final String experimentName) {
    // As in getTreatment; a peek queues nothing, exposed or not.
    if (_exact && !closed_ && !closing_ && data_ != null) {
      final Assignment? hit = _plainUnitSlot(experimentName);
      if (hit != null) {
        ContextCounters.assignmentLookups++;
        ContextCounters.plainUnitHits++;
        return hit.variant;
      }
    }
    ++sdkCallDepth;
    try {
      checkReady(true);

      return (_plainUnitHit(experimentName) ?? getAssignment(experimentName))
          .variant;
    } finally {
      --sdkCallDepth;
    }
  }

  Map<String, List<String>> getVariableKeys() {
    ++sdkCallDepth;
    try {
      checkReady(true);

      final Map<String, List<String>> variableKeys = <String, List<String>>{};

      indexVariables_.forEach((key, value) {
        final List<ExperimentVariables> keyExperimentVariables = value;
        final List<String> values = List.generate(keyExperimentVariables.length,
            (index) => keyExperimentVariables[index].data.name);
        variableKeys[key] = values;
      });
      return variableKeys;
    } finally {
      --sdkCallDepth;
    }
  }

  dynamic getVariableValue(final String key, final dynamic defaultValue) {
    ++sdkCallDepth;
    try {
      checkReady(true);

      if (_isHoldoutKey(key)) {
        return _resolveVariableValue(key, defaultValue, false);
      }
      Assignment? assignment = _plainVariableHit(key);
      int? resolvedAt;
      if (assignment == null && _exact) {
        assignment = getVariableAssignment(key);
        resolvedAt = _lookupAt;
      } else if (assignment == null) {
        final _Guard guard = _guard;
        final int outerDepth = guard.frameDepth;
        final int outerStart = guard.frameStart;
        guard.open(sdkCallDepth);
        try {
          assignment = getVariableAssignment(key);
          if (assignment != null) {
            resolvedAt = guard.take(assignment);
          }
        } finally {
          guard.close(outerDepth, outerStart);
        }
      }
      if (assignment != null) {
        // Queue exposure when assignment exists, regardless of whether key is in variables
        // This matches JavaScript SDK behavior - exposure is logged even when user
        // is not in traffic (eligible=false) to record that the variable was accessed
        if (!assignment.exposed) {
          _queueExposure(assignment, resolvedAt ?? assignment._resolvedAt);
        }
        if (assignment.variables.containsKey(key)) {
          return assignment.variables[key];
        }
      }
      return defaultValue;
    } finally {
      --sdkCallDepth;
    }
  }

  dynamic peekVariableValue(final String key, final dynamic defaultValue) {
    ++sdkCallDepth;
    try {
      checkReady(true);

      if (_isHoldoutKey(key)) {
        return _resolveVariableValue(key, defaultValue, true);
      }
      final Assignment? assignment =
          _plainVariableHit(key) ?? getVariableAssignment(key);
      if (assignment != null) {
        if (assignment.variables.containsKey(key)) {
          return assignment.variables[key];
        }
      }
      return defaultValue;
    } finally {
      --sdkCallDepth;
    }
  }

  void track(final String goalName, final Map<String, dynamic>? properties) {
    ++sdkCallDepth;
    try {
      checkNotClosed();

      final GoalAchievement achievement = GoalAchievement(
        name: goalName,
        achievedAt: clock_.millis(),
        properties: properties == null ? null : Map.of(properties),
      );

      pendingCount_++;
      achievements_.add(achievement);

      _logEvent(EventType.goal, achievement);

      setTimeout();
    } finally {
      --sdkCallDepth;
    }
  }

  Future<void> publish() {
    ++sdkCallDepth;
    try {
      checkNotClosed();

      return flush();
    } finally {
      --sdkCallDepth;
    }
  }

  int getPendingCount() {
    return pendingCount_;
  }

  Future<void> refresh() => inSdkCall(_refresh);

  Future<void> _refresh() async {
    checkNotClosed();

    // A failed context is not recovered by a refresh (JS context.ts _refresh).
    if (failed_) {
      return;
    }

    // After a failed close(), only a successful explicit refresh re-arms
    // automatic refresh (Java setData, JS _init). Joining an automatic refresh
    // in flight counts as explicit.
    if (!_automaticRefresh) {
      _explicitRefresh = true;
    }

    if (!refreshing_) {
      refreshing_ = true;
      final Completer<void> refreshing = Completer<void>();
      refreshFuture_ = refreshing;

      void fail(dynamic error) {
        refreshing_ = false;
        _explicitRefresh = false;
        refreshing.completeError(error);
        _logError(error);
      }

      try {
        // Run one level deeper: a provider's future completed synchronously
        // may run this inside a capture.
        dataProvider_.getContextData().future.then((data) {
          ++sdkCallDepth;
          try {
            // The initial load failed while this refresh was in flight: a
            // failed context stays failed, as a refresh started after the
            // failure would (2.1 kept it failed too).
            if (failed_) {
              refreshing_ = false;
              _explicitRefresh = false;
              refreshing.complete();
              return;
            }
            final bool wasReady = isReady();
            final int dataGeneration = _dataGeneration;
            try {
              setData(data);
            } catch (error) {
              fail(error);
              return;
            }
            refreshing_ = false;
            final bool installed = _dataGeneration != dataGeneration;
            if (installed) {
              _refreshInstalled = true;
            }
            if (_explicitRefresh && _closeFailed && installed) {
              _closeFailed = false;
              setRefreshTimer();
            }
            _explicitRefresh = false;
            refreshing.complete();
            _logEvent(EventType.refresh, data);
            // This refresh made the context ready before the initial fetch
            // settled: events queued before ready are due now. The ready future
            // still completes when the initial fetch settles, so the ready and
            // error events keep their 2.1 order.
            if (!wasReady && getPendingCount() > 0) {
              setTimeout();
            }
          } finally {
            --sdkCallDepth;
          }
        }, onError: (error) {
          ++sdkCallDepth;
          try {
            fail(error);
          } finally {
            --sdkCallDepth;
          }
        });
      } catch (error) {
        fail(error);
      }
      // This call's own refresh, even if the error logger started another.
      return refreshing.future;
    }

    if (refreshFuture_ != null) {
      return refreshFuture_!.future;
    }

    return Future.value();
  }

  /// Publishes what is queued and closes the context. The future completes
  /// once nothing is queued and no batch already handed to the publisher can
  /// still fail; it fails if a delivery fails, leaving the context open with
  /// the events queued so close() can be retried.
  ///
  /// Called synchronously inside [ContextPublisher.publish], it does not wait
  /// for the publish that called it: it completes when the batches it sends,
  /// including resends of events put back meanwhile, have been delivered, and
  /// fails if one of them fails (the publish that called it may still resend
  /// their events). The context closes only after that publish, so success
  /// does not mean [isClosed]. That future may be ignored without raising an
  /// unhandled error; a caller that awaits it still sees the failure.
  Future<void> close() {
    ++sdkCallDepth;
    try {
      if (closed_) {
        return Future.value();
      }

      final Set<Future<void>> alreadySent =
          _publisherRunning ? Set.of(_inFlightFlushes) : const {};

      Completer<void>? closing = closingFuture_;
      if (closing == null) {
        clearRefreshTimer();

        if (pendingCount_ == 0 &&
            _inFlightFlushes.isEmpty &&
            !_publisherRunning) {
          closed_ = true;
          _logEvent(EventType.close, null);
          return Future.value();
        }

        final Completer<void> started = Completer<void>();
        closing = started;
        closingFuture_ = started;
        closing_ = true;
        // A close started inside the publisher returns another future, so its
        // failure must not surface as unhandled when no caller awaits this one.
        started.future.then((_) {}, onError: (_) {});

        // The context closes only once nothing is queued and no batch already
        // sent can still fail and put its events back, so a failed delivery is
        // retried rather than stranded. Events queued meanwhile (by an exposure
        // logger, or a read still in progress) are sent too.
        // A batch still out (the publish that called a nested close among
        // them) is awaited directly, never polled through completed futures.
        Future<void> drain() =>
            (_publisherRunning ? _flushBatch() : flush()).then((_) {
              if (pendingCount_ == 0 && _inFlightFlushes.isEmpty) {
                return null;
              }
              return _batchesSettled().then((_) => drain());
            });

        drain().then((_) {
          closing_ = false;
          closingFuture_ = null;
          closed_ = true;
          started.complete();
          _logEvent(EventType.close, null);
        }).catchError((exception) {
          // A failed final publish leaves the context open with its events
          // queued, so close() can be retried. Automatic refresh stays off,
          // even when data is installed later (2.1 closed the context here),
          // until a successful explicit refresh().
          closing_ = false;
          closingFuture_ = null;
          _closeFailed = true;
          started.completeError(exception);
        });
      }

      if (!_publisherRunning) {
        return closing.future;
      }
      // Called from inside the publisher, close() does not wait for that
      // publish, which may itself wait for close() (JS context.ts _flush). It
      // completes when the batches this call sends, including resends of events
      // put back meanwhile, have been delivered, and fails if one of them fails.
      // Its future may be ignored: a failure then raises no unhandled error
      // (Java's CompletableFuture contract), and the publish that called it may
      // still resend the events.
      final Future<void> queued = _sendQueued();
      final Future<void> sent = Future.wait([
        for (final Future<void> batch in _inFlightFlushes)
          if (!alreadySent.contains(batch)) batch,
        queued,
      ]).then((_) {});
      sent.then((_) {}, onError: (_) {});
      return sent;
    } finally {
      --sdkCallDepth;
    }
  }

  Future<void> _sendQueued() =>
      _flushBatch().then((_) => pendingCount_ > 0 ? _sendQueued() : null);

  // Outside the publisher, waits for every batch already sent, nested ones
  // included, then sends what is queued, including a failed batch's events
  // (JS context.ts _flushPromise). If the publisher sent a batch from its
  // callback meanwhile, that batch is waited for and, if it failed, resent
  // once. A batch the publisher sends during that resend is waited for but
  // not resent: if it fails, the call fails with its error and its events
  // stay queued, so a publisher that nests and fails on every call cannot
  // keep the call running. Inside the publisher, sends at once, since the
  // pending publish may itself wait for this one.
  Future<void> flush() {
    ++sdkCallDepth;
    try {
      return _flush(true);
    } finally {
      --sdkCallDepth;
    }
  }

  Future<void> _flush(final bool followNested) {
    clearTimeout();
    if (_publisherRunning) {
      return _flushBatch();
    }
    if (_inFlightFlushes.isNotEmpty) {
      return _batchesSettled().then((_) => _flush(followNested));
    }
    final int nestedSends = _nestedSends;
    final int nestedFailures = _nestedFailures;
    return _flushBatch().then((_) {
      if (_nestedSends == nestedSends) {
        return null;
      }
      if (followNested) {
        return _flush(false);
      }
      return _batchesSettled().then((_) => _nestedFailures != nestedFailures
          ? Future<void>.error(_nestedError!)
          : null);
    });
  }

  Future<void> _batchesSettled() => Future.wait(List.of(_inFlightFlushes)
      .map((batch) => batch.then((_) {}, onError: (_) {})));

  Future<void> _flushBatch() {
    if (pendingCount_ == 0) {
      return Future.value();
    }

    // A context whose data failed to load has nothing to publish the events
    // against, so they are dropped (as in 2.1).
    if (failed_) {
      exposures_.clear();
      achievements_.clear();
      pendingCount_ = 0;
      return Future.value();
    }

    final Completer<void> result = Completer<void>();
    // Recorded before the publisher runs: an error logger that retries from
    // a failure then waits for this flush, and close() waits for the retry.
    final Future<void> future = result.future;
    final bool nested = _publisherRunning;
    if (nested) {
      _nestedSends++;
    }
    _inFlightFlushes.add(future);
    future
        .then((_) {}, onError: (_) {})
        .whenComplete(() => _inFlightFlushes.remove(future));

    _sendNext(result, nested, null, 0);
    return future;
  }

  // Sends one batch of a flush, then the next once it is delivered. A
  // switchback exposure whose serving was read before a unit was added goes
  // first, with the units of that read, one batch per set of units in queue
  // order; everything else follows with the current units. The Collector
  // resolves the serving unit again from a publish's units, so a unit added
  // since could make it drop the exposure or record it under another unit
  // (php-sdk Context::publishEarlierSwitchbackUnits). A batch that fails is
  // put back and holds back the rest.
  //
  // [planned] holds the exposures queued when the current pass started. Those
  // a callback queues that need a batch of their own get one more pass; after
  // that the queue waits for the next flush, so a callback that queues one on
  // every send cannot keep a flush running.
  void _sendNext(final Completer<void> result, final bool nested,
      Set<Exposure>? planned, int pass) {
    List<SwitchbackUnit>? served;
    if (_servedUnitsDiffer(null) != null) {
      planned ??= Set.identity()..addAll(exposures_);
      served = _servedUnitsDiffer(planned);
      if (served == null) {
        if (++pass == _switchbackPublishPasses) {
          result.complete();
          return;
        }
        planned = Set.identity()..addAll(exposures_);
        served = _servedUnitsDiffer(planned);
      }
    } else if (pendingCount_ == 0) {
      result.complete();
      return;
    }

    // Drain the batch from the queue before the async publish, so events
    // queued while it is in flight are not resent and a failed batch can be
    // put back in front of them.
    final List<Exposure> exposures;
    final List<GoalAchievement> achievements;
    if (served == null) {
      exposures = List.of(exposures_);
      achievements = List.of(achievements_);
      exposures_.clear();
      achievements_.clear();
    } else {
      final List<SwitchbackUnit> units = served;
      bool sent(final Exposure exposure) {
        final List<SwitchbackUnit>? own = _servedUnits[exposure];
        return own != null &&
            planned!.contains(exposure) &&
            _sameUnits(own, units);
      }

      exposures = exposures_.where(sent).toList();
      achievements = [];
      exposures_.removeWhere(sent);
    }
    final int eventCount = exposures.length + achievements.length;
    pendingCount_ -= eventCount;

    void restore(dynamic error) {
      if (nested) {
        _nestedFailures++;
        _nestedError = error;
      }
      exposures_.insertAll(0, exposures);
      achievements_.insertAll(0, achievements);
      pendingCount_ += eventCount;
      _logError(error);
      result.completeError(error);
    }

    try {
      final List<Unit> units = [];
      for (final SwitchbackUnit unit in served ?? _currentUnits()) {
        units.add(Unit(
            type: unit.type,
            uid: utf8
                .decode(getUnitHash(unit.type, Hashing.hashInput(unit.uid)))));
      }

      final PublishEvent event = PublishEvent(
        hashed: true,
        units: units,
        publishedAt: clock_.millis(),
        exposures: exposures,
        goals: achievements,
        attributes: attributes_.toList(),
      );

      // Restored rather than cleared, so a nested publish() does not hide
      // the outer publisher from a close() it makes afterwards.
      final bool wasPublisherRunning = _publisherRunning;
      _publisherRunning = true;
      try {
        eventHandler_.publish(this, event).future.then((_) {
          if (served == null) {
            result.complete();
            _logEvent(EventType.publish, event);
          } else {
            _logEvent(EventType.publish, event);
            _sendNext(result, nested, planned, pass);
          }
        }, onError: restore);
      } finally {
        _publisherRunning = wasPublisherRunning;
      }
    } catch (error) {
      restore(error);
    }
  }

  List<SwitchbackUnit> _currentUnits() => [
        for (final String unitType in units_.keys)
          SwitchbackUnit(unitType, _unitValue(unitType)!)
      ];

  // The units of the first queued exposure (of [planned], when given) served
  // with units other than the current ones, or null when there is none.
  List<SwitchbackUnit>? _servedUnitsDiffer(final Set<Exposure>? planned) {
    List<SwitchbackUnit>? current;
    for (final Exposure exposure in exposures_) {
      final List<SwitchbackUnit>? served = _servedUnits[exposure];
      if (served != null &&
          (planned == null || planned.contains(exposure)) &&
          !_sameUnits(served, current ??= _currentUnits())) {
        return served;
      }
    }
    return null;
  }

  static bool _sameUnits(
      final List<SwitchbackUnit> a, final List<SwitchbackUnit> b) {
    if (identical(a, b)) {
      return true;
    }
    if (a.length != b.length) {
      return false;
    }
    for (int i = 0; i < a.length; ++i) {
      if (a[i].type != b[i].type || a[i].uid != b[i].uid) {
        return false;
      }
    }
    return true;
  }

  void checkNotClosed() {
    if (closed_) {
      throw Exception("ABSmartly Context is closed");
    } else if (closing_) {
      throw Exception("ABSmartly Context is closing");
    }
  }

  void checkReady(final bool expectNotClosed) {
    ++sdkCallDepth;
    try {
      if (!isReady()) {
        throw Exception("ABSmartly Context is not yet ready");
      } else if (expectNotClosed) {
        checkNotClosed();
      }
    } finally {
      --sdkCallDepth;
    }
  }

  bool experimentMatches(
      final Experiment experiment, final Assignment assignment) {
    return experiment.id == assignment.id &&
        experiment.unitType == assignment.unitType &&
        experiment.iteration == assignment.iteration &&
        experiment.fullOnVariant == assignment.fullOnVariant &&
        const ListEquality()
            .equals(experiment.trafficSplit, assignment.trafficSplit);
  }

  // experimentMatches plus the switchback grid. A switchback serves under the
  // unit its clusters select, so its unit identity is the cluster map
  // compared by _switchbackConfigMatches. On the legacy path a unitType change
  // is part of the switchback identity, so it starts a new generation and the
  // stale epoch's slots are dropped before they get here.
  bool _experimentMatches(
      final ExperimentVariables entry, final Assignment assignment) {
    if (!entry._switchback) {
      return experimentMatches(entry.data, assignment) &&
          !assignment._switchback;
    }
    final Experiment experiment = entry.data;
    return experiment.id == assignment.id &&
        experiment.iteration == assignment.iteration &&
        experiment.fullOnVariant == assignment.fullOnVariant &&
        const ListEquality()
            .equals(experiment.trafficSplit, assignment.trafficSplit) &&
        _switchbackConfigMatches(entry, assignment);
  }

  // Grid identity: a change to any of these re-maps periods or clusters to
  // variants. Carryover and burn windows are analysis-only and deliberately
  // excluded, as are seed and split, which do not invalidate unit assignments
  // either.
  static bool _switchbackConfigMatches(
      final ExperimentVariables entry, final Assignment assignment) {
    if (entry._switchback != assignment._switchback) {
      return false;
    }
    if (!assignment._switchback) {
      return true;
    }
    return entry._grid!.sameAs(assignment._grid!);
  }

  // Whether the Collector's Registry can serve this switchback's schedule: a
  // start that is set, hour aligned and in [0, 10000-01-01) (it is used as
  // served, never rounded), a period > 0 and at least two arms. An unservable
  // schedule only replaces the draw: assignment rules and full-on still apply.
  // A period the Collector cannot read as a 64-bit integer (on the web an
  // int may be 2^63 or more, or infinite: an overflowing JSON number, or a
  // provider-built Experiment) and a non-finite seed are unservable too, so
  // they never reach the draw.
  static bool _switchbackScheduleServable(final ExperimentVariables entry) {
    final int? startAt = entry._grid!.startAt;
    final int? periodMs = entry._grid!.periodMs;
    if (startAt == null ||
        startAt < 0 ||
        startAt >= _switchbackMaxAnchorMs ||
        startAt % _switchbackAnchorAlignmentMs != 0) {
      return false;
    }
    if (periodMs == null || periodMs <= 0 || (_isWeb && periodMs >= _twoTo63)) {
      return false;
    }
    return entry.data.seedHi.isFinite &&
        entry.data.seedLo.isFinite &&
        entry.data.split.length >= 2;
  }

  // periodIndex = floorDiv(now - switchbackStartAt, switchbackPeriodMs), as
  // the Collector computes it. Null before the start, for an unservable
  // schedule and for a cluster map taking the legacy path. now - startAt is
  // non-negative and below 2^53 for any real clock, so the division is exact
  // on the web too.
  static int? _currentSwitchbackPeriod(
      final ExperimentVariables entry, final int now) {
    ContextCounters.switchbackPeriodLookups++;
    if (!entry._switchbackServable || entry._switchbackSources == null) {
      return null;
    }
    final int startAt = entry._grid!.startAt!;
    if (now < startAt) {
      return null;
    }
    return (now - startAt) ~/ entry._grid!.periodMs!;
  }

  // Port of the Collector's ContextAPI.switchbackServing at `now` (see
  // SwitchbackServing). The cluster is resolved whether or not the schedule
  // can be drawn now (pre-start or an unservable schedule), as the Collector
  // does, so assignment rules and full-on still see the serving unit. A
  // missing, empty or unreadable cluster map takes the Collector's legacy
  // path: an ineligible control under a unit of the declared unitType, if set.
  SwitchbackServing _resolveSwitchbackServing(
      final ExperimentVariables entry, final int now,
      [final List<SwitchbackUnit>? servedUnits]) {
    ContextCounters.switchbackServingResolutions++;
    final List<SwitchbackUnit> units = servedUnits ?? _currentUnits();
    final List<SwitchbackSource>? sources = entry._switchbackSources;
    if (sources == null) {
      return SwitchbackServing.legacy(entry.data.unitType, units);
    }
    return SwitchbackServing.resolve(sources, entry._grid!.clusterValues, units,
        (SwitchbackAttributePath path) => _readClusterPath(path, now), now);
  }

  // The slot's serving resolution: reused when this slot already read it
  // (unless no linked unit was set then), otherwise read now.
  SwitchbackServing _switchbackServing(final ExperimentVariables entry,
      final SwitchbackServing? cached, final int now) {
    if (cached != null && cached.status != SwitchbackStatus.absent) {
      return cached;
    }
    return _resolveSwitchbackServing(entry, now);
  }

  // The unit type a switchback with no serving unit is recorded under (an
  // override is still exposed): the first linked type of a readable cluster
  // map, otherwise the declared unitType the legacy path reads.
  static String _switchbackFallbackUnitType(final ExperimentVariables entry) {
    final List<SwitchbackSource>? sources = entry._switchbackSources;
    return sources != null ? sources.first.unitType : entry.data.unitType;
  }

  // The cluster key at [path] the Collector reads with an exposure at `now`
  // (ContextAPI.extractAttributes): for each attribute name, the attribute
  // set at or before now with the greatest setAt (a tie goes to the one set
  // last); then names are trimmed, and when spellings trim to the same name
  // the Collector keeps whichever its HashMap lists last. A path whose
  // spellings give different keys is [SwitchbackServing.conflicting].
  // System attributes are not attributes set on the context, so a path never
  // reads them.
  Object? _readClusterPath(final SwitchbackAttributePath path, final int now) {
    final Map<String, Attribute> latest = {};
    for (final Attribute attribute in attributes_) {
      if (attribute.setAt <= now && javaTrim(attribute.name) == path.rootKey) {
        final Attribute? previous = latest[attribute.name];
        if (previous == null || attribute.setAt >= previous.setAt) {
          latest[attribute.name] = attribute;
        }
      }
    }
    final Iterator<Attribute> candidates = latest.values.iterator;
    if (!candidates.moveNext()) {
      return null;
    }
    final String? key = SwitchbackClusterKeys.normalize(
        path.resolveAttribute(candidates.current.value));
    while (candidates.moveNext()) {
      if (SwitchbackClusterKeys.normalize(
              path.resolveAttribute(candidates.current.value)) !=
          key) {
        return SwitchbackServing.conflicting;
      }
    }
    return key;
  }

  // The seed of the switchback draw: (seedHi << 32) | (seedLo & 0xffffffff),
  // as a signed 64-bit value.
  static BigInt _switchbackSeed(final Experiment experiment) {
    return (BigInt.from(experiment.seedHi).toSigned(32) << 32) |
        (BigInt.from(experiment.seedLo) & _uint32Mask);
  }

  // Switchback identity: id, iteration, the ordered cluster map, the cluster
  // value allow-list, startAt, periodMs and design, i.e. every input to the
  // period grid and the cluster key, plus unitType when either side takes the
  // legacy path. Seed, split and analysis-only fields are excluded. installed
  // is always a switchback; an absent or unit-experiment previous definition
  // has no identity to keep.
  static bool _sameSwitchbackIdentity(final ExperimentVariables? previous,
      final ExperimentVariables installed) {
    if (previous == null || !previous._switchback) {
      return false;
    }
    final _SwitchbackGrid a = previous._grid!;
    final _SwitchbackGrid b = installed._grid!;
    return a.id == b.id &&
        a.iteration == b.iteration &&
        a.sameAs(b) &&
        ((previous._switchbackSources != null &&
                installed._switchbackSources != null) ||
            a.unitType == b.unitType);
  }

  // A unit experiment's identity, what a cached unit assignment is validated
  // against (see experimentMatches), as each was installed: a provider may
  // edit the same Experiment and install it again.
  static bool _sameUnitIdentity(final ExperimentVariables? previous,
      final ExperimentVariables installed) {
    final List<Object?>? a = previous?._unitIdentity;
    return a != null &&
        const DeepCollectionEquality().equals(a, installed._unitIdentity);
  }

  // Hands a name's slots to the switchback being read. An equal definition,
  // whatever its generation (a copy, or one installed under another name),
  // keeps them, but for those a replacement retired; any other starts afresh.
  void _claimSlots(
      final String experimentName, final ExperimentVariables entry) {
    final _SwitchbackEpoch? epoch = _switchbackEpochs[experimentName];
    if (epoch == null || epoch.generation == entry._switchbackGeneration) {
      return;
    }
    if (_sameSwitchbackIdentity(epoch.definition, entry)) {
      if (epoch.replaced) {
        _dropReplacedSlots(experimentName);
      }
      epoch.generation = entry._switchbackGeneration;
    } else {
      _dropSwitchbackEpoch(experimentName);
    }
  }

  void _dropSwitchbackEpoch(final String experimentName) {
    final _SwitchbackEpoch? epoch = _switchbackEpochs.remove(experimentName);
    if (epoch != null) {
      for (final int period in epoch.periods) {
        assignmentCache_.remove(_switchbackCacheKey(experimentName, period));
      }
      _unscheduledSlots.remove(experimentName);
    }
  }

  // Records the slots exposed before the installed definition changed.
  void _markReplaced(final String experimentName) {
    final _SwitchbackEpoch? epoch = _switchbackEpochs[experimentName];
    if (epoch == null) {
      return;
    }
    epoch.replaced = true;
    epoch.exposedBefore.clear();
    for (final int? period in [null, ...epoch.periods]) {
      final Assignment? slot = period == null
          ? _unscheduledSlots[experimentName]
          : assignmentCache_[_switchbackCacheKey(experimentName, period)];
      if (slot != null && slot.exposed) {
        epoch.exposedBefore.add(slot);
      }
    }
  }

  // Drops every slot but those first exposed since the replacement.
  @pragma('vm:never-inline')
  void _dropReplacedSlots(final String experimentName) {
    final _SwitchbackEpoch epoch = _switchbackEpochs[experimentName]!;
    bool keeps(final Assignment? slot) =>
        slot != null && slot.exposed && !epoch.exposedBefore.contains(slot);
    if (!keeps(_unscheduledSlots[experimentName])) {
      _unscheduledSlots.remove(experimentName);
    }
    epoch.periods.removeWhere((period) {
      final String key = _switchbackCacheKey(experimentName, period);
      final bool drop = !keeps(assignmentCache_[key]);
      if (drop) {
        assignmentCache_.remove(key);
      }
      return drop;
    });
    epoch.replaced = false;
    epoch.exposedBefore.clear();
  }

  static String _switchbackCacheKey(
          final String experimentName, final int periodIndex) =>
      '$experimentName$_switchbackKeySeparator$periodIndex';

  // Records a switchback resolution under the current epoch. At most
  // _switchbackRetainedPeriods period indices are kept; the lowest index other
  // than periodIndex is evicted, so the entry just installed always survives.
  // Exposure dedup therefore holds only within the retained window:
  // re-entering an evicted period (clock rewind) creates one new assignment
  // for it, which then stays cached like any other.
  void _retainSwitchbackPeriod(final String experimentName,
      final ExperimentVariables entry, final int? periodIndex) {
    final _SwitchbackEpoch epoch =
        _switchbackEpochs[experimentName] ??= _SwitchbackEpoch(entry);
    if (periodIndex == null) {
      return;
    }
    if (!epoch.periods.contains(periodIndex)) {
      epoch.periods.add(periodIndex);
      epoch.periods.sort();
    }
    while (epoch.periods.length > _switchbackRetainedPeriods) {
      int evicted = epoch.periods.first;
      if (evicted == periodIndex) {
        evicted = epoch.periods[1];
      }
      epoch.periods.remove(evicted);
      assignmentCache_.remove(_switchbackCacheKey(experimentName, evicted));
    }
  }

  // Port of the Collector's switchback branch of ContextAPI (R33), as in
  // java-sdk Context.resolveSwitchbackAssignment: the serving resolution
  // decides whether the experiment applies and under which unit. For an
  // eligible cluster the Collector's assignExperiment order follows:
  // assignment rules (a split rule randomizes over the serving unit),
  // audience, full-on, traffic (sticky on the serving unit's hash), then
  // custom assignment and the switchback draw over the raw cluster key.
  // Holdouts never apply to a switchback. Only the draw needs a current
  // period: pre-start or with an unservable schedule the result is an
  // ineligible control that records nothing, while rules, audience and
  // full-on are unaffected.
  void _resolveSwitchbackAssignment(
      final Assignment assignment,
      final ExperimentVariables entry,
      final SwitchbackServing? cachedServing,
      final int? custom,
      final int? periodIndex,
      final int now) {
    final Experiment data = entry.data;
    assignment._grid = entry._grid;
    assignment._ruleKey = entry._ruleKey;
    assignment._customAssignment = custom;
    assignment.id = data.id;
    assignment.iteration = data.iteration;
    assignment.trafficSplit = data.trafficSplit;
    assignment.fullOnVariant = data.fullOnVariant;

    final SwitchbackServing serving =
        _switchbackServing(entry, cachedServing, now);
    assignment._switchbackServing = serving;
    assignment.variant = 0;
    if (serving.status == SwitchbackStatus.absent) {
      assignment.unitType = _switchbackFallbackUnitType(entry);
      assignment.eligible = false;
      assignment._switchbackSilent = true;
      return;
    }

    final SwitchbackUnit unit = serving.unit!;
    assignment.unitType = unit.type;
    assignment.assigned = true;
    if (serving.status == SwitchbackStatus.ineligible) {
      assignment.eligible = false;
      assignment._switchbackSilent = true;
      return;
    }

    final _RuleResult? rule = entry._ruleKey.isNotEmpty
        ? _resolveRule(entry, _getAttributesMap(), false, unitType: unit.type)
        : null;
    assignment._ruleVariant = rule?.variant;
    assignment._isRuleMissingUnit = rule?.isMissingUnit ?? false;
    if (rule != null) {
      assignment.assigned = false;
      assignment._ruleOverride = true;
      assignment.variant = rule.variant;
      return;
    }

    if (data.audience != null && data.audience!.isNotEmpty) {
      final Result? match =
          audienceMatcher_.evaluate(data.audience!, _getAttributesMap());
      if (match != null) {
        assignment.audienceMismatch = !match.get();
      }
    }
    if (data.audienceStrict && assignment.audienceMismatch) {
      assignment.assigned = false;
      return;
    }
    if (data.fullOnVariant != 0) {
      assignment.variant = data.fullOnVariant;
      assignment.fullOn = true;
      return;
    }
    if (periodIndex == null) {
      // Pre-start or an unservable schedule: no draw, so control and no
      // exposure.
      assignment.eligible = false;
      assignment._switchbackSilent = true;
      return;
    }

    final VariantAssigner assigner = getVariantAssigner(
        unit.type, getUnitHash(unit.type, Hashing.hashInput(unit.uid)));
    if (assigner.assign(
            data.trafficSplit, data.trafficSeedHi, data.trafficSeedLo) !=
        1) {
      // A traffic miss on an eligible cluster is recorded, as for a unit
      // experiment.
      assignment.eligible = false;
      return;
    }
    if (custom != null) {
      assignment.variant = custom;
      assignment.custom = true;
      return;
    }
    assignment.variant = SwitchbackAssigner.assign(serving.clusterKey!,
        BigInt.from(periodIndex), _switchbackSeed(data), data.split.length);
  }

  // System attributes (application, environment) first, then user attributes
  // overlaid on top, so a user-set value always wins, even one set after an
  // assignment was cached (the attrsSeq_ bump invalidates it). This map is what
  // audience filters and rule conditions evaluate against. Built only when one
  // of them needs it, and once per attrsSeq_ (JS _getAttributesMap). Readers
  // must not modify it.
  Map<String, dynamic> _getAttributesMap() {
    final Map<String, dynamic>? cached = _attrsMapCache;
    if (cached != null && _attrsMapCacheSeq == _attrsSeq) {
      return cached;
    }
    ContextCounters.attributesMapBuilds++;
    final Map<String, dynamic> attrs = {};
    attrs.addAll(_systemAttributes);
    for (final Attribute attr in attributes_) {
      attrs[attr.name] = attr.value;
    }
    _attrsMapCache = attrs;
    _attrsMapCacheSeq = _attrsSeq;
    return attrs;
  }

  // Everything a rule's outcome depends on besides the attributes and units:
  // a refresh that changes any of it re-resolves the rules. Built once per
  // experiment when its data is installed, never per read.
  String _ruleKey(final Experiment experiment) {
    final String? rules = experiment.assignmentRules;
    if (rules == null || rules.isEmpty) {
      return "";
    }
    ContextCounters.ruleKeyBuilds++;
    return "$rules:$_environmentName:${experiment.variants.length}:"
        "${experiment.seedHi}:${experiment.seedLo}";
  }

  // The variant of the first assignment rule that matches, or null when none
  // does or the matched rule cannot be applied: an assign variant out of
  // bounds, or a split whose value count differs from the variant count. A
  // split rule matched while the experiment's unit is missing gives the
  // experiment's own no-unit result (its full-on variant, otherwise 0).
  // A switchback's split rule randomizes over its serving unit [unitType]
  // (the Collector resets its assigner to the serving unit).
  List _parseRules(final Experiment experiment) {
    ContextCounters.ruleParses++;
    return audienceMatcher_.parseRules(experiment.assignmentRules ?? "") ??
        const [];
  }

  _RuleResult? _resolveRule(final ExperimentVariables entry,
      final Map<String, dynamic> attrs, final bool unitPinnedMissing,
      {String? unitType}) {
    final Experiment experiment = entry.data;
    final int variantCount = experiment.variants.length;
    // Parsed once per installed experiment; invalid rules are cached as an
    // empty list so they are not parsed again until the next refresh. A
    // definition an override wraps shares its source's cache.
    final ExperimentVariables owner = entry._rulesOwner ?? entry;
    final List rules = owner._rules ??= _parseRules(experiment);
    ContextCounters.ruleEvaluations++;
    final RuleAction? action =
        audienceMatcher_.evaluateParsedRules(rules, _environmentName, attrs);
    if (action == null) {
      return null;
    }

    final int? variant = action.variant;
    if (variant != null) {
      return (variant >= 0 && variant < variantCount)
          ? _RuleResult(variant, false)
          : null;
    }

    final List<double> split = action.split!;
    if (split.length != variantCount) {
      return null;
    }

    final String ruleUnitType = unitType ?? experiment.unitType;
    final Object? uid = unitPinnedMissing ? null : _unitValue(ruleUnitType);
    if (uid == null) {
      return _RuleResult(experiment.fullOnVariant, true);
    }

    final VariantAssigner assigner = getVariantAssigner(
        ruleUnitType, getUnitHash(ruleUnitType, Hashing.hashInput(uid)));
    return _RuleResult(
        assigner.assign(split, experiment.seedHi, experiment.seedLo), false);
  }

  // Only the (id, iteration) of each holdout, in order: a same-iteration seed
  // or split edit must not force a duplicate exposure (JS context.ts
  // holdoutSetMatches). Compared against the values recorded when the
  // assignment was resolved, so a holdout instance edited and installed again
  // is still seen as changed.
  static bool _holdoutSetMatches(
      final ExperimentVariables experiment, final Assignment assignment) {
    ContextCounters.holdoutSetComparisons++;
    final List<ContextHoldout>? fresh = experiment._holdouts;
    final List<int>? pinned = assignment._holdoutIdentity;
    if (fresh == null || pinned == null || fresh.length * 2 != pinned.length) {
      return false;
    }
    for (int i = 0; i < fresh.length; i++) {
      if (fresh[i].id != pinned[2 * i] ||
          fresh[i].iteration != pinned[2 * i + 1]) {
        return false;
      }
    }
    // Later reads of this install match by identity. The holdouts the arms
    // were resolved with are kept for publishing.
    assignment._holdoutsSeen = fresh;
    return true;
  }

  // JS context.ts isHeldOutBy.
  static bool _isHeldOutBy(
      final int holdoutVariant, final int armCount, final int fullOnVariant) {
    if (holdoutVariant == 0) {
      return true;
    }
    if (armCount == 3 && holdoutVariant == 1) {
      return fullOnVariant == 0;
    }
    return false;
  }

  // A holdout's arm is hashed with the covered experiment's unit type, cached
  // per (holdout, unit type) and kept while the holdout's iteration is
  // unchanged, so a same-iteration seed or split edit neither re-randomizes
  // nor re-exposes. Null while the unit is not set (JS context.ts
  // _getHoldoutAssignment).
  _HoldoutAssignment? _getHoldoutAssignment(
      final ContextHoldout live, final String unitType) {
    ContextCounters.holdoutAssignmentLookups++;
    final _HoldoutAssignment? cached =
        _holdoutAssignmentCache[live.id]?[unitType];
    if (cached != null && cached.iteration == live.iteration) {
      return cached;
    }

    final Object? uid = _unitValue(unitType);
    if (uid == null) {
      return null;
    }

    final VariantAssigner assigner = getVariantAssigner(
        unitType, getUnitHash(unitType, Hashing.hashInput(uid)));
    final _HoldoutAssignment assignment = _HoldoutAssignment(
        live.id,
        live.iteration,
        unitType,
        assigner.assign(live.split, live.seedHi, live.seedLo),
        live.split.length);
    (_holdoutAssignmentCache[live.id] ??= {})[unitType] = assignment;
    return assignment;
  }

  bool _audienceMatches(
      final ExperimentVariables entry, final Assignment assignment) {
    final Experiment experiment = entry.data;
    final String key = entry._ruleKey;
    final String cachedKey = assignment._ruleKey ?? "";
    bool ruleKeyChanged = false;
    if (!identical(key, cachedKey)) {
      ContextCounters.ruleKeyComparisons++;
      if (key == cachedKey) {
        assignment._ruleKey = key;
      } else {
        ruleKeyChanged = true;
      }
    }

    if (ruleKeyChanged &&
        key.isEmpty &&
        (assignment._ruleVariant != null || assignment._ruleOverride)) {
      return false;
    }

    if (_attrsSeq > assignment._attrsSeq || ruleKeyChanged) {
      final bool hasAudience = !assignment._ruleOverride &&
          experiment.audience != null &&
          experiment.audience!.isNotEmpty;

      if (key.isNotEmpty) {
        // An exposed split resolved without its unit keeps resolving as if the
        // unit were still missing, so a unit set afterwards cannot switch the
        // variant the user already saw.
        final bool unitPinnedMissing =
            assignment.exposed && assignment._isRuleMissingUnit;
        final _RuleResult? rule = _resolveRule(
            entry, _getAttributesMap(), unitPinnedMissing,
            unitType: assignment._switchback ? assignment.unitType : null);
        if (rule?.variant != assignment._ruleVariant) {
          return false;
        }
        assignment._isRuleMissingUnit = rule?.isMissingUnit ?? false;
      }

      if (hasAudience) {
        final Result? match = audienceMatcher_.evaluate(
            experiment.audience!, _getAttributesMap());
        // An indeterminate (null) result keeps the cached flag.
        final bool newAudienceMismatch =
            match != null ? !match.get() : assignment.audienceMismatch;
        if (newAudienceMismatch != assignment.audienceMismatch) {
          return false;
        }
      }
      assignment._ruleKey = key;
      assignment._attrsSeq = _attrsSeq;
    }
    return true;
  }

  // A warm, current unit slot of an exact Context over its own index, or
  // null. Only SDK-owned state is read and no SDK method a subclass
  // or the app can override is involved, so nothing can run in between: such
  // a read needs neither a timestamp frame nor a clock handoff, which only a
  // switchback resolution uses. The reads getAssignment would make are the
  // same ones, and a miss takes the full path.
  @pragma('vm:prefer-inline')
  Assignment? _plainUnitHit(final String experimentName) {
    final Assignment? hit = _plainUnitSlot(experimentName);
    if (hit != null) {
      ContextCounters.assignmentLookups++;
      ContextCounters.plainUnitHits++;
    }
    return hit;
  }

  @pragma('vm:prefer-inline')
  Assignment? _plainUnitSlot(final String experimentName) {
    if (!_exact || !identical(index_, _sdkIndex)) {
      return null;
    }
    final Assignment? cached = assignmentCache_[experimentName];
    if (cached is! _SdkAssignment ||
        cached.grid != null ||
        (cached.separate &&
            (_isHiddenResult(cached) || _hasPendingSlots(experimentName)))) {
      return null;
    }
    final ExperimentVariables? experiment = _sdkIndex[experimentName];
    // Rules and audiences are re-evaluated only on the full path: the
    // configured AudienceMatcher may run customer code.
    if (experiment != null &&
        (experiment._switchback ||
            _attrsSeq > cached._attrsSeq ||
            !identical(experiment._ruleKey, cached._ruleKey ?? ""))) {
      return null;
    }
    return _isUnitAssignmentCurrent(cached, cassignments_[experimentName],
            overrides_[experimentName], experiment)
        ? cached
        : null;
  }

  // getVariableAssignment's answer when every candidate it would read is a
  // [_plainUnitHit]. A switchback candidate is never one, so a key served
  // only by unit experiments reads no clock, as before switchbacks.
  Assignment? _plainVariableHit(final String key) {
    if (!_exact || !identical(indexVariables_, _sdkIndexVariables)) {
      return null;
    }
    final List<ExperimentVariables>? candidates = indexVariables_[key];
    if (candidates == null) {
      return null;
    }
    for (int i = 0; i < candidates.length; ++i) {
      final Assignment? assignment = _plainUnitSlot(candidates[i].data.name);
      if (assignment == null) {
        return null;
      }
      if (assignment.assigned ||
          assignment.overridden ||
          assignment._ruleOverride) {
        ContextCounters.variableCandidateLookups++;
        ContextCounters.assignmentLookups += i + 1;
        ContextCounters.plainUnitHits += i + 1;
        return assignment;
      }
    }
    return null;
  }

  Assignment getAssignment(final String experimentName) {
    ContextCounters.assignmentLookups++;
    // A variable lookup's clock reading, for its candidate only and taken
    // before anything else, so any other read nested in the lookup (from a
    // getAssignment or getExperiment override, or an event hook) reads the
    // clock itself.
    int? now;
    final String? lookupFor = _lookupFor;
    if (lookupFor != null &&
        sdkCallDepth == _lookupDepth &&
        experimentName == lookupFor) {
      now = _lookupNow;
      _lookupFor = null;
      _lookupNow = null;
    }
    // A unit slot never belongs to a switchback epoch and does not need to
    // record a resolution timestamp: it is stamped when exposure is queued.
    // The slot it rejects is not checked again. The lookup goes through
    // getExperiment, as 2.x did, so an override that hides an experiment
    // applies to a warm slot too.
    final int depth = sdkCallDepth;
    ++sdkCallDepth;
    try {
      // Read the caller-controlled inputs before getExperiment, as 2.x did:
      // an override of it can change them for later reads, not this one.
      final Assignment? unitSnapshot = assignmentCache_[experimentName];
      final int? custom = cassignments_[experimentName];
      final int? override = overrides_[experimentName];
      // Installs are tracked on the SDK's own index, so only getExperiment
      // reads index_, as in 2.x: a caller-supplied index_ may run customer
      // code on each read. setData replaces the SDK index rather than
      // changing it, so the one in place before the lookup still holds the
      // definition the slot was read under.
      final Map<String, ExperimentVariables> beforeIndex = _sdkIndex;
      final int resolutionsBefore = _resolutions;
      ExperimentVariables? experiment = getExperiment(experimentName);
      final bool reinstalled = !identical(beforeIndex, _sdkIndex);
      // Without an install during the lookup, a unit decision is checked
      // exactly as in 2.x, unless the name's other slots need retiring.
      // A definition the SDK did not build may still be a switchback (see
      // _withGrid); one it built carries its grid.
      if (!reinstalled &&
          (experiment == null || !experiment._switchback) &&
          (!_isSwitchbackName(experimentName) ||
              (experiment != null &&
                  experiment._built &&
                  !_hasPendingSlots(experimentName) &&
                  (unitSnapshot == null || !_isHiddenResult(unitSnapshot)))) &&
          (experiment == null || !_isCustomSwitchback(experiment))) {
        ContextCounters.unitLookupChecks++;
        final Assignment? cached = unitSnapshot;
        Assignment? rejected;
        if (cached != null && !cached._switchback) {
          if (_isUnitAssignmentCurrent(cached, custom, override, experiment)) {
            return cached;
          }
          rejected = cached;
        }
        return _getAssignment(experimentName, experiment,
            _sdkIndex[experimentName], now, custom, override,
            rejected: rejected);
      }
      experiment = _withGrid(experimentName, experiment);
      final ExperimentVariables? current = _sdkIndex[experimentName];
      final bool servesSwitchback =
          experiment != null && experiment._switchback;
      final bool servesInstalled =
          servesSwitchback && identical(experiment._grid, current?._grid);
      // Installing a switchback separated its slots; serving one does it here,
      // for the name read, which need not be the definition's.
      if (servesSwitchback && !servesInstalled) {
        _separateSlots(experimentName);
      }
      final bool separateSlots =
          servesSwitchback || _isSwitchbackName(experimentName);
      if (separateSlots &&
          !servesSwitchback &&
          _switchbackEpochs[experimentName]?.replaced == true) {
        _dropReplacedSlots(experimentName);
      }
      if (experiment != null) {
        // A visible read ends the hidden interval, whichever slot serves it.
        if (_hiddenFallbacks.isNotEmpty) {
          _hiddenFallbacks.remove(experimentName);
        }
      } else if (separateSlots) {
        return _getHiddenAssignment(experimentName, beforeIndex[experimentName],
            current, unitSnapshot, custom, override);
      }
      // A lookup that installed data is read under the definition it looked
      // up before, as 2.x read the returned one, unless it returned the
      // installed switchback (possibly wrapped or copied): then its slots,
      // including any exposure the override already queued, serve the read.
      // A switchback served with a grid of its own was derived under the
      // data installed now, so it is read under that too, unless it is a
      // copy of the definition installed before.
      final ExperimentVariables? installed = servesInstalled
          ? current
          : reinstalled
              ? _installedFor(experiment, current, beforeIndex[experimentName])
              : current;
      Assignment? rejected;
      if (experiment == null || !experiment._switchback) {
        final Assignment? cached = unitSnapshot;
        // Checked against the definition the lookup returned, as in 2.x,
        // even when the lookup installed new data.
        if (cached != null &&
            !cached._switchback &&
            !(separateSlots && _isHiddenResult(cached))) {
          if (_isUnitAssignmentCurrent(cached, custom, override, experiment)) {
            // The install may have dropped it: the next read of the same
            // definition finds it again.
            if (separateSlots && reinstalled) {
              assignmentCache_[experimentName] ??= cached;
            }
            return cached;
          }
          rejected = cached;
        }
      }
      final Assignment assignment = _getAssignment(
          experimentName, experiment, installed, now, custom, override,
          rejected: rejected, resolutionsBefore: resolutionsBefore);
      if (assignment._switchback) {
        _guard.record(depth, assignment, assignment._resolvedAt);
      }
      return assignment;
    } finally {
      --sdkCallDepth;
    }
  }

  // A read whose lookup answered null for a name that is, or was, a
  // switchback's. One fallback serves the whole hidden interval, across clock
  // periods and equivalent installs; it has its own slot, so it is never
  // taken for a unit decision.
  @pragma('vm:never-inline')
  Assignment _getHiddenAssignment(
      final String experimentName,
      final ExperimentVariables? before,
      final ExperimentVariables? current,
      final Assignment? unitSnapshot,
      final int? custom,
      final int? override) {
    // A caller-owned assignment serves the name whatever the lookup hides.
    // With nothing installed there is nothing to hide: the cached decision
    // still serves the name, as in 2.x.
    if (unitSnapshot != null &&
        (unitSnapshot is! _SdkAssignment || current == null) &&
        _isUnitAssignmentCurrent(unitSnapshot, custom, override, null)) {
      return unitSnapshot;
    }
    final _HiddenFallback? held = _hiddenFallbacks[experimentName];
    if (held != null &&
        held.generation == before?._switchbackGeneration &&
        _isUnitAssignmentCurrent(held.assignment, custom, override, null)) {
      return held.assignment;
    }
    final _SdkAssignment assignment = _SdkAssignment()
      ..resolution = ++_resolutions
      ..name = experimentName
      ..eligible = true
      .._attrsSeq = _attrsSeq;
    if (override != null) {
      assignment
        ..overridden = true
        ..variant = override;
    }
    // A lookup that replaced the definition keeps the fallback a read under
    // the new one already cached.
    if (held == null ||
        before?._switchbackGeneration == current?._switchbackGeneration) {
      _hiddenFallbacks[experimentName] =
          _HiddenFallback(assignment, current?._switchbackGeneration);
    }
    return assignment;
  }

  // The definition a lookup that installed data is read under: the current
  // one for a switchback served with a grid derived under that data, the one
  // installed before for anything else, copies of it included. Rare, so kept
  // out of getAssignment.
  @pragma('vm:never-inline')
  static ExperimentVariables? _installedFor(
          final ExperimentVariables? experiment,
          final ExperimentVariables? current,
          final ExperimentVariables? before) =>
      experiment != null &&
              experiment._switchback &&
              !_sameSwitchbackIdentity(before, experiment)
          ? current
          : before;

  // An override may answer with its own ExperimentVariables over the data
  // setData installed; 2.x read only its public fields. A switchback is
  // served with the installed definition's grid, or with one built for that
  // Experiment once, so the wrapper serves what the definition serves.
  ExperimentVariables? _withGrid(
      final String experimentName, final ExperimentVariables? experiment) {
    if (experiment == null || experiment._grid != null || experiment._built) {
      return experiment;
    }
    ContextCounters.customDefinitionChecks++;
    final Experiment data = experiment.data;
    final ExperimentVariables? current = _sdkIndex[data.name];
    // A wrapper over an installed definition's own data is served as that
    // definition, from what setData took, as an unwrapped read is, whatever
    // was edited in place since.
    if (current != null && identical(current.data, data)) {
      if (!current._switchback) {
        return experiment;
      }
      return ExperimentVariables()
        ..data = data
        ..variables = experiment.variables
        .._ruleKey = current._ruleKey
        .._rulesOwner = current
        .._holdouts = current._holdouts
        .._grid = current._grid
        .._switchbackSources = current._switchbackSources
        .._switchbackServable = current._switchbackServable
        .._switchbackGeneration = current._switchbackGeneration;
    }
    if (data.randomizationType != _randomizationSwitchback) {
      return experiment;
    }
    // The grid, rule key and schedule follow what the served data says now.
    // They are rebuilt only when one of their inputs changed, so a warm read
    // through an override builds nothing.
    final _ServedSwitchback? held = _servedSwitchbacks[experimentName];
    final _ServedSwitchback served;
    if (held != null && held.matches(data, _environmentName)) {
      served = held;
    } else {
      ContextCounters.servedGridBuilds++;
      final _SwitchbackGrid grid = _SwitchbackGrid(data);
      final ExperimentVariables built = ExperimentVariables()
        ..data = data
        .._ruleKey = _ruleKey(data)
        .._grid = grid
        .._switchbackSources =
            SwitchbackServing.sources(data.switchbackClusters);
      built._switchbackServable = _switchbackScheduleServable(built);
      // A definition with the installed switchback's identity is that
      // switchback, and shares its grid and slots. Any other keeps one
      // generation per name while its identity and the installed definition
      // hold, so equal definitions, however often rebuilt, share their slots;
      // a changed one, or one read across an install, starts afresh, as a
      // unit experiment an override serves is exposed again after a refresh
      // in 2.x.
      if (current != null && _sameSwitchbackIdentity(current, built)) {
        built
          .._grid = current._grid
          .._switchbackSources = current._switchbackSources
          .._switchbackGeneration = current._switchbackGeneration;
      } else if (held != null &&
          _sameSwitchbackIdentity(held.definition, built)) {
        built
          .._grid = held.definition._grid
          .._switchbackSources = held.definition._switchbackSources
          .._switchbackGeneration = held.definition._switchbackGeneration;
      } else {
        built._switchbackGeneration = ++_switchbackGenerationCounter;
      }
      served = _ServedSwitchback(built, grid, data, _environmentName);
      _servedSwitchbacks[experimentName] = served;
    }
    final ExperimentVariables definition = served.definition;
    return ExperimentVariables()
      ..data = data
      ..variables = experiment.variables
      .._ruleKey = definition._ruleKey
      .._rulesOwner = definition
      .._grid = definition._grid
      .._switchbackSources = definition._switchbackSources
      .._switchbackServable = definition._switchbackServable
      .._switchbackGeneration = definition._switchbackGeneration;
  }

  bool _isCustomSwitchback(final ExperimentVariables experiment) {
    if (experiment._built) {
      return false;
    }
    ContextCounters.customDefinitionChecks++;
    return experiment.data.randomizationType == _randomizationSwitchback;
  }

  late final _Guard _guard = _guardOf(this);

  int _resolutions = 0;

  // Every name a switchback was installed or served under. From then on its
  // unit, pre-anchor, scheduled and hidden results have separate slots.
  final Set<String> _switchbackNames = {};

  // A null lookup's result cached while the name had one slot is not a unit
  // decision, so it does not stay in the unit slot.
  @pragma('vm:never-inline')
  void _separateSlots(final String experimentName) {
    if (_switchbackNames.add(experimentName)) {
      final Assignment? cached = assignmentCache_[experimentName];
      if (cached != null && _isHiddenResult(cached)) {
        assignmentCache_.remove(experimentName);
      } else if (cached is _SdkAssignment) {
        cached.separate = true;
      }
    }
  }

  bool _isSwitchbackName(final String experimentName) =>
      _switchbackNames.isNotEmpty && _switchbackNames.contains(experimentName);

  // Whether a visible unit read ends a hidden interval or retires the slots
  // of a replaced switchback.
  bool _hasPendingSlots(final String experimentName) =>
      _hiddenFallbacks.containsKey(experimentName) ||
      _switchbackEpochs[experimentName]?.replaced == true;

  static bool _isHiddenResult(final Assignment assignment) =>
      assignment is _SdkAssignment && assignment.unitType == null;

  // Per name, the result of the hidden interval in progress.
  final Map<String, _HiddenFallback> _hiddenFallbacks = {};

  // Per name read, the definition last served for a switchback only an override
  // carried to a read, holding the generation its slots belong to. Kept while
  // the installed definition of the name is unchanged.
  final Map<String, _ServedSwitchback> _servedSwitchbacks = {};

  int? _lookupNow;
  // The clock reading of the candidate _getAssignmentAt returned last, read
  // by its caller as it returns; null for one the SDK did not return.
  int? _lookupAt;
  String? _lookupFor;
  int _lookupDepth = 0;

  Assignment _getAssignment(
      final String experimentName,
      final ExperimentVariables? experiment,
      final ExperimentVariables? installed,
      int? now,
      final int? custom,
      final int? override,
      {Assignment? rejected,
      int? resolutionsBefore}) {
    ContextCounters.slowAssignmentLookups++;

    // A switchback reads the clock once per resolution: the reading selects
    // the period slot and stamps the exposure (see _queueExposure). Each
    // period has its own slot, keyed by name + U+001F + period index.
    int? periodIndex;
    String cacheKey = experimentName;
    Map<String, Assignment> slots = assignmentCache_;
    if (experiment != null && experiment._switchback) {
      now ??= clock_.millis();
      periodIndex = _currentSwitchbackPeriod(experiment, now);
      if (periodIndex != null) {
        cacheKey = _switchbackCacheKey(experimentName, periodIndex);
      } else {
        slots = _unscheduledSlots;
      }
    }
    bool isInstalledEpoch() {
      final ExperimentVariables? current = _sdkIndex[experimentName];
      return identical(current, installed) ||
          (installed != null &&
              installed._switchback &&
              current != null &&
              current._switchback &&
              current._switchbackGeneration == installed._switchbackGeneration);
    }

    final bool canUseCache = isInstalledEpoch();
    Assignment? cached;
    if (experiment != null && experiment._switchback) {
      if (canUseCache) {
        _claimSlots(experimentName, experiment);
      }
      // A lookup may return the switchback definition it read before an
      // install it made: that generation's slots serve it while still held.
      if (canUseCache ||
          (installed != null &&
              _switchbackEpochs[experimentName]?.generation ==
                  installed._switchbackGeneration)) {
        cached = slots[cacheKey];
      }
    } else if (canUseCache) {
      cached = slots[cacheKey];
    }
    if (cached != null && !identical(cached, rejected)) {
      if (_isAssignmentCurrent(cached, custom, override, experiment)) {
        cached._resolvedAt = now ?? 0;
        return _servedBy(cached, experiment);
      }
    }
    // cache miss or out-dated
    final _SdkAssignment assignment = _SdkAssignment()
      ..resolution = ++_resolutions;
    assignment.name = experimentName;
    assignment.eligible = true;
    assignment._resolvedAt = now ?? 0;
    // Within one period slot the serving unit and cluster key are read once:
    // a slot replaced in the same epoch, e.g. after setAttribute changed the
    // audience, keeps its cluster.
    final SwitchbackServing? cachedServing = cached?._switchbackServing;

    // Resolved for overrides too: the holdouts still publish their exposures.
    final List<ContextHoldout>? holdouts = experiment?._holdouts;
    if (holdouts != null) {
      ContextCounters.coveredAssignmentResolutions++;
      final ExperimentVariables covered = experiment!;
      final String unitType = covered.data.unitType;
      final List<_HoldoutAssignment?> holdoutAssignments =
          List<_HoldoutAssignment?>.generate(holdouts.length,
              (index) => _getHoldoutAssignment(holdouts[index], unitType),
              growable: false);
      assignment._holdouts = holdouts;
      assignment._holdoutsSeen = holdouts;
      assignment._holdoutIdentity = [
        for (final ContextHoldout holdout in holdouts) ...[
          holdout.id,
          holdout.iteration
        ]
      ];
      assignment._holdoutAssignments = holdoutAssignments;
      for (final _HoldoutAssignment? holdoutAssignment in holdoutAssignments) {
        if (holdoutAssignment != null &&
            _isHeldOutBy(holdoutAssignment.variant, holdoutAssignment.armCount,
                covered.data.fullOnVariant)) {
          assignment._suppressed = true;
          break;
        }
      }
    }

    if (override != null) {
      if (experiment != null && experiment._switchback) {
        assignment.id = experiment.data.id;
        assignment._grid = experiment._grid;
        final SwitchbackServing serving =
            _switchbackServing(experiment, cachedServing, now!);
        assignment._switchbackServing = serving;
        assignment.unitType =
            serving.unit?.type ?? _switchbackFallbackUnitType(experiment);
      } else if (experiment != null) {
        assignment.id = experiment.data.id;
        assignment.unitType = experiment.data.unitType;
      }

      assignment.overridden = true;
      assignment.variant = override;
    } else {
      if (experiment != null && experiment._switchback) {
        _resolveSwitchbackAssignment(
            assignment, experiment, cachedServing, custom, periodIndex, now!);
      } else if (experiment != null) {
        final String unitType = experiment.data.unitType;

        final String key = experiment._ruleKey;
        assignment._ruleKey = key;
        final _RuleResult? rule = key.isNotEmpty
            ? _resolveRule(experiment, _getAttributesMap(), false)
            : null;
        assignment._ruleVariant = rule?.variant;
        assignment._isRuleMissingUnit = rule?.isMissingUnit ?? false;

        if (rule == null &&
            !assignment._suppressed &&
            experiment.data.audience != null &&
            experiment.data.audience!.isNotEmpty) {
          final Result? match = audienceMatcher_.evaluate(
              experiment.data.audience!, _getAttributesMap());
          if (match != null) {
            assignment.audienceMismatch = !match.get();
          }
        }

        if (rule != null) {
          // A matching assignment rule is an explicit, author-specified
          // assignment: it wins over audience, traffic, full-on and custom
          // assignments, and is flagged ruleOverride (excluded from analysis).
          assignment.variant = rule.variant;
          assignment._ruleOverride = true;
        } else if (assignment._suppressed) {
          assignment.variant = 0;
        } else if (experiment.data.audienceStrict &&
            assignment.audienceMismatch) {
          assignment.variant = 0;
        } else if (experiment.data.fullOnVariant == 0) {
          final Object? uid = _unitValue(experiment.data.unitType);
          if (uid != null) {
            // A String, so a 2.1 getUnitHash(String, String) override works.
            final Uint8List unitHash =
                getUnitHash(unitType, Hashing.hashInput(uid));

            final VariantAssigner assigner =
                getVariantAssigner(unitType, unitHash);

            final bool eligible = assigner.assign(
                    experiment.data.trafficSplit,
                    experiment.data.trafficSeedHi,
                    experiment.data.trafficSeedLo) ==
                1;
            if (eligible) {
              if (custom != null) {
                assignment.variant = custom;
                assignment.custom = true;
              } else {
                assignment.variant = assigner.assign(experiment.data.split,
                    experiment.data.seedHi, experiment.data.seedLo);
              }
            } else {
              assignment.eligible = false;
              assignment.variant = 0;
            }
            assignment.assigned = true;
          }
        } else {
          assignment.assigned = true;
          assignment.variant = experiment.data.fullOnVariant;
          assignment.fullOn = true;
        }

        assignment.unitType = unitType;
        assignment.id = experiment.data.id;
        assignment.iteration = experiment.data.iteration;
        assignment.trafficSplit = experiment.data.trafficSplit;
        assignment.fullOnVariant = experiment.data.fullOnVariant;
      }
    }

    if ((experiment != null) &&
        assignment.variant >= 0 &&
        (assignment.variant < experiment.data.variants.length)) {
      // A switchback's wrapper may omit an arm's variables: it serves none,
      // as on a warm slot. A unit experiment indexes its list as in 2.x.
      final List<Map<String, dynamic>?> variables = experiment.variables;
      assignment.variables =
          !experiment._switchback || assignment.variant < variables.length
              ? variables[assignment.variant] ?? {}
              : {};
      assignment._hasVariables = true;
    }

    // Resolving may have run an audience matcher that installed data.
    assignment.separate = _isSwitchbackName(experimentName);
    assignment._attrsSeq = _attrsSeq;
    // Equivalent reinstalls keep the epoch, even though their wrappers are
    // new. If a nested read already filled this slot, preserve its exposure
    // state when it also satisfies this read. An incompatible peek has no
    // exposure to preserve.
    // A read under a definition a nested read replaced does not overwrite the
    // slot that read resolved under the installed one, as a unit read does
    // not.
    final bool replacedBeforeWrite =
        !identical(installed, _sdkIndex[experimentName]) &&
            cached is _SdkAssignment &&
            resolutionsBefore != null &&
            cached.resolution > resolutionsBefore &&
            identical(slots[cacheKey], cached);
    if (canUseCache && isInstalledEpoch() && !replacedBeforeWrite) {
      final Assignment? newer = slots[cacheKey];
      if (experiment != null &&
          experiment._switchback &&
          newer != null &&
          !identical(newer, cached)) {
        if (_isAssignmentCurrent(newer, custom, override, experiment) &&
            isInstalledEpoch() &&
            identical(slots[cacheKey], newer)) {
          newer._resolvedAt = now!;
          return _servedBy(newer, experiment);
        }
        if (newer.exposed ||
            !isInstalledEpoch() ||
            !identical(slots[cacheKey], newer)) {
          return assignment;
        }
      }
      slots[cacheKey] = assignment;
      if (experiment != null && experiment._switchback) {
        _retainSwitchbackPeriod(experimentName, experiment, periodIndex);
      }
    } else if (!assignment._switchback) {
      // Cache the returned unit decision unless a nested read filled its slot.
      final Assignment? newer = assignmentCache_[experimentName];
      if (newer == null || identical(newer, rejected)) {
        assignmentCache_[experimentName] = assignment;
      }
    } else if (!canUseCache && experiment != null) {
      _cacheReplacedSwitchback(
          experimentName, experiment, slots, cacheKey, assignment);
    }

    return assignment;
  }

  // Caches the switchback a lookup returned after replacing it, so the next
  // read of it finds its exposure, unless a read under the replacement
  // already cached slots of its own.
  @pragma('vm:never-inline')
  void _cacheReplacedSwitchback(
      final String experimentName,
      final ExperimentVariables experiment,
      final Map<String, Assignment> slots,
      final String cacheKey,
      final Assignment assignment) {
    final _SwitchbackEpoch? epoch = _switchbackEpochs[experimentName];
    if (epoch != null && epoch.generation != experiment._switchbackGeneration) {
      if (!epoch.replaced) {
        return;
      }
      _dropSwitchbackEpoch(experimentName);
    }
    slots[cacheKey] = assignment;
    _retainSwitchbackPeriod(experimentName, experiment,
        _currentSwitchbackPeriod(experiment, assignment._resolvedAt));
  }

  // A switchback slot is shared by the installed definition and the wrappers
  // an override answers with, which may carry variables of their own. A read
  // whose lookup has other variables than those the slot was resolved with
  // gets a view of the slot with them, as a cold read would; the slot, and
  // any Assignment already returned, keep theirs. The view shares the slot's
  // exposure. A unit slot keeps its variables, as in 2.x.
  @pragma('vm:prefer-inline')
  static Assignment _servedBy(
      final Assignment slot, final ExperimentVariables? experiment) {
    if (experiment == null ||
        !experiment._switchback ||
        slot is! _SdkAssignment ||
        !slot._hasVariables) {
      return slot;
    }
    final List<Map<String, dynamic>?> variables = experiment.variables;
    final int variant = slot.variant;
    final Map<String, dynamic>? served =
        variant < variables.length ? variables[variant] : null;
    if (identical(served, slot.variables) ||
        (served == null && slot.variables.isEmpty)) {
      return slot;
    }
    return _viewOf(slot, served);
  }

  static _SlotView _viewOf(
      final _SdkAssignment slot, final Map<String, dynamic>? served) {
    final _SlotView? held = slot.view;
    if (held != null && identical(held.served, served)) {
      return held..resolvedAt = slot.resolvedAt;
    }
    ContextCounters.slotViews++;
    final _SlotView view = _SlotView(slot, served)
      ..id = slot.id
      ..iteration = slot.iteration
      ..fullOnVariant = slot.fullOnVariant
      ..name = slot.name
      ..unitType = slot.unitType
      ..trafficSplit = slot.trafficSplit
      ..variant = slot.variant
      ..assigned = slot.assigned
      ..overridden = slot.overridden
      ..eligible = slot.eligible
      ..fullOn = slot.fullOn
      ..custom = slot.custom
      ..audienceMismatch = slot.audienceMismatch
      .._ruleOverride = slot._ruleOverride
      ..variables = served ?? {}
      .._hasVariables = true
      ..grid = slot.grid
      ..serving = slot.serving
      ..silent = slot.silent
      ..resolvedAt = slot.resolvedAt;
    slot.view = view;
    return view;
  }

  // Validate a unit experiment's cached slot without comparing grids.
  @pragma('vm:prefer-inline')
  bool _isUnitAssignmentCurrent(final Assignment assignment, final int? custom,
      final int? override, final ExperimentVariables? experiment) {
    if (override != null) {
      return assignment.overridden &&
          assignment.variant == override &&
          (experiment == null ||
              identical(experiment._holdouts, assignment._holdoutsSeen) ||
              _holdoutSetMatches(experiment, assignment));
    } else if (experiment == null) {
      return !assignment.assigned && !assignment._ruleOverride;
    } else if ((custom == null) ||
        assignment._ruleOverride ||
        assignment._suppressed ||
        custom == assignment.variant) {
      return experimentMatches(experiment.data, assignment) &&
          _audienceMatches(experiment, assignment) &&
          (identical(experiment._holdouts, assignment._holdoutsSeen) ||
              _holdoutSetMatches(experiment, assignment));
    }
    return false;
  }

  bool _isAssignmentCurrent(final Assignment assignment, final int? custom,
      final int? override, final ExperimentVariables? experiment) {
    if (!assignment._switchback &&
        (experiment == null || !experiment._switchback)) {
      return _isUnitAssignmentCurrent(assignment, custom, override, experiment);
    }
    if (override != null) {
      // The switchback identity is revalidated too, so a grid change
      // re-resolves an overridden slot like any other.
      return assignment.overridden &&
          assignment.variant == override &&
          (experiment == null
              ? !assignment._switchback
              : _switchbackConfigMatches(experiment, assignment) &&
                  (identical(experiment._holdouts, assignment._holdoutsSeen) ||
                      _holdoutSetMatches(experiment, assignment)));
    } else if (experiment == null) {
      return !assignment.assigned && !assignment._ruleOverride;
    } else if (assignment._switchback
        // A switchback slot is current for the custom assignment it was
        // resolved with (java-sdk): its variant is often not the custom one
        // (control, full-on, a rule), and must not be re-exposed for it.
        ? (assignment._ruleOverride || custom == assignment._customAssignment)
        : ((custom == null) ||
            assignment._ruleOverride ||
            assignment._suppressed ||
            custom == assignment.variant)) {
      // A suppressed assignment is forced to variant 0 and a matching rule
      // wins over a custom assignment, so a custom mismatch is not
      // staleness.
      // A switchback that did not resolve an eligible cluster never
      // consulted its rules or audience (the Collector evaluates them only
      // for a cluster key), so a change to either cannot make it stale.
      return _experimentMatches(experiment, assignment) &&
          ((assignment._switchback &&
                  assignment._switchbackServing?.status !=
                      SwitchbackStatus.eligible) ||
              _audienceMatches(experiment, assignment)) &&
          (identical(experiment._holdouts, assignment._holdoutsSeen) ||
              _holdoutSetMatches(experiment, assignment));
    }
    return false;
  }

  Assignment? getVariableAssignment(final String key) {
    final int depth = sdkCallDepth;
    ++sdkCallDepth;
    try {
      final List<ExperimentVariables>? keyExperimentVariables =
          getVariableExperiments(key);

      if (keyExperimentVariables != null) {
        final int? now = _hasSwitchbacks ? clock_.millis() : null;
        for (ExperimentVariables experimentVariables
            in keyExperimentVariables) {
          final Assignment assignment =
              _getAssignmentAt(experimentVariables.data.name, now);
          if (assignment.assigned ||
              assignment.overridden ||
              assignment._ruleOverride) {
            final int? at = _lookupAt;
            if (at != null) {
              _guard.record(depth, assignment, at);
            }
            return assignment;
          }
        }
      }
      return null;
    } finally {
      --sdkCallDepth;
    }
  }

  // A variable-key candidate, read through getAssignment (so an override
  // applies) with the switchbacks it resolves sharing the lookup's clock
  // reading [now].
  Assignment _getAssignmentAt(final String experimentName, final int? now) {
    // Restored afterwards, so a lookup nested in an enclosing lookup's
    // candidate leaves that candidate its reading.
    if (now == null && _exact) {
      // getAssignment is the SDK's own, so nothing can resolve the slot
      // again before the caller reads its sample.
      _lookupAt = null;
      return getAssignment(experimentName);
    }
    // Without a reading there is nothing to hand off; the frame still
    // protects the sample of a switchback installed during the lookup.
    final _Guard guard = _guard;
    final int outerFrameDepth = guard.frameDepth;
    final int outerFrameStart = guard.frameStart;
    if (now == null) {
      guard.open(sdkCallDepth);
      try {
        final Assignment assignment = getAssignment(experimentName);
        _lookupAt = guard.take(assignment);
        return assignment;
      } finally {
        guard.close(outerFrameDepth, outerFrameStart);
      }
    }
    final int? outerNow = _lookupNow;
    final String? outerFor = _lookupFor;
    final int outerDepth = _lookupDepth;
    _lookupNow = now;
    _lookupFor = experimentName;
    _lookupDepth = sdkCallDepth;
    guard.open(_lookupDepth);
    try {
      final Assignment assignment = getAssignment(experimentName);
      _lookupAt = guard.take(assignment);
      return assignment;
    } finally {
      guard.close(outerFrameDepth, outerFrameStart);
      _lookupNow = outerNow;
      _lookupFor = outerFor;
      _lookupDepth = outerDepth;
    }
  }

  bool _isHoldoutKey(final String key) {
    if (!_hasHoldoutKeys) {
      return false;
    }
    ContextCounters.holdoutKeyLookups++;
    return _holdoutKeys.contains(key);
  }

  // JS context.ts _resolveVariableValue, for keys in [_holdoutKeys]. A
  // candidate whose variant resolved no variables (out of range, or removed
  // by data installed during this read) is skipped. Unless peeking, every
  // other one is exposed. Only a candidate defining the key wins, and the
  // first held-out candidate (not overridden or rule-won) is the fallback even
  // when it lacks the key.
  dynamic _resolveVariableValue(
      final String key, final dynamic defaultValue, final bool peek) {
    Map<String, dynamic>? suppressedFallback;
    final int? now = _hasSwitchbacks ? clock_.millis() : null;
    for (ExperimentVariables experimentVariables
        in getVariableExperiments(key) ?? const []) {
      final Assignment assignment =
          _getAssignmentAt(experimentVariables.data.name, now);
      final int? resolvedAt = _lookupAt;
      if (!assignment._hasVariables) {
        continue;
      }
      if (!peek && !assignment.exposed) {
        _triggerExposures(assignment, resolvedAt ?? assignment._resolvedAt);
      }
      if (assignment.variables.containsKey(key) &&
          (assignment.assigned ||
              assignment.overridden ||
              assignment._ruleOverride)) {
        return assignment.variables[key];
      }
      if (assignment._suppressed &&
          !assignment.overridden &&
          !assignment._ruleOverride) {
        suppressedFallback ??= assignment.variables;
      }
    }
    if (suppressedFallback != null && suppressedFallback.containsKey(key)) {
      return suppressedFallback[key];
    }
    return defaultValue;
  }

  /// The definition a read of [experimentName] resolves. A subclass may
  /// override it to hide, wrap or serve another definition.
  ///
  /// A read the override (or any other app callback, such as a `getAssignment`
  /// or `getUnitHash` override or the event logger) makes while this read is
  /// running is served, but the read that follows it has no consistency
  /// guarantee: it may return either definition's decision and may or may not
  /// queue an exposure, but never exposes a decision already exposed again.
  ExperimentVariables? getExperiment(final String experimentName) {
    return index_[experimentName];
  }

  List<ExperimentVariables>? getVariableExperiments(final String key) {
    ContextCounters.variableCandidateLookups++;
    return indexVariables_[key];
  }

  // The hash is computed once per unit type and kept, as in 2.1: every
  // assignment and every publish of a context uses the same unit identity,
  // even if the UID is later rewritten through units_.
  Uint8List getUnitHash(final String unitType, covariant final Object unitUID) {
    return hashedUnits_[unitType] ??
        (hashedUnits_[unitType] = Hashing.hashUnitValue(unitUID));
  }

  VariantAssigner getVariantAssigner(
      final String unitType, final Uint8List unitHash) {
    return assigners_[unitType] ??
        (assigners_[unitType] = VariantAssigner(unitHash));
  }

  void setTimeout() {
    ++sdkCallDepth;
    try {
      if (isReady() && publishDelay_ >= 0) {
        timeout_ ??= Timer(Duration(milliseconds: publishDelay_), () {
          // The failure is already reported through the event logger and the
          // events stay queued for the next publish.
          flush().catchError((_) {});
        });
      }
    } finally {
      --sdkCallDepth;
    }
  }

  void clearTimeout() {
    if (timeout_ != null) {
      timeout_!.cancel();
      timeout_ = null;
    }
  }

  void setRefreshTimer() {
    ++sdkCallDepth;
    try {
      if ((refreshInterval_ > 0) &&
          (refreshTimer_ == null) &&
          !closing_ &&
          !closed_ &&
          !_closeFailed) {
        refreshTimer_ =
            Timer.periodic(Duration(milliseconds: refreshInterval_), (timer) {
          // Refresh failures are reported through the event logger.
          _automaticRefresh = true;
          try {
            refresh().catchError((_) {});
          } finally {
            _automaticRefresh = false;
          }
        });
      }
    } finally {
      --sdkCallDepth;
    }
  }

  void clearRefreshTimer() {
    if (refreshTimer_ != null) {
      refreshTimer_!.cancel();
      refreshTimer_ = null;
    }
  }

  void setData(final ContextData data) {
    ++sdkCallDepth;
    try {
      final Map<String, ExperimentVariables> index = {};
      final Map<String, List<ExperimentVariables>> indexVariables = {};
      final Set<String> holdoutKeys = {};

      // JS context.ts _init.
      final Map<int, ContextHoldout> holdoutsById = {};
      for (final ContextHoldout holdout in data.holdouts) {
        if (holdout.split.isNotEmpty) {
          holdoutsById[holdout.id] = holdout;
        }
      }

      for (Experiment experiment in data.experiments) {
        final ExperimentVariables experimentVariables = ExperimentVariables()
          .._built = true;
        experimentVariables.data = experiment;
        if (experiment.randomizationType == _randomizationSwitchback) {
          final _SwitchbackGrid grid = _SwitchbackGrid(experiment);
          experimentVariables._grid = grid;
          experimentVariables._switchbackSources =
              SwitchbackServing.sources(experiment.switchbackClusters);
          experimentVariables._switchbackServable =
              _switchbackScheduleServable(experimentVariables);
        } else {
          experimentVariables._unitIdentity = [
            experiment.id,
            experiment.unitType,
            experiment.iteration,
            experiment.fullOnVariant,
            List<double>.of(experiment.trafficSplit, growable: false)
          ];
          if (holdoutsById.isNotEmpty) {
            experimentVariables._holdouts =
                _resolveHoldouts(experiment.holdoutIds, holdoutsById);
          }
        }
        // An unchanged key keeps the previous String, so cached assignments
        // still match it by identity and reads never compare rule contents.
        final String ruleKey = _ruleKey(experiment);
        final String? previousKey = index_[experiment.name]?._ruleKey;
        experimentVariables._ruleKey =
            (previousKey != null && previousKey == ruleKey)
                ? previousKey
                : ruleKey;
        for (ExperimentVariant variant in experiment.variants) {
          if ((variant.config != null) && variant.config!.isNotEmpty) {
            final Map<String, dynamic>? variables = variableParser_.parse(
                this, experiment.name, variant.name, variant.config!);

            variables?.forEach((key, value) {
              if (experimentVariables._holdouts != null) {
                holdoutKeys.add(key);
              }
              List<ExperimentVariables>? keyExperimentVariables =
                  indexVariables[key];
              if (keyExperimentVariables == null) {
                keyExperimentVariables = [];
                indexVariables[key] = keyExperimentVariables;
              }

              if (!keyExperimentVariables.contains(experimentVariables)) {
                int insertAt = 0;
                for (int i = 0; i < keyExperimentVariables.length; i++) {
                  if (keyExperimentVariables[i].data.id <
                      experimentVariables.data.id) {
                    insertAt = i + 1;
                  } else {
                    break;
                  }
                }
                keyExperimentVariables.insert(insertAt, experimentVariables);
              }
            });

            experimentVariables.variables.add(variables);
          } else {
            experimentVariables.variables.add({});
          }
        }

        index[experiment.name] = experimentVariables;
      }

      // A switchback keeps its previous generation only while its identity is
      // unchanged; otherwise it gets a fresh one, which drops its cached slots
      // lazily on its next resolution. A unit experiment keeps its previous
      // one while its assignments stay valid, so a switchback an override
      // serves under that name is exposed again once it is replaced.
      for (final ExperimentVariables installed in index.values) {
        final ExperimentVariables? previous = _sdkIndex[installed.data.name];
        installed._switchbackGeneration = (installed._switchback
                ? _sameSwitchbackIdentity(previous, installed)
                : _sameUnitIdentity(previous, installed))
            ? previous!._switchbackGeneration
            : ++_switchbackGenerationCounter;
      }

      final Map<String, ExperimentVariables> previousIndex = _sdkIndex;
      index_ = _sdkIndex = index;
      indexVariables_ = _sdkIndexVariables = indexVariables;
      _holdoutKeys = holdoutKeys;
      _hasHoldoutKeys = holdoutKeys.isNotEmpty;
      data_ = data;
      _hasSwitchbacks = false;
      for (final ExperimentVariables installed in index.values) {
        if (installed._switchback) {
          _hasSwitchbacks = true;
          _separateSlots(installed.data.name);
        }
      }
      _dataGeneration++;

      // What was served under a name belongs to its installed definition, or
      // to the absence of one: an equivalent install keeps it all.
      _servedSwitchbacks.removeWhere((name, _) =>
          previousIndex[name]?._switchbackGeneration !=
          index[name]?._switchbackGeneration);
      final Set<String> unchanged = {};
      for (final String name in _switchbackNames) {
        if (previousIndex[name]?._switchbackGeneration ==
            index[name]?._switchbackGeneration) {
          unchanged.add(name);
          continue;
        }
        _hiddenFallbacks.remove(name);
        // The lookup making this install may still return the replaced
        // switchback, so its slots last until something else is read. Those
        // first exposed after the change stay.
        if (index.containsKey(name)) {
          _markReplaced(name);
        } else {
          _dropSwitchbackEpoch(name);
        }
      }

      assignmentCache_.removeWhere((experimentName, assignment) {
        // Switchback slots are revalidated on their next resolution, which
        // keeps a slot's cluster key when only its traffic or rules changed.
        if (assignment.overridden ||
            assignment._switchback ||
            unchanged.contains(experimentName)) {
          return false;
        }
        final ExperimentVariables? experiment = index[experimentName];
        if (experiment == null) {
          return assignment.assigned || assignment._ruleOverride;
        }
        return !_experimentMatches(experiment, assignment);
      });

      setRefreshTimer();
    } finally {
      --sdkCallDepth;
    }
  }

  static List<ContextHoldout>? _resolveHoldouts(final List<int>? holdoutIds,
      final Map<int, ContextHoldout> holdoutsById) {
    if (holdoutIds == null || holdoutIds.isEmpty) {
      return null;
    }
    final List<int> ids =
        holdoutIds.where(holdoutsById.containsKey).toSet().toList()..sort();
    return ids.isEmpty
        ? null
        : List.unmodifiable(ids.map((id) => holdoutsById[id]!));
  }

  void setDataFailed(exception) {
    index_ = _sdkIndex = {};
    indexVariables_ = {};
    _holdoutKeys = {};
    _hasHoldoutKeys = false;
    data_ = ContextData();
    failed_ = true;
    _failedErrors[this] = exception;
  }

  // A throwing event logger must not change control flow (JS context.ts
  // _logEvent/_logError swallow observer exceptions).
  void logEvent(EventType event, dynamic data) {
    // A read the logger makes is nested too, whoever called logEvent.
    ++sdkCallDepth;
    try {
      eventLogger_?.handleEvent(this, event, data);
    } catch (_) {
    } finally {
      --sdkCallDepth;
    }
  }

  // The context's own event dispatch, through the overridable logEvent and
  // logError. Reads an event hook makes (an override's, before or after
  // super, or the configured logger's) are nested, so they never supply the
  // variables of an exposedTreatmentWithVariables in progress.
  void _logEvent(final EventType event, final dynamic data) =>
      inSdkCall(() => logEvent(event, data));

  void _logError(final dynamic error) => inSdkCall(() => logError(error));

  void logError(error) {
    ++sdkCallDepth;
    try {
      logEvent(EventType.error, error);
    } finally {
      --sdkCallDepth;
    }
  }

  late Clock clock_;
  int publishDelay_ = 100;
  int refreshInterval_ = 0;
  late ContextPublisher eventHandler_;
  late ContextDataProvider dataProvider_;
  late VariableParser variableParser_;
  late AudienceMatcher audienceMatcher_;
  late ContextEventLogger? eventLogger_;
  String? _environmentName;

  /// The units, numeric UIDs in their `toString()` form. A UID written
  /// directly to this map replaces the value it was set as.
  final Map<String, String> units_ = UnitsMap();
  bool failed_ = false;
  ContextData? data_;
  Map<String, ExperimentVariables> index_ = {};
  // The index setData installed last; index_ may be replaced by the caller.
  Map<String, ExperimentVariables> _sdkIndex = const {};
  // An instance of Context itself, not of a subclass: none of the SDK
  // methods a read calls can be overridden, so no customer code runs between
  // a resolution and the read that returns it.
  bool _exact = false;
  Map<String, List<ExperimentVariables>> indexVariables_ = {};
  Map<String, List<ExperimentVariables>> _sdkIndexVariables = const {};
  Set<String> _holdoutKeys = {};
  bool _hasHoldoutKeys = false;

  final Map<String, Uint8List> hashedUnits_ = {};
  final Map<String, VariantAssigner> assigners_ = {};
  final Map<String, Assignment> assignmentCache_ = {};
  // Per name, the slot of a switchback before its anchor or with an unservable
  // schedule. Kept apart from [assignmentCache_], whose bare names hold unit
  // decisions and caller-owned assignments.
  final Map<String, Assignment> _unscheduledSlots = {};
  final Map<int, Map<String, _HoldoutAssignment>> _holdoutAssignmentCache = {};
  final Map<String, _SwitchbackEpoch> _switchbackEpochs = {};
  int _switchbackGenerationCounter = 0;
  bool _hasSwitchbacks = false;

  static const String _randomizationSwitchback = 'switchback';
  static const String _switchbackKeySeparator = '\u001f';
  static const int _switchbackRetainedPeriods = 2;
  static const int _switchbackPublishPasses = 2;
  // The Collector's switchback anchor bounds (Registry): an anchor must be
  // hour aligned and in [0, 10000-01-01T00:00:00Z).
  static const int _switchbackAnchorAlignmentMs = 3600000;
  static const int _switchbackMaxAnchorMs = 253402300800000;
  // 2^63 as a double: an int at or above it is not a Java long. Only the web
  // has one; on the VM the comparison would also reject 2^63 - 1, which
  // rounds up to it.
  static const double _twoTo63 = 9223372036854775808.0;
  static const bool _isWeb = identical(0, 0.0);
  static final BigInt _uint32Mask = BigInt.from(0xffffffff);

  final List<Exposure> exposures_ = [];
  // The units each queued switchback exposure was served with, kept off
  // [Exposure] so they never reach the payload.
  final Expando<List<SwitchbackUnit>> _servedUnits =
      Expando<List<SwitchbackUnit>>();
  final List<GoalAchievement> achievements_ = [];
  final List<Attribute> attributes_ = [];
  final Map<String, dynamic> _systemAttributes = {};
  Map<String, dynamic>? _attrsMapCache;
  int _attrsMapCacheSeq = 0;
  final Map<String, int> overrides_ = {};
  final Map<String, int> cassignments_ = {};
  int pendingCount_ = 0;
  int _attrsSeq = 0;
  bool closing_ = false;
  bool closed_ = false;
  bool refreshing_ = false;
  bool _publisherRunning = false;
  bool _refreshInstalled = false;
  bool _closeFailed = false;
  bool _automaticRefresh = false;
  bool _explicitRefresh = false;
  int _dataGeneration = 0;
  Completer<void>? readyFuture_;
  Completer<void>? closingFuture_;
  Completer<void>? refreshFuture_;
  final Set<Future<void>> _inFlightFlushes = <Future<void>>{};
  int _nestedFailures = 0;
  Object? _nestedError;
  int _nestedSends = 0;
  Timer? timeout_;
  Timer? refreshTimer_;
}

// Context is a public class that customers may implement or mock, so the
// error a failed load completed with is kept outside it: a new member would
// break `implements Context`.
final Expando<Object> _failedErrors = Expando<Object>();

/// Lifecycle aliases with the JavaScript SDK's names, and custom field values.
/// Extension methods rather than members of [Context], so classes that
/// implement [Context] keep compiling.
extension ContextExtensions on Context {
  /// Sets several units at once, each a [String] or a [num].
  /// [Context.setUnits] keeps its 2.1 `Map<String, String>` parameter.
  void setUnitValues(final Map<String, Object> units) {
    ++sdkCallDepth;
    try {
      for (final entry in units.entries) {
        setUnit(entry.key, entry.value);
      }
    } finally {
      --sdkCallDepth;
    }
  }

  /// The error the context data failed to load with, or null.
  dynamic readyError() {
    return _failedErrors[this];
  }

  /// Same as [Context.isClosed].
  bool isFinalized() {
    ++sdkCallDepth;
    try {
      return isClosed();
    } finally {
      --sdkCallDepth;
    }
  }

  /// Same as [Context.isClosing].
  bool isFinalizing() {
    ++sdkCallDepth;
    try {
      return isClosing();
    } finally {
      --sdkCallDepth;
    }
  }

  /// Same as [Context.close].
  Future<void> finalize() {
    ++sdkCallDepth;
    try {
      return close();
    } finally {
      --sdkCallDepth;
    }
  }

  /// The UID of [unitType] as set: a [String] or a [num]. The unit comes
  /// from [Context.getUnit], so a subclass that overrides it is honoured; a
  /// number is restored only while it matches that UID.
  Object? getUnitValue(final String unitType) {
    ++sdkCallDepth;
    try {
      final Context self = this;
      final Object? value = unitValue(self.units_, unitType);
      final String? uid = getUnit(unitType);
      if (uid == null) {
        return null;
      }
      return (value is num && value.toString() == uid) ? value : uid;
    } finally {
      --sdkCallDepth;
    }
  }

  /// Every unit from [Context.getUnits], numbers included.
  Map<String, Object> getUnitValues() {
    ++sdkCallDepth;
    try {
      final Context self = this;
      final Map<String, String> units = self.units_;
      return getUnits().map((unitType, uid) {
        final Object? value = unitValue(units, unitType);
        return MapEntry(
            unitType, (value is num && value.toString() == uid) ? value : uid);
      });
    } finally {
      --sdkCallDepth;
    }
  }

  Set<String> getCustomFieldKeys() {
    ++sdkCallDepth;
    try {
      checkReady(true);

      return {
        for (final experiment in data_!.experiments)
          for (final field in experiment.customFieldValues ?? []) field.name,
      };
    } finally {
      --sdkCallDepth;
    }
  }

  dynamic getCustomFieldValue(final String experimentName, final String key) {
    ++sdkCallDepth;
    try {
      checkReady(true);

      final field = _customField(experimentName, key);
      if (field == null) {
        return null;
      }
      switch (field.type) {
        case 'text':
        case 'string':
          return field.value;
        case 'number':
          return num.tryParse(field.value);
        case 'json':
          try {
            if (field.value == '') return '';
            return jsonDecode(field.value);
          } catch (e) {
            logError(e);
            return null;
          }
        case 'boolean':
          return field.value == 'true';
        default:
          logError(Exception(
              "Unknown custom field type '${field.type}' for experiment '$experimentName' and key '$key' - you may need to upgrade to the latest SDK version"));
          return null;
      }
    } finally {
      --sdkCallDepth;
    }
  }

  String? getCustomFieldValueType(
      final String experimentName, final String key) {
    ++sdkCallDepth;
    try {
      checkReady(true);

      return _customField(experimentName, key)?.type;
    } finally {
      --sdkCallDepth;
    }
  }

  CustomFieldValue? _customField(
          final String experimentName, final String key) =>
      index_[experimentName]
          ?.data
          .customFieldValues
          ?.firstWhereOrNull((field) => field.name == key);

  Set<String> customFieldKeys() => getCustomFieldKeys();

  dynamic customFieldValue(final String experimentName, final String key) =>
      getCustomFieldValue(experimentName, key);

  String? customFieldValueType(final String experimentName, final String key) =>
      getCustomFieldValueType(experimentName, key);
}

class ExperimentVariables {
  late Experiment data;
  List<Map<String, dynamic>?> variables = [];
  // Rule key of [data], set when installed, and its rules, parsed on first
  // use. setData installs new entries, so neither outlives its rules.
  String _ruleKey = "";
  List? _rules;
  // The definition whose parsed rules this one shares, when it wraps it.
  ExperimentVariables? _rulesOwner;
  List<ContextHoldout>? _holdouts;
  bool get _switchback => _grid != null;
  // switchbackClusters in declared order: each linked unit type with its
  // parsed path. Null when the map is missing, empty or unreadable: the
  // legacy path.
  List<SwitchbackSource>? _switchbackSources;
  _SwitchbackGrid? _grid;
  bool _switchbackServable = false;
  // Carried over from the previous install while the switchback (or unit
  // experiment) identity is unchanged, otherwise a fresh value.
  int _switchbackGeneration = 0;
  bool _built = false;
  // A unit experiment's identity when installed (see _sameUnitIdentity).
  List<Object?>? _unitIdentity;
}

// A switchback's identity as installed, copied from its Experiment so an
// app editing that object afterwards neither changes what is served nor
// hides the change from the next install. Shared, immutable, by the
// installed entry and the assignments resolved under it.
class _SwitchbackGrid {
  _SwitchbackGrid(final Experiment experiment)
      : id = experiment.id,
        iteration = experiment.iteration,
        unitType = experiment.unitType,
        clusterEntries = _copyClusters(experiment.switchbackClusters),
        clusterValues = _copyValues(experiment.switchbackClusterValues),
        startAt = experiment.switchbackStartAt,
        periodMs = experiment.switchbackPeriodMs,
        designType = experiment.switchbackDesignType;

  final int id;
  final int iteration;
  final String? unitType;
  // The cluster map in payload order: key, path, key, path, ...
  final List<String?>? clusterEntries;
  final List<String>? clusterValues;
  final int? startAt;
  final int? periodMs;
  final String? designType;

  bool sameAs(final _SwitchbackGrid other) =>
      identical(this, other) ||
      (const ListEquality().equals(clusterEntries, other.clusterEntries) &&
          const ListEquality().equals(clusterValues, other.clusterValues) &&
          startAt == other.startAt &&
          periodMs == other.periodMs &&
          designType == other.designType);

  static List<String?>? _copyClusters(final Map<String, String?>? value) =>
      value == null
          ? null
          : List.unmodifiable([
              for (final MapEntry<String, String?> entry in value.entries) ...[
                entry.key,
                entry.value
              ]
            ]);

  bool hasClusters(final Map<String, String?>? clusters) {
    final List<String?>? entries = clusterEntries;
    if (clusters == null || entries == null) {
      return clusters == null && entries == null;
    }
    if (clusters.length * 2 != entries.length) {
      return false;
    }
    int i = 0;
    for (final String key in clusters.keys) {
      if (key != entries[i] || clusters[key] != entries[i + 1]) {
        return false;
      }
      i += 2;
    }
    return true;
  }

  static List<String>? _copyValues(final List<String>? value) =>
      value == null ? null : List.unmodifiable(value);
}

// A switchback an override served, with the inputs its grid, rule key and
// schedule were derived from, so an unchanged definition reuses them.
class _ServedSwitchback {
  _ServedSwitchback(
      this.definition, this.inputs, final Experiment data, this.environment)
      : rules = data.assignmentRules,
        variantCount = data.variants.length,
        seedHi = data.seedHi,
        seedLo = data.seedLo,
        splitLength = data.split.length;

  final ExperimentVariables definition;
  // The grid built from the served data, compared with what it says now. The
  // definition may serve the installed switchback's grid instead, to share
  // its slots.
  final _SwitchbackGrid inputs;
  final String? environment;
  final String? rules;
  // Equal rule strings already compared, so a definition decoded again for
  // each lookup compares by identity once each of them has been seen.
  final List<String?> _equalRules = List<String?>.filled(4, null);
  int _equalRulesNext = 0;
  final int variantCount;
  final int seedHi;
  final int seedLo;
  final int splitLength;

  bool matches(final Experiment data, final String? environment) {
    final _SwitchbackGrid grid = this.inputs;
    if (data.id != grid.id ||
        data.iteration != grid.iteration ||
        data.unitType != grid.unitType ||
        data.variants.length != variantCount ||
        data.seedHi != seedHi ||
        data.seedLo != seedLo ||
        data.split.length != splitLength ||
        environment != this.environment) {
      return false;
    }
    final SwitchbackInputs inputs = switchbackInputsOf(data);
    final Map<String, String?>? dataClusters = inputs.clusters;
    final List<String>? dataValues = inputs.clusterValues;
    final String? dataRules = inputs.rules;
    if (inputs.startAt != grid.startAt ||
        inputs.periodMs != grid.periodMs ||
        inputs.designType != grid.designType) {
      return false;
    }
    // An app may edit a held map or list in place, so their contents are
    // compared against the grid's copies.
    if (!grid.hasClusters(dataClusters) ||
        !const ListEquality<String>().equals(dataValues, grid.clusterValues)) {
      return false;
    }
    if (identical(dataRules, rules)) {
      return true;
    }
    if (dataRules != null) {
      for (final String? seen in _equalRules) {
        if (identical(dataRules, seen)) {
          return true;
        }
      }
    }
    ContextCounters.servedRuleComparisons++;
    if (dataRules != rules) {
      return false;
    }
    _equalRules[_equalRulesNext] = dataRules;
    _equalRulesNext = (_equalRulesNext + 1) % _equalRules.length;
    return true;
  }
}

class _HiddenFallback {
  _HiddenFallback(this.assignment, this.generation);

  final Assignment assignment;
  // The installed definition's generation; null when nothing is installed.
  final int? generation;
}

// Lifecycle of one switchback experiment's cache slots: the unscheduled slot
// (pre-anchor or an unservable grid) and its period slots, all created under
// equal definitions. Indices of different definitions are never compared: a
// changed start or period length re-maps them. [generation] is that of the
// definition read last.
class _SwitchbackEpoch {
  _SwitchbackEpoch(this.definition)
      : generation = definition._switchbackGeneration;

  final ExperimentVariables definition;
  int generation;
  // Whether the installed definition changed since.
  bool replaced = false;
  // The slots already exposed when it did.
  final Set<Assignment> exposedBefore = Set.identity();
  // Sorted ascending; at most _switchbackRetainedPeriods entries.
  final List<int> periods = [];
}

class Assignment {
  int id = 0;
  int iteration = 0;
  int fullOnVariant = 0;
  late String name;
  String? unitType;
  List<double> trafficSplit = [];
  int variant = 0;
  bool assigned = false;
  bool overridden = false;
  bool eligible = false;
  bool fullOn = false;
  bool custom = false;
  bool audienceMismatch = false;
  bool _ruleOverride = false;
  int? _ruleVariant;
  String? _ruleKey;
  bool _isRuleMissingUnit = false;
  bool _suppressed = false;
  // The covering holdouts and their arms when this was resolved; an arm is
  // null when the unit was not set.
  List<ContextHoldout>? _holdouts;
  List<ContextHoldout>? _holdoutsSeen;
  List<int>? _holdoutIdentity;
  List<_HoldoutAssignment?>? _holdoutAssignments;
  Map<String, dynamic> variables = {};
  bool _hasVariables = false;
  bool exposed = false;
  int _attrsSeq = 0;
}

// The public assignment cache may contain implementations that do not have
// SDK-private fields. Only assignments created by the resolver carry this
// metadata.
class _SdkAssignment extends Assignment {
  // Whether the name was a switchback's when this unit decision was cached or
  // since, so a read of it may have to retire other slots of the name.
  bool separate = false;
  _SwitchbackGrid? grid;
  SwitchbackServing? serving;
  bool silent = false;
  int? customAssignment;
  int resolvedAt = 0;
  // Order of resolution within the context, to tell a slot a nested read
  // made from one that predates the read.
  int resolution = 0;
  _SlotView? view;
}

// A cached switchback slot as a read with other variables sees it. Never
// cached itself; it shares the slot's exposure. A switchback is never held
// out, so only _queueExposure exposes one.
class _SlotView extends _SdkAssignment {
  _SlotView(this.slot, this.served);

  final _SdkAssignment slot;
  final Map<String, dynamic>? served;

  // The slot's, so every view of it, held or not, and the slot agree.
  @override
  bool get exposed => slot.exposed;
  @override
  set exposed(final bool value) => slot.exposed = value;
}

extension _SwitchbackAssignmentFields on Assignment {
  _SdkAssignment? get _sdkAssignment {
    final Assignment assignment = this;
    return assignment is _SdkAssignment ? assignment : null;
  }

  bool get _switchback => _sdkAssignment?.grid != null;
  _SwitchbackGrid? get _grid => _sdkAssignment?.grid;
  set _grid(_SwitchbackGrid? value) => (this as _SdkAssignment).grid = value;

  SwitchbackServing? get _switchbackServing => _sdkAssignment?.serving;
  set _switchbackServing(SwitchbackServing? value) =>
      (this as _SdkAssignment).serving = value;

  bool get _switchbackSilent => _sdkAssignment?.silent ?? false;
  set _switchbackSilent(bool value) => (this as _SdkAssignment).silent = value;

  int? get _customAssignment => _sdkAssignment?.customAssignment;
  set _customAssignment(int? value) =>
      (this as _SdkAssignment).customAssignment = value;

  int get _resolvedAt => _sdkAssignment?.resolvedAt ?? 0;
  set _resolvedAt(int value) => _sdkAssignment?.resolvedAt = value;
}

/// Test seam: the read instants the SDK still holds for [context] (none
/// once every read has returned). Not exported from the package.
int guardEntriesForTest(final Context context) => _guardOf(context)._length;

/// How a cached switchback slot resolved; see [switchbackResolutionForTest].
/// [applies] is whether the switchback has a linked unit, i.e. whether the
/// Collector lists an assignment. Not exported from the package.
class SwitchbackResolution {
  SwitchbackResolution._(this.unitType, this.eligible, this.fullOn,
      this.ruleOverride, this.silent, this.applies);

  final String? unitType;
  final bool eligible;
  final bool fullOn;
  final bool ruleOverride;
  final bool silent;
  final bool applies;
}

/// Test seam: how the cached switchback slot for [experimentName] at the
/// clock's current reading resolved, or null when nothing is cached for it.
/// Not exported from the package.
SwitchbackResolution? switchbackResolutionForTest(
    final Context context, final String experimentName) {
  final ExperimentVariables? experiment = context.getExperiment(experimentName);
  final int? period = experiment != null && experiment._switchback
      ? Context._currentSwitchbackPeriod(experiment, context.clock_.millis())
      : null;
  final Assignment? assignment =
      experiment != null && experiment._switchback && period == null
          ? context._unscheduledSlots[experimentName]
          : context.assignmentCache_[period == null
              ? experimentName
              : Context._switchbackCacheKey(experimentName, period)];
  if (assignment == null) {
    return null;
  }
  return SwitchbackResolution._(
    assignment.unitType,
    assignment.eligible,
    assignment.fullOn,
    assignment._ruleOverride,
    assignment._switchbackSilent,
    assignment._switchbackServing != null &&
        assignment._switchbackServing!.status != SwitchbackStatus.absent,
  );
}

class _RuleResult {
  _RuleResult(this.variant, this.isMissingUnit);

  final int variant;
  final bool isMissingUnit;
}

class _HoldoutAssignment {
  _HoldoutAssignment(
      this.id, this.iteration, this.unitType, this.variant, this.armCount);

  final int id;
  final int iteration;
  final String unitType;
  final int variant;
  // The split length `variant` was hashed against: a same-iteration refresh
  // can change the live split without re-randomizing.
  final int armCount;
  bool exposed = false;
}

/// The variant [Context.getTreatment] returns for [experimentName] and that
/// variant's variables (key and value), from one resolution and one exposure,
/// so the pair never spans a switchback period boundary. Used by the Flutter
/// `TreatmentBuilder`; not exported from the package.
///
/// The context's own `getTreatment` is called, so an override is honoured.
/// When it reaches the SDK's implementation (the SDK's Context, or a subclass
/// that inherits or calls it), the variables come from the assignment that
/// call resolved. Otherwise (an override that does not call it, or a class
/// that implements [Context]) they are read through `getAssignment`.
///
/// Only a `getTreatment` the override makes itself supplies the variables:
/// one made from the SDK's own reads or its documented callbacks (the event
/// logger, the publisher, the data provider, an overridden [Context] method)
/// runs nested and is ignored. Code inside objects the app passes to public
/// SDK methods ([Assignment] getters, overridden field accessors such as
/// `closed_`, [Context.experimentMatches] arguments) is out of scope, as in
/// Java, which gives no pairing guarantee. Nor is a read the app makes
/// re-entrantly from a callback consistent with the read that follows it
/// (see [Context.getExperiment]).
MapEntry<int, Map<String, dynamic>> exposedTreatmentWithVariables(
    final Context context, final String experimentName) {
  final _Guard guard = _guardOf(context);
  final _Capture? outer = guard.capture;
  final _Capture capture = _Capture(experimentName, sdkCallDepth);
  guard.capture = capture;
  try {
    final int variant = context.getTreatment(experimentName);
    // The variables of a read that resolved the variant returned, so the pair
    // is consistent however many reads an override or a logger makes.
    return MapEntry(
        variant,
        capture.variablesByVariant[variant] ??
            context.getAssignment(experimentName).variables);
  } finally {
    guard.capture = outer;
  }
}

// One exposedTreatmentWithVariables call, restored as a unit when a nested
// call made by a logger ends.
class _Capture {
  _Capture(this.name, this.depth);

  final String name;
  final int depth;
  final Map<int, Map<String, dynamic>> variablesByVariant = {};
}

// Identity-keyed state also works with external Context implementations.
class _Guard {
  _Capture? capture;

  // The assignments the SDK's getAssignment (or getVariableAssignment)
  // returned, with their clock readings, while a read that exposes one has a
  // frame open at the depth they were called at. That read takes the first
  // reading of the assignment it got: a read nested in the call (a peek in
  // an override after super, say) runs deeper, and another direct read in
  // the override only adds an entry, so neither can move its exposedAt even
  // when it resolves the same slot again later. An assignment the SDK did
  // not return there keeps its slot's own reading.
  // Only the innermost frame records (one is opened deeper than any still
  // open, and closed first), so its entries are those from [frameStart];
  // the reader saves the enclosing frame and [close] restores it. The lists
  // are reused, so a read allocates nothing once they have grown.
  int frameDepth = -1;
  int frameStart = 0;
  int _length = 0;
  final List<Assignment?> _resolvedOf = [];
  final List<int> _resolvedAt = [];

  @pragma('vm:prefer-inline')
  void open(final int depth) {
    frameDepth = depth;
    frameStart = _length;
  }

  void record(final int depth, final Assignment assignment, final int at) {
    if (depth != frameDepth) {
      return;
    }
    if (_length < _resolvedOf.length) {
      _resolvedOf[_length] = assignment;
      _resolvedAt[_length] = at;
    } else {
      _resolvedOf.add(assignment);
      _resolvedAt.add(at);
    }
    ++_length;
  }

  // Null for an assignment the SDK did not return in the frame: the reader
  // then uses the slot's own reading, and only if it exposes it, so an
  // Assignment implemented outside the SDK is read through its public
  // members only.
  @pragma('vm:prefer-inline')
  int? take(final Assignment assignment) {
    if (_length == frameStart) {
      return null;
    }
    for (int i = frameStart; i < _length; ++i) {
      if (identical(_resolvedOf[i], assignment)) {
        return _resolvedAt[i];
      }
    }
    return null;
  }

  // Drops the frame's assignments, so they can be collected, and restores
  // the enclosing frame.
  @pragma('vm:prefer-inline')
  void close(final int outerDepth, final int outerStart) {
    if (_length != frameStart) {
      _clear();
    }
    frameDepth = outerDepth;
    frameStart = outerStart;
  }

  void _clear() {
    for (int i = frameStart; i < _length; ++i) {
      _resolvedOf[i] = null;
    }
    _length = frameStart;
  }
}

final Expando<_Guard> _guards = Expando<_Guard>();

_Guard _guardOf(final Context context) => _guards[context] ??= _Guard();
