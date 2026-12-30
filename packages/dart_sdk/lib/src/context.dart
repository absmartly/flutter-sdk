import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:core';
import 'dart:typed_data';

import 'variable_parser.dart';
import 'package:collection/collection.dart';

import 'audience_matcher.dart';
import 'context_config.dart';
import 'context_data_provider.dart';
import 'context_publisher.dart';
import 'default_context_publisher.dart';
import 'internal/publish_batches.dart';
import 'context_event_logger.dart';
import 'internal/context_counters.dart';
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
      ContextEventLogger? eventLogger) {
    return Context._(clock, config, dataFuture, dataProvider, eventHandler,
        variableParser, audienceMatcher, eventLogger, null, null);
  }

  // Private, as in java-sdk: contexts are created through [Context.create], so
  // no subclass can replace a step of a read.
  Context._(
      this._clock,
      ContextConfig config,
      Completer<ContextData> dataFuture,
      this._dataProvider,
      this._eventHandler,
      this._variableParser,
      this._audienceMatcher,
      this._eventLogger,
      String? application,
      String? environment)
      : _publishDelay = config.getPublishDelay(),
        _refreshInterval = config.getRefreshInterval() {
    _sdkContexts[this] = true;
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

    final Map<String, String> units = config.getUnits();
    for (final String unitType in units.keys) {
      setUnit(unitType, unitValue(units, unitType)!);
    }
    setAttributes(config.getAttributes());
    setOverrides(config.getOverrides());
    setCustomAssignments(config.getCustomAssignments());

    _readyFuture = Completer<void>();
    dataFuture.future.then((data) {
      // A refresh that won carries its own data.
      final bool refreshWon = _refreshInstalled;
      if (!refreshWon) {
        _setData(data);
      }
      _completeReady();

      _logEvent(EventType.ready, refreshWon ? _data : data);

      if (!_refreshInstalled && getPendingCount() > 0) {
        _setTimeout();
      }
    }).catchError((exception) {
      if (!_refreshInstalled) {
        _setDataFailed(exception);
      }
      _completeReady();
      _logError(exception);
    });
  }

  void _completeReady() {
    final Completer<void>? ready = _readyFuture;
    _readyFuture = null;
    if (ready != null && !ready.isCompleted) {
      ready.complete();
    }
  }

  bool isReady() {
    return _data != null;
  }

  bool isFailed() {
    return _failed;
  }

  bool isClosed() {
    return _closed;
  }

  bool isClosing() {
    return !_closed && _closing;
  }

  Future<Context> waitUntilReady() async {
    final Completer<void>? ready = _readyFuture;
    if (isReady() || ready == null) {
      return this;
    }

    return ready.future.then((_) {
      return this;
    });
  }

  List<String> getExperiments() {
    _checkReady(true);

    return List.generate(
        _data!.experiments.length, (index) => _data!.experiments[index].name);
  }

  ContextData getData() {
    _checkReady(true);

    return _data!;
  }

  void setOverride(final String experimentName, final int variant) {
    _overrides[experimentName] = variant;
  }

  int? getOverride(final String experimentName) {
    return _overrides[experimentName];
  }

  void setOverrides(Map<String, int> overrides) {
    for (final entry in overrides.entries) {
      setOverride(entry.key, entry.value);
    }
  }

  void setCustomAssignment(String experimentName, int variant) {
    _checkNotClosed();

    _cassignments[experimentName] = variant;
  }

  int? getCustomAssignment(String experimentName) {
    return _cassignments[experimentName];
  }

  void setCustomAssignments(Map<String, int> customAssignments) {
    for (final entry in customAssignments.entries) {
      setCustomAssignment(entry.key, entry.value);
    }
  }

  /// The UID of [unitType] as a string. A numeric UID is returned in its
  /// `toString()` form; [ContextExtensions.getUnitValue] returns it as set.
  String? getUnit(final String unitType) => _units[unitType]?.toString();

  /// Sets the UID of [unitType]. [uid] is a [String] or a [num]; a number
  /// keeps its type for hashing (JS context.ts unit()).
  void setUnit(final String unitType, covariant final Object uid) {
    _checkNotClosed();

    if (uid is! String && uid is! num) {
      throw Exception("Unit '$unitType' must be a string or a number.");
    }
    final Object? previous = _units[unitType];
    // Compared with the UID as passed, before trimming, as in 2.1.
    if ((previous != null) && !(previous == uid)) {
      throw Exception("Unit $unitType already set.");
    }

    final Object value = uid is String ? javaTrim(uid) : uid;

    if (value is String && value.isEmpty) {
      throw Exception("Unit $unitType UID must not be blank.");
    }

    // Mixed numeric equality can hide a rounded identity change.
    _units[unitType] = previous is num ? previous : value;

    _invalidateAssignmentsPinnedWithMissingUnit(unitType);
  }

  // A split rule resolved without its unit gave the experiment's no-unit
  // result, and a null holdout entry means a holdout could not be resolved
  // without it. Evict those so _getAssignment() hashes the unit now; an exposed
  // one is kept, since re-resolving would queue a second, conflicting exposure
  // (JS context.ts _invalidateAssignmentsPinnedWithMissingUnit).
  //
  // A switchback resolved before any linked unit was set is re-resolved now
  // that one may be. A non-overridden one never published anything, so it is
  // dropped even if exposed (java-sdk Context.setUnit).
  void _invalidateAssignmentsPinnedWithMissingUnit(final String unitType) {
    bool resolvedWithoutUnit(final _Assignment assignment) =>
        assignment._switchbackServing?.status == SwitchbackStatus.absent &&
        (!assignment.overridden || !assignment.exposed);
    _unscheduledSlots.removeWhere((_, slot) => resolvedWithoutUnit(slot));
    _assignmentCache.removeWhere((_, assignment) {
      if (assignment._switchback) {
        return resolvedWithoutUnit(assignment);
      }
      // The unit may let an overruled custom assignment apply.
      if (assignment.unitType == unitType) {
        assignment._checkedInstall = -1;
      }
      return assignment.unitType == unitType &&
          !assignment.exposed &&
          !assignment._exposureQueued &&
          (assignment._isRuleMissingUnit ||
              (assignment._holdoutAssignments?.contains(null) ?? false));
    });
  }

  /// A copy of the units, numeric UIDs in their `toString()` form.
  Map<String, String> getUnits() =>
      _units.map((unitType, uid) => MapEntry(unitType, uid.toString()));

  void setUnits(Map<String, String> units) {
    for (final entry in units.entries) {
      setUnit(entry.key, entry.value);
    }
  }

  dynamic getAttribute(final String name) {
    for (int i = _attributes.length; i-- > 0;) {
      final Attribute attr = _attributes[i];
      if (name == attr.name) {
        return attr.value;
      }
    }

    return null;
  }

  void setAttribute(String name, dynamic value) {
    _checkNotClosed();

    _attributes
        .add(Attribute(name: name, value: value, setAt: _clock.millis()));
    _attrsSeq++;
  }

  Map<String, dynamic> getAttributes() {
    final Map<String, dynamic> result = {};

    for (final Attribute attr in _attributes) {
      result[attr.name] = attr.value;
    }
    return result;
  }

  void setAttributes(final Map<String, dynamic> attributes) {
    for (final entry in attributes.entries) {
      setAttribute(entry.key, entry.value);
    }
  }

  int getTreatment(final String experimentName) {
    _checkReady(true);

    final _Assignment assignment = _getAssignment(experimentName, null);
    if (!assignment.exposed) {
      _triggerExposures(assignment);
    }
    return assignment.variant;
  }

  // The variant and variables of one decision: a refresh by the exposure logger
  // does not change it.
  MapEntry<int, Map<String, dynamic>> _exposedTreatment(
      final String experimentName) {
    _checkReady(true);

    final _Assignment assignment = _getAssignment(experimentName, null);
    if (!assignment.exposed) {
      _triggerExposures(assignment);
    }
    return MapEntry(assignment.variant, assignment.variables);
  }

  void _triggerExposures(final _Assignment assignment) {
    if (!assignment._suppressed ||
        assignment.overridden ||
        assignment._ruleOverride) {
      _queueExposure(assignment);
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
    ContextCounters.holdoutExposureScans++;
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
          exposedAt: _clock.millis(),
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
  int _switchbackExposedAt(final _Assignment assignment) {
    final int resolvedAt = assignment._resolvedAt;
    final SwitchbackServing? served = assignment._switchbackServing;
    final _ExperimentVariables? entry = _index[assignment.name];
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
    _pendingCount++;
    _exposures.add(exposure);

    _logEvent(EventType.exposure, exposure);

    _setTimeout();
  }

  void _queueExposure(final _Assignment assignment) {
    if (!assignment.exposed) {
      assignment.exposed = true;
      // A switchback the Collector records nothing for publishes nothing.
      if (assignment._switchbackSilent || assignment._exposureQueued) {
        return;
      }
      final Exposure exposure = Exposure(
          id: assignment.id,
          name: assignment.name,
          unit: assignment.unitType,
          variant: assignment.variant,
          exposedAt: assignment._switchback
              ? _switchbackExposedAt(assignment)
              : _clock.millis(),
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
    _checkReady(true);

    return _getAssignment(experimentName, null).variant;
  }

  Map<String, List<String>> getVariableKeys() {
    _checkReady(true);

    final Map<String, List<String>> variableKeys = <String, List<String>>{};

    _indexVariables.forEach((key, value) {
      final List<_ExperimentVariables> keyExperimentVariables = value;
      final List<String> values = List.generate(keyExperimentVariables.length,
          (index) => keyExperimentVariables[index].data.name);
      variableKeys[key] = values;
    });
    return variableKeys;
  }

  dynamic getVariableValue(final String key, final dynamic defaultValue) {
    _checkReady(true);

    final _Assignment? assignment = _getVariableAssignment(key, false);
    if (assignment != null) {
      final Map<String, dynamic> variables = assignment.variables;
      // Queue exposure when assignment exists, regardless of whether key is in variables
      // This matches JavaScript SDK behavior - exposure is logged even when user
      // is not in traffic (eligible=false) to record that the variable was accessed
      if (!assignment.exposed) {
        _triggerExposures(assignment);
      }
      if (variables.containsKey(key)) {
        return variables[key];
      }
    }
    return defaultValue;
  }

  dynamic peekVariableValue(final String key, final dynamic defaultValue) {
    _checkReady(true);

    final _Assignment? assignment = _getVariableAssignment(key, true);
    if (assignment != null) {
      if (assignment.variables.containsKey(key)) {
        return assignment.variables[key];
      }
    }
    return defaultValue;
  }

  void track(final String goalName, final Map<String, dynamic>? properties) {
    _checkNotClosed();

    final GoalAchievement achievement = GoalAchievement(
      name: goalName,
      achievedAt: _clock.millis(),
      properties: properties == null ? null : Map.of(properties),
    );

    _pendingCount++;
    _achievements.add(achievement);

    _logEvent(EventType.goal, achievement);

    _setTimeout();
  }

  Future<void> publish() {
    _checkNotClosed();

    return _flush();
  }

  int getPendingCount() {
    return _pendingCount + _heldCount;
  }

  Future<void> refresh() async {
    _checkNotClosed();

    // A failed context is not recovered by a refresh (JS context.ts _refresh).
    if (_failed) {
      return;
    }

    // After a failed close(), only a successful explicit refresh re-arms
    // automatic refresh (Java setData, JS _init). Joining an automatic refresh
    // in flight counts as explicit.
    if (!_automaticRefresh) {
      _explicitRefresh = true;
    }

    if (!_refreshing) {
      _refreshing = true;
      final Completer<void> refreshing = Completer<void>();
      _refreshFuture = refreshing;

      void fail(dynamic error) {
        _refreshing = false;
        _explicitRefresh = false;
        refreshing.completeError(error);
        _logError(error);
      }

      try {
        _dataProvider.getContextData().future.then((data) {
          // The initial load failed while this refresh was in flight: a
          // failed context stays failed, as a refresh started after the
          // failure would (2.1 kept it failed too).
          if (_failed) {
            _refreshing = false;
            _explicitRefresh = false;
            refreshing.complete();
            return;
          }
          final bool wasReady = isReady();
          try {
            _setData(data);
          } catch (error) {
            fail(error);
            return;
          }
          _refreshing = false;
          _refreshInstalled = true;
          if (_explicitRefresh && _closeFailed) {
            _closeFailed = false;
            _setRefreshTimer();
          }
          _explicitRefresh = false;
          refreshing.complete();
          _logEvent(EventType.refresh, data);
          // This refresh made the context ready before the initial fetch
          // settled: events queued before ready are due now. The ready future
          // still completes when the initial fetch settles, so the ready and
          // error events keep their 2.1 order.
          if (!wasReady && getPendingCount() > 0) {
            _setTimeout();
          }
        }, onError: (error) {
          fail(error);
        });
      } catch (error) {
        fail(error);
      }
      // This call's own refresh, even if the error logger started another.
      return refreshing.future;
    }

    if (_refreshFuture != null) {
      return _refreshFuture!.future;
    }

    return Future.value();
  }

  /// Publishes what is queued and closes the context. The future completes
  /// once nothing is queued and no batch already handed to the publisher can
  /// still fail; it fails if a delivery fails, leaving the context open with
  /// the events queued so close() can be retried.
  ///
  /// Called synchronously inside [ContextPublisher.publish], it does not wait
  /// for the publish that called it: it sends what is queued once, completes
  /// when that has been delivered, and fails if it fails. Another close()
  /// called there meanwhile sends nothing and shares the result, except one
  /// called while that batch is being handed to the publisher: it completes at
  /// once, whether or not the batch is delivered. The context closes only after
  /// that publish, so success does not mean [isClosed]. That future may be
  /// ignored without raising an unhandled error; a caller that awaits it still
  /// sees the failure.
  Future<void> close() {
    if (_closed) {
      return Future.value();
    }

    Completer<void>? closing = _closingFuture;
    final bool starts = closing == null;
    if (closing == null) {
      _clearRefreshTimer();

      if (_pendingCount == 0 && _inFlightFlushes.isEmpty && _running == null) {
        _closed = true;
        _logEvent(EventType.close, null);
        return Future.value();
      }

      closing = Completer<void>();
      _closingFuture = closing;
      // A close started inside the publisher returns another future, so its
      // failure must not surface as unhandled when no caller awaits this one.
      closing.future.then((_) {}, onError: (_) {});
    }

    // Called from inside the publisher, close() does not wait for that
    // publish, which may itself wait for close(). It sends what is queued once,
    // and another one shares its result (Java closeAsync, JS _finalize), unless
    // it is called while that very batch is being sent and so cannot wait for
    // it. Its future may be ignored: a failure then raises no unhandled error
    // (Java's CompletableFuture contract).
    final _Flush? caller = _running;
    Future<void>? queued;
    if (caller != null) {
      if (_nestedClose == null) {
        // Recorded before the publisher runs: a send that throws calls the
        // error logger, whose close() must not send again.
        final Completer<void> nested = Completer<void>();
        _nestedClose = nested.future..then((_) {}, onError: (_) {});
        _sendNested(caller.nested, closes: true)
            .then((_) => nested.complete(), onError: nested.completeError);
      }
      queued = caller.isWithinClose ? Future.value() : _nestedClose;
    }

    if (starts) {
      final Completer<void> started = closing;
      // The context closes only once nothing is queued and no batch already
      // sent can still fail and put its events back, so a failed delivery is
      // retried rather than stranded. Events queued meanwhile (by an exposure
      // logger, or a read still in progress) are sent too. A batch this close
      // sent is not sent again by it: if it fails, the close fails.
      // A batch still out (the publish that called a nested close among
      // them) is awaited directly, never polled through completed futures.
      Future<void> drain() => _flush().then((_) {
            if (_pendingCount == 0 && _inFlightFlushes.isEmpty) {
              return null;
            }
            return _batchesSettled().then((_) => drain());
          });

      (queued == null ? drain() : queued.then((_) => drain())).then((_) {
        _closingFuture = null;
        _nestedClose = null;
        _closed = true;
        started.complete();
        _logEvent(EventType.close, null);
      }).catchError((exception) async {
        // As on success, no batch may still be out once close() settles.
        while (_inFlightFlushes.isNotEmpty) {
          await _batchesSettled();
        }
        // A failed final publish leaves the context open with its events
        // queued, so close() can be retried. Automatic refresh stays off,
        // even when data is installed later (2.1 closed the context here),
        // until a successful explicit refresh().
        _closingFuture = null;
        _nestedClose = null;
        _closeFailed = true;
        started.completeError(exception);
      });
    }

    return queued ?? closing.future;
  }

  // Outside the publisher, waits for every batch already sent, then sends what
  // is queued, including a failed batch's events (JS context.ts _flushPromise).
  // It also waits for every batch the publisher sent from its callback
  // meanwhile, and fails if one failed; their events stay queued for the next
  // call. Inside the publisher, sends at once, since the pending publish may
  // itself wait for this one.
  Future<void> _flush() {
    _clearTimeout();
    final List<Future<void>>? around = _running?.nested;
    if (around != null) {
      return _sendNested(around);
    }
    if (_inFlightFlushes.isNotEmpty) {
      return _batchesSettled().then((_) => _flush());
    }
    final List<Future<void>> calls = [];
    calls.insert(0, _flushBatch(calls));
    return _allDelivered(calls);
  }

  // Sends what is queued for a call made inside the publisher. [around] holds
  // the flushes of the call that is running the publisher, which waits for
  // this one too.
  Future<void> _sendNested(final List<Future<void>> around,
      {final bool closes = false}) {
    final Future<void> future = _flushBatch(around, closes: closes);
    around.add(future);
    return future;
  }

  // Waits for all [flushes], those added meanwhile included, then fails with
  // the first error.
  static Future<void> _allDelivered(final List<Future<void>> flushes) async {
    Object? error;
    for (int i = 0; i < flushes.length; ++i) {
      await flushes[i].then((_) {}, onError: (e) {
        error ??= e;
      });
    }
    if (error != null) {
      throw error!;
    }
  }

  Future<void> _batchesSettled() => Future.wait(List.of(_inFlightFlushes)
      .map((batch) => batch.then((_) {}, onError: (_) {})));

  // [calls] collects the flushes started inside the publisher while this one
  // runs.
  Future<void> _flushBatch(final List<Future<void>> calls,
      {final bool closes = false}) {
    if (_pendingCount == 0) {
      return Future.value();
    }

    // A context whose data failed to load has nothing to publish the events
    // against, so they are dropped (as in 2.1).
    if (_failed) {
      _exposures.clear();
      _achievements.clear();
      _deferred.clear();
      _pendingCount = 0;
      return Future.value();
    }

    final Completer<void> result = Completer<void>();
    // Recorded before the publisher runs: an error logger that retries from
    // a failure then waits for this flush, and close() waits for the retry.
    final Future<void> future = result.future;
    _inFlightFlushes.add(future);
    future
        .then((_) {}, onError: (_) {})
        .whenComplete(() => _inFlightFlushes.remove(future));

    final _Flush flush = _Flush(result, calls, closes, _exposures,
        _achievements, _deferred, _goalsFirst);
    _goalsFirst = null;
    _deferred = LinkedHashSet<Object>.identity();
    _pendingCount = 0;
    _sendNext(flush);
    return future;
  }

  // Sends one batch of [flush], then the next once it is delivered. A
  // switchback exposure whose serving was read before a unit was added goes
  // first, with the units of that read, one batch per set of units in queue
  // order; everything else follows with the current units. The Collector
  // resolves the serving unit again from a publish's units, so a unit added
  // since could make it drop the exposure or record it under another unit
  // (php-sdk Context::publishEarlierSwitchbackUnits).
  //
  // A flush owns the events that were queued when it started, and sends no
  // others: what callbacks queue meanwhile waits for their own publish or the
  // next one. A batch that fails is put back with all those after it.
  void _sendNext(final _Flush flush) {
    final batches = flush.batches;
    bool fresh(Object e) =>
        !flush.deferred.contains(e) && !batches.rejected.contains(e);
    final retrying =
        !flush.exposures.any(fresh) && !flush.achievements.any(fresh);
    final leading = !retrying &&
        batches.confirmed.isEmpty &&
        batches.rejected.isEmpty &&
        flush.deferred.isNotEmpty;
    final firstRetry = retrying || leading
        ? flush.deferred.firstWhere((e) =>
            !batches.rejected.contains(e) && !batches.confirmed.contains(e))
        : null;
    final goalsFirst = (flush.goalsFirst ?? flush.deferred.isNotEmpty) &&
        flush.achievements.any(fresh);
    bool eligible(Object e) {
      if (firstRetry == null) {
        return (!goalsFirst || e is GoalAchievement) && fresh(e);
      }
      if (leading) return identical(e, firstRetry);
      if (batches.rejected.contains(e)) return false;
      if (firstRetry is GoalAchievement) return e is GoalAchievement;
      return e is Exposure &&
          (_servedUnits[e]?.length ?? _units.length) ==
              (_servedUnits[firstRetry]?.length ?? _units.length);
    }

    final remaining = flush.exposures.where(eligible);
    final List<SwitchbackUnit>? served = _servedUnitsDiffer(remaining);
    bool sent(final Exposure exposure) =>
        served == null || _servedUnits[exposure]?.length == served.length;

    final List<Exposure> exposures = remaining.where(sent).toList();
    final List<GoalAchievement> achievements =
        served == null ? flush.achievements.where(eligible).toList() : [];
    final int held = flush.length -
        batches.rejected.length -
        exposures.length -
        achievements.length;
    int counted = 0;
    void hold(int count) {
      _heldCount += count - counted;
      counted = count;
    }

    hold(held);

    void restore(dynamic error) {
      flush.exposures.removeWhere(batches.confirmed.contains);
      flush.achievements.removeWhere(batches.confirmed.contains);
      _pendingCount += flush.length;
      final advanced = batches.confirmed
          .followedBy(batches.rejected)
          .where((e) => !flush.deferred.contains(e));
      if (flush.achievements.any(fresh) &&
          advanced.whereType<Exposure>().isNotEmpty) {
        _goalsFirst = true;
      } else if (flush.exposures.any(fresh) &&
          advanced.whereType<GoalAchievement>().isNotEmpty) {
        _goalsFirst = false;
      } else {
        _goalsFirst ??= flush.goalsFirst;
      }
      flush.deferred.removeWhere(batches.confirmed.contains);
      flush.deferred.removeWhere(batches.rejected.contains);
      _deferred.addAll(flush.deferred);
      _deferred.addAll(batches.rejected);
      flush.exposures.removeWhere(batches.rejected.contains);
      flush.achievements.removeWhere(batches.rejected.contains);
      _exposures.insertAll(0, flush.exposures);
      _achievements.insertAll(0, flush.achievements);
      _exposures.addAll(batches.rejected.whereType<Exposure>());
      _achievements.addAll(batches.rejected.whereType<GoalAchievement>());
      hold(0);
      _logError(error);
      flush.result.completeError(error);
    }

    void delivered(final PublishEvent event) {
      if (held == 0) {
        flush.result.complete();
        _logEvent(EventType.publish, event);
        return;
      }
      flush.exposures.removeWhere(sent);
      _logEvent(EventType.publish, event);
      hold(0);
      _sendNext(flush);
    }

    try {
      final List<Unit> units = [];
      for (final SwitchbackUnit unit in served ?? _currentUnits()) {
        units.add(Unit(
            type: unit.type,
            uid: utf8
                .decode(_getUnitHash(unit.type, Hashing.hashInput(unit.uid)))));
      }

      final PublishEvent event = PublishEvent(
        hashed: true,
        units: units,
        publishedAt: _clock.millis(),
        exposures: exposures,
        goals: achievements,
        attributes: _attributes.toList(),
      );

      // Restored rather than cleared, so a nested publish() does not hide
      // the outer publisher from a close() it makes afterwards.
      flush.outer = _running;
      T invokePublisher<T>(T Function() invoke) {
        final outer = _running;
        _running = flush;
        try {
          return invoke();
        } finally {
          _running = outer;
        }
      }

      final sender = batchSenderFor(_eventHandler);
      if (sender != null) {
        batches.send(event, (body, pending) {
          hold(held + pending);
          return invokePublisher(() => sender(body));
        },
            _eventLogger == null
                ? null
                : (part) => _logEvent(EventType.publish, part)).then((_) {
          if (held == 0 && batches.failure != null) {
            restore(batches.failure);
            return;
          }
          hold(0);
          if (held == 0) {
            flush.result.complete();
            return;
          }
          flush.exposures.removeWhere(batches.confirmed.contains);
          flush.achievements.removeWhere(batches.confirmed.contains);
          _sendNext(flush);
        }, onError: restore);
        return;
      }
      invokePublisher(() => _eventHandler
          .publish(this, event)
          .future
          .then((_) => delivered(event), onError: restore));
    } catch (error) {
      restore(error);
    }
  }

  List<SwitchbackUnit> _currentUnits() => [
        for (final String unitType in _units.keys)
          SwitchbackUnit(unitType, _units[unitType]!)
      ];

  // The units of the first of [exposures] served with units other than the
  // current ones, or null when there is none. Units are only ever added, and a
  // set UID never changes, so two readings of them differ exactly when their
  // numbers of units do.
  List<SwitchbackUnit>? _servedUnitsDiffer(final Iterable<Exposure> exposures) {
    for (final Exposure exposure in exposures) {
      final List<SwitchbackUnit>? served = _servedUnits[exposure];
      if (served != null && served.length != _units.length) {
        return served;
      }
    }
    return null;
  }

  void _checkNotClosed() {
    if (_closed) {
      throw Exception("ABSmartly Context is closed");
    } else if (_closing) {
      throw Exception("ABSmartly Context is closing");
    }
  }

  void _checkReady(final bool expectNotClosed) {
    if (!isReady()) {
      throw Exception("ABSmartly Context is not yet ready");
    } else if (expectNotClosed) {
      _checkNotClosed();
    }
  }

  bool _unitMatches(final Experiment experiment, final _Assignment assignment) {
    return experiment.id == assignment.id &&
        experiment.unitType == assignment.unitType &&
        experiment.iteration == assignment.iteration &&
        experiment.fullOnVariant == assignment.fullOnVariant &&
        const ListEquality()
            .equals(experiment.trafficSplit, assignment.trafficSplit);
  }

  // Whether the Collector's Registry can serve this switchback's schedule: a
  // start that is set, hour aligned and in [0, 10000-01-01) (it is used as
  // served, never rounded), a period > 0 and at least two arms. An unservable
  // schedule only replaces the draw: assignment rules and full-on still apply.
  // A period the Collector cannot read as a 64-bit integer (on the web an
  // int may be 2^63 or more, or infinite: an overflowing JSON number, or a
  // provider-built Experiment) and a non-finite seed are unservable too, so
  // they never reach the draw.
  static bool _switchbackScheduleServable(final _ExperimentVariables entry) {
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
      final _ExperimentVariables entry, final int now) {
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
      final _ExperimentVariables entry, final int now,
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
  SwitchbackServing _switchbackServing(final _ExperimentVariables entry,
      final SwitchbackServing? cached, final int now) {
    if (cached != null && cached.status != SwitchbackStatus.absent) {
      return cached;
    }
    return _resolveSwitchbackServing(entry, now);
  }

  // The unit type a switchback with no serving unit is recorded under (an
  // override is still exposed): the first linked type of a readable cluster
  // map, otherwise the declared unitType the legacy path reads.
  static String _switchbackFallbackUnitType(final _ExperimentVariables entry) {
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
    for (final Attribute attribute in _attributes) {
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
  static bool _sameSwitchbackIdentity(final _ExperimentVariables? previous,
      final _ExperimentVariables installed) {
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

  void _dropSwitchbackEpoch(final String experimentName) {
    final _SwitchbackEpoch? epoch = _switchbackEpochs.remove(experimentName);
    if (epoch != null) {
      for (final int period in epoch.periods) {
        _assignmentCache.remove(_switchbackCacheKey(experimentName, period));
      }
      _unscheduledSlots.remove(experimentName);
      // A unit decision from before the switchback does not outlive it.
      _assignmentCache.remove(experimentName);
    }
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
      final _ExperimentVariables entry, final int? periodIndex) {
    final _SwitchbackEpoch epoch = _switchbackEpochs[experimentName] ??=
        _SwitchbackEpoch(entry._switchbackGeneration);
    if (periodIndex == null) {
      return;
    }
    if (!epoch.periods.contains(periodIndex)) {
      epoch.periods.add(periodIndex);
      epoch.periods.sort();
    }
    while (epoch.periods.length > _switchbackRetainedPeriods) {
      final int evicted =
          epoch.periods.removeAt(epoch.periods.first == periodIndex ? 1 : 0);
      _assignmentCache.remove(_switchbackCacheKey(experimentName, evicted));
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
      final _Assignment assignment,
      final _ExperimentVariables entry,
      final SwitchbackServing? cachedServing,
      final int? custom,
      final int? periodIndex,
      final int now) {
    final Experiment data = entry.data;
    assignment._grid = entry._grid;
    assignment._ruleKey = entry._ruleKey;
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
          _audienceMatcher.evaluate(data.audience!, _getAttributesMap());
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

    final VariantAssigner assigner = _getVariantAssigner(
        unit.type, _getUnitHash(unit.type, Hashing.hashInput(unit.uid)));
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
  // assignment was cached (the _attrsSeq bump invalidates it). This map is what
  // audience filters and rule conditions evaluate against. Built only when one
  // of them needs it, and once per _attrsSeq (JS _getAttributesMap). Readers
  // must not modify it.
  Map<String, dynamic> _getAttributesMap() {
    final Map<String, dynamic>? cached = _attrsMapCache;
    if (cached != null && _attrsMapCacheSeq == _attrsSeq) {
      return cached;
    }
    ContextCounters.attributesMapBuilds++;
    final Map<String, dynamic> attrs = {};
    attrs.addAll(_systemAttributes);
    for (final Attribute attr in _attributes) {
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
    return _audienceMatcher.parseRules(experiment.assignmentRules ?? "") ??
        const [];
  }

  _RuleResult? _resolveRule(final _ExperimentVariables entry,
      final Map<String, dynamic> attrs, final bool unitPinnedMissing,
      {String? unitType}) {
    final Experiment experiment = entry.data;
    final int variantCount = experiment.variants.length;
    // Parsed once per installed experiment; invalid rules are cached as an
    // empty list so they are not parsed again until the next refresh.
    final List rules = entry._rules ??= _parseRules(experiment);
    ContextCounters.ruleEvaluations++;
    final RuleAction? action =
        _audienceMatcher.evaluateParsedRules(rules, _environmentName, attrs);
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
    final Object? uid = unitPinnedMissing ? null : _units[ruleUnitType];
    if (uid == null) {
      return _RuleResult(experiment.fullOnVariant, true);
    }

    final VariantAssigner assigner = _getVariantAssigner(
        ruleUnitType, _getUnitHash(ruleUnitType, Hashing.hashInput(uid)));
    return _RuleResult(
        assigner.assign(split, experiment.seedHi, experiment.seedLo), false);
  }

  // Only the (id, iteration) of each holdout, in order: a same-iteration seed
  // or split edit must not force a duplicate exposure (JS context.ts
  // holdoutSetMatches). Compared against the values recorded when the
  // assignment was resolved, so a holdout instance edited and installed again
  // is still seen as changed.
  static bool _holdoutSetMatches(
      final _ExperimentVariables experiment, final _Assignment assignment) {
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

    final Object? uid = _units[unitType];
    if (uid == null) {
      return null;
    }

    final VariantAssigner assigner = _getVariantAssigner(
        unitType, _getUnitHash(unitType, Hashing.hashInput(uid)));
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
      final _ExperimentVariables entry, final _Assignment assignment) {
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
        final Result? match = _audienceMatcher.evaluate(
            experiment.audience!, _getAttributesMap());
        // An indeterminate (null) result counts as a match, as on a fresh
        // read (Java and JS audienceMatches).
        final bool newAudienceMismatch = match != null && !match.get();
        if (newAudienceMismatch != assignment.audienceMismatch) {
          return false;
        }
      }
      assignment._ruleKey = key;
      assignment._attrsSeq = _attrsSeq;
    }
    return true;
  }

  // The decision for [experimentName], from its cached slot when that is still
  // current. [callerNow] is the clock reading of a variable read, shared by the
  // candidates it checks.
  _Assignment _getAssignment(
      final String experimentName, final int? callerNow) {
    ContextCounters.assignmentLookups++;
    final _ExperimentVariables? experiment = _index[experimentName];
    final int? custom = _cassignments[experimentName];
    final int? override = _overrides[experimentName];
    if (experiment != null && experiment._switchback) {
      return _getSwitchbackAssignment(experimentName, experiment, custom,
          override, callerNow ?? _clock.millis());
    }

    final _Assignment? cached = _assignmentCache[experimentName];
    final bool current = cached != null &&
        !cached._switchback &&
        _isUnitAssignmentCurrent(cached, custom, override, experiment);
    if (current &&
        (custom == null ||
            experiment == null ||
            cached._checkedInstall == _installs ||
            !_isCustomOverruled(cached, custom))) {
      return cached;
    }
    // cache miss or out-dated
    final _Assignment assignment =
        _resolveAssignment(experimentName, experiment, custom, override);
    // The variant and whether the unit was assigned tell the same decision: a
    // changed full-on variant or traffic split is not current. So does the
    // audience result when it is strict; otherwise it decides nothing, and the
    // one that was exposed is kept.
    if (current &&
        assignment.variant == cached.variant &&
        assignment.assigned == cached.assigned &&
        (assignment.audienceMismatch == cached.audienceMismatch ||
            !experiment!.data.audienceStrict)) {
      assignment._exposureQueued = cached.exposed || cached._exposureQueued;
      if (assignment._exposureQueued) {
        assignment.audienceMismatch = cached.audienceMismatch;
      }
    }
    // Resolving can run app code (an audience deserializer). If it installed
    // data and read this name again, the decision of that read stays.
    final _Assignment? newer = _assignmentCache[experimentName];
    if (identical(_index[experimentName], experiment) ||
        newer == null ||
        identical(newer, cached)) {
      _assignmentCache[experimentName] = assignment;
    }
    return assignment;
  }

  // A switchback reads the clock once per resolution: [now] selects the period
  // slot and stamps the exposure (see _queueExposure). Each period has its own
  // slot, keyed by name + U+001F + period index.
  _Assignment _getSwitchbackAssignment(
      final String experimentName,
      final _ExperimentVariables experiment,
      final int? custom,
      final int? override,
      final int now) {
    final int? periodIndex = _currentSwitchbackPeriod(experiment, now);
    final Map<String, _Assignment> slots =
        periodIndex != null ? _assignmentCache : _unscheduledSlots;
    final String cacheKey = periodIndex != null
        ? _switchbackCacheKey(experimentName, periodIndex)
        : experimentName;
    final _Assignment? cached = slots[cacheKey];
    if (cached != null &&
        _isSwitchbackAssignmentCurrent(cached, custom, override, experiment)) {
      return cached.._resolvedAt = now;
    }
    // Within one period slot the serving unit and cluster key are read once:
    // a slot replaced in the same epoch, e.g. after setAttribute changed the
    // audience, keeps its cluster.
    final _Assignment assignment = _resolveAssignment(
        experimentName, experiment, custom, override,
        cachedServing: cached?._switchbackServing,
        periodIndex: periodIndex,
        now: now);

    // Resolving can run app code (an audience deserializer), which may install
    // data or read this slot. A decision under a replaced definition is not
    // kept. One a nested read cached is reused, with its exposure, when it
    // also answers this read, and is never replaced once exposed.
    bool installed() =>
        _index[experimentName]?._switchbackGeneration ==
        experiment._switchbackGeneration;
    if (!installed()) {
      return assignment;
    }
    final _Assignment? newer = slots[cacheKey];
    if (newer != null && !identical(newer, cached)) {
      final bool current =
          _isSwitchbackAssignmentCurrent(newer, custom, override, experiment);
      if (!installed() || !identical(slots[cacheKey], newer)) {
        return assignment;
      }
      if (current) {
        return newer.._resolvedAt = now;
      }
      if (newer.exposed) {
        return assignment;
      }
    }
    slots[cacheKey] = assignment;
    _retainSwitchbackPeriod(experimentName, experiment, periodIndex);
    return assignment;
  }

  _Assignment _resolveAssignment(
      final String experimentName,
      final _ExperimentVariables? experiment,
      final int? custom,
      final int? override,
      {final SwitchbackServing? cachedServing,
      final int? periodIndex,
      final int now = 0}) {
    ContextCounters.slowAssignmentLookups++;
    final bool sb = experiment != null && experiment._switchback;
    final _Assignment assignment = _Assignment();
    assignment.name = experimentName;
    assignment.eligible = true;
    assignment._resolvedAt = now;
    assignment._customAssignment = custom;
    assignment._checkedInstall = _installs;

    // Resolved for overrides too: the holdouts still publish their exposures.
    final List<ContextHoldout>? holdouts = experiment?._holdouts;
    if (holdouts != null) {
      ContextCounters.coveredAssignmentResolutions++;
      final _ExperimentVariables covered = experiment!;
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
      if (sb) {
        assignment.id = experiment.data.id;
        assignment._grid = experiment._grid;
        final SwitchbackServing serving =
            _switchbackServing(experiment, cachedServing, now);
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
      if (sb) {
        _resolveSwitchbackAssignment(
            assignment, experiment, cachedServing, custom, periodIndex, now);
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
          final Result? match = _audienceMatcher.evaluate(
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
          final Object? uid = _units[experiment.data.unitType];
          if (uid != null) {
            final Uint8List unitHash =
                _getUnitHash(unitType, Hashing.hashInput(uid));

            final VariantAssigner assigner =
                _getVariantAssigner(unitType, unitHash);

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
        (assignment.variant < experiment.variables.length)) {
      assignment.variables = experiment.variables[assignment.variant] ?? {};
    }

    assignment._attrsSeq = _attrsSeq;
    return assignment;
  }

  // Whether the audience, full-on, traffic or a missing unit decided instead of
  // [custom]. A refresh or the unit can change that, so the decision is then
  // made again, once, and exposed again only when it differs. JS and 2.2 make
  // and expose it again on every read; Java never does.
  static bool _isCustomOverruled(
          final _Assignment assignment, final int custom) =>
      custom != assignment.variant &&
      !assignment.overridden &&
      !assignment._ruleOverride &&
      !assignment._suppressed;

  // Validate a unit experiment's cached slot without comparing grids.
  @pragma('vm:prefer-inline')
  bool _isUnitAssignmentCurrent(final _Assignment assignment, final int? custom,
      final int? override, final _ExperimentVariables? experiment) {
    if (override != null) {
      return assignment.overridden &&
          assignment.variant == override &&
          (experiment == null ||
              identical(experiment._holdouts, assignment._holdoutsSeen) ||
              _holdoutSetMatches(experiment, assignment));
    } else if (experiment == null) {
      return !assignment.assigned && !assignment._ruleOverride;
    } else if (assignment._ruleOverride ||
        custom == assignment._customAssignment) {
      return _unitMatches(experiment.data, assignment) &&
          _audienceMatches(experiment, assignment) &&
          (identical(experiment._holdouts, assignment._holdoutsSeen) ||
              _holdoutSetMatches(experiment, assignment));
    }
    return false;
  }

  bool _isSwitchbackAssignmentCurrent(
      final _Assignment assignment,
      final int? custom,
      final int? override,
      final _ExperimentVariables entry) {
    final _SwitchbackGrid? grid = assignment._grid;
    if (grid == null || !entry._grid!.sameAs(grid)) {
      return false;
    }
    if (override != null) {
      return assignment.overridden && assignment.variant == override;
    }
    // A slot is current for the custom assignment it was resolved with
    // (java-sdk): its variant is often not the custom one (control, full-on, a
    // rule), and must not be re-exposed for it.
    if (assignment.overridden ||
        (!assignment._ruleOverride && custom != assignment._customAssignment)) {
      return false;
    }
    final Experiment experiment = entry.data;
    // A switchback that did not resolve an eligible cluster never consulted
    // its rules or audience (the Collector evaluates them only for a cluster
    // key), so a change to either cannot make it stale.
    return experiment.id == assignment.id &&
        experiment.iteration == assignment.iteration &&
        experiment.fullOnVariant == assignment.fullOnVariant &&
        const ListEquality()
            .equals(experiment.trafficSplit, assignment.trafficSplit) &&
        (assignment._switchbackServing?.status != SwitchbackStatus.eligible ||
            _audienceMatches(entry, assignment));
  }

  // The experiment that decides [key] (java-sdk getVariableAssignment). The
  // candidates define the key in any variant, in experiment id order. The first
  // one the unit is in (assigned, overridden or rule-won) wins whether or not
  // its variant defines the key; otherwise the first held-out one does. Falling
  // through to a later experiment by variant would bias the winner. Only the
  // winner is exposed, by the caller, but unless peeking every candidate checked
  // fires its holdouts. All are read at one clock reading, taken only when one
  // is a switchback.
  _Assignment? _getVariableAssignment(final String key, final bool peek) {
    _Assignment? heldOut;
    int? now;
    for (final _ExperimentVariables candidate in _variableCandidates(key)) {
      if (candidate._switchback) {
        now ??= _clock.millis();
      }
      final _Assignment assignment = _getAssignment(candidate.data.name, now);
      final bool wins = assignment.assigned ||
          assignment.overridden ||
          assignment._ruleOverride;
      final List<_HoldoutAssignment?>? holdoutAssignments =
          assignment._holdoutAssignments;
      // An exposed winner fired its holdouts with its own exposure.
      if (!peek &&
          holdoutAssignments != null &&
          !(wins && assignment.exposed)) {
        _triggerHoldoutExposures(assignment._holdouts!, holdoutAssignments);
      }
      if (wins) {
        return assignment;
      }
      if (assignment._suppressed) {
        heldOut ??= assignment;
      }
    }
    return heldOut;
  }

  List<_ExperimentVariables> _variableCandidates(final String key) {
    ContextCounters.variableCandidateLookups++;
    return _indexVariables[key] ?? const [];
  }

  // The hash is computed once per unit type and kept: every assignment and
  // every publish of a context uses the same unit identity.
  Uint8List _getUnitHash(final String unitType, final Object unitUID) {
    return _hashedUnits[unitType] ??
        (_hashedUnits[unitType] = Hashing.hashUnitValue(unitUID));
  }

  VariantAssigner _getVariantAssigner(
      final String unitType, final Uint8List unitHash) {
    return _assigners[unitType] ??
        (_assigners[unitType] = VariantAssigner(unitHash));
  }

  void _setTimeout() {
    if (isReady() && _publishDelay >= 0) {
      _timeout ??= Timer(Duration(milliseconds: _publishDelay), () {
        // The failure is already reported through the event logger and the
        // events stay queued for the next publish.
        _flush().catchError((_) {});
      });
    }
  }

  void _clearTimeout() {
    if (_timeout != null) {
      _timeout!.cancel();
      _timeout = null;
    }
  }

  void _setRefreshTimer() {
    if ((_refreshInterval > 0) &&
        (_refreshTimer == null) &&
        !_closing &&
        !_closed &&
        !_closeFailed) {
      _refreshTimer =
          Timer.periodic(Duration(milliseconds: _refreshInterval), (timer) {
        // Refresh failures are reported through the event logger.
        _automaticRefresh = true;
        try {
          refresh().catchError((_) {});
        } finally {
          _automaticRefresh = false;
        }
      });
    }
  }

  void _clearRefreshTimer() {
    if (_refreshTimer != null) {
      _refreshTimer!.cancel();
      _refreshTimer = null;
    }
  }

  void _setData(final ContextData data) {
    final Map<String, _ExperimentVariables> index = {};
    final Map<String, List<_ExperimentVariables>> indexVariables = {};

    // JS context.ts _init.
    final Map<int, ContextHoldout> holdoutsById = {};
    for (final ContextHoldout holdout in data.holdouts) {
      if (holdout.split.isNotEmpty) {
        holdoutsById[holdout.id] = holdout;
      }
    }

    for (Experiment experiment in data.experiments) {
      final _ExperimentVariables experimentVariables = _ExperimentVariables();
      experimentVariables.data = experiment;
      if (experiment.randomizationType == _randomizationSwitchback) {
        // An equal grid keeps the previous object, so cached assignments still
        // match it by identity and warm reads never compare its lists.
        final _SwitchbackGrid grid = _SwitchbackGrid(experiment);
        final _SwitchbackGrid? previousGrid = _index[experiment.name]?._grid;
        experimentVariables._grid =
            (previousGrid != null && previousGrid.equals(grid))
                ? previousGrid
                : grid;
        experimentVariables._switchbackSources =
            SwitchbackServing.sources(experiment.switchbackClusters);
        experimentVariables._switchbackServable =
            _switchbackScheduleServable(experimentVariables);
      } else if (holdoutsById.isNotEmpty) {
        experimentVariables._holdouts =
            _resolveHoldouts(experiment.holdoutIds, holdoutsById);
      }
      // An unchanged key keeps the previous String, so cached assignments
      // still match it by identity and reads never compare rule contents.
      final String ruleKey = _ruleKey(experiment);
      final String? previousKey = _index[experiment.name]?._ruleKey;
      experimentVariables._ruleKey =
          (previousKey != null && previousKey == ruleKey)
              ? previousKey
              : ruleKey;
      for (ExperimentVariant variant in experiment.variants) {
        if ((variant.config != null) && variant.config!.isNotEmpty) {
          final Map<String, dynamic>? variables = _variableParser.parse(
              this, experiment.name, variant.name, variant.config!);

          variables?.forEach((key, value) {
            List<_ExperimentVariables>? keyExperimentVariables =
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

    // A switchback keeps its previous generation, and its cached slots, only
    // while its identity is unchanged.
    for (final _ExperimentVariables installed in index.values) {
      if (installed._switchback) {
        final _ExperimentVariables? previous = _index[installed.data.name];
        installed._switchbackGeneration =
            _sameSwitchbackIdentity(previous, installed)
                ? previous!._switchbackGeneration
                : ++_switchbackGenerationCounter;
      }
    }

    _index = index;
    _indexVariables = indexVariables;
    _data = data;
    ++_installs;

    // Decisions of unit experiments are kept, also of removed ones, as in Java
    // and JS: dropping them would expose again an experiment that comes back.
    // That is one per experiment name read in the context's life.
    for (final String name in _switchbackEpochs.keys.toList()) {
      if (_switchbackEpochs[name]!.generation !=
          index[name]?._switchbackGeneration) {
        _dropSwitchbackEpoch(name);
      }
    }

    _setRefreshTimer();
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

  void _setDataFailed(exception) {
    _index = {};
    _indexVariables = {};
    _data = ContextData();
    _failed = true;
    _failedErrors[this] = exception;
  }

  // A throwing event logger must not change control flow (JS context.ts
  // _logEvent/_logError swallow observer exceptions).
  void _logEvent(final EventType event, final dynamic data) {
    try {
      _eventLogger?.handleEvent(this, event, data);
    } catch (_) {}
  }

  void _logError(final dynamic error) => _logEvent(EventType.error, error);

  final Clock _clock;
  final int _publishDelay;
  final int _refreshInterval;
  final ContextPublisher _eventHandler;
  final ContextDataProvider _dataProvider;
  final VariableParser _variableParser;
  final AudienceMatcher _audienceMatcher;
  final ContextEventLogger? _eventLogger;
  String? _environmentName;

  // Each UID as set, a String or a num: a number keeps its type for hashing.
  final Map<String, Object> _units = {};
  bool _failed = false;
  ContextData? _data;
  Map<String, _ExperimentVariables> _index = {};
  Map<String, List<_ExperimentVariables>> _indexVariables = {};

  final Map<String, Uint8List> _hashedUnits = {};
  final Map<String, VariantAssigner> _assigners = {};
  final Map<String, _Assignment> _assignmentCache = {};
  int _installs = 0;
  // Per name, the slot of a switchback before its anchor or with an unservable
  // schedule. Kept apart from [_assignmentCache], whose bare names hold unit
  // decisions.
  final Map<String, _Assignment> _unscheduledSlots = {};
  final Map<int, Map<String, _HoldoutAssignment>> _holdoutAssignmentCache = {};
  final Map<String, _SwitchbackEpoch> _switchbackEpochs = {};
  int _switchbackGenerationCounter = 0;

  static const String _randomizationSwitchback = 'switchback';
  static const String _switchbackKeySeparator = '\u001f';
  static const int _switchbackRetainedPeriods = 2;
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

  final List<Exposure> _exposures = [];
  // The units each queued switchback exposure was served with, kept off
  // [Exposure] so they never reach the payload.
  final Expando<List<SwitchbackUnit>> _servedUnits =
      Expando<List<SwitchbackUnit>>();
  final List<GoalAchievement> _achievements = [];
  bool? _goalsFirst;
  Set<Object> _deferred = LinkedHashSet<Object>.identity();
  final List<Attribute> _attributes = [];
  final Map<String, dynamic> _systemAttributes = {};
  Map<String, dynamic>? _attrsMapCache;
  int _attrsMapCacheSeq = 0;
  final Map<String, int> _overrides = {};
  final Map<String, int> _cassignments = {};
  int _pendingCount = 0;
  // Events a flush took from the queue and has not handed to the publisher yet.
  int _heldCount = 0;
  int _attrsSeq = 0;
  bool _closed = false;
  bool _refreshing = false;
  // The flush whose batch the publisher is being called with.
  _Flush? _running;
  bool _refreshInstalled = false;
  bool _closeFailed = false;
  bool _automaticRefresh = false;
  bool _explicitRefresh = false;
  Completer<void>? _readyFuture;
  Completer<void>? _closingFuture;
  bool get _closing => _closingFuture != null;
  // The result of the first close() made inside the publisher while closing.
  Future<void>? _nestedClose;
  Completer<void>? _refreshFuture;
  final Set<Future<void>> _inFlightFlushes = <Future<void>>{};
  Timer? _timeout;
  Timer? _refreshTimer;
}

/// [Context.create] for a client's [application] and [environment], which
/// audiences and assignment rules read. Not exported from the package.
Context createClientContext(
        final Clock clock,
        final ContextConfig config,
        final Completer<ContextData> dataFuture,
        final ContextDataProvider dataProvider,
        final ContextPublisher eventHandler,
        final VariableParser variableParser,
        final AudienceMatcher audienceMatcher,
        final ContextEventLogger? eventLogger,
        {final String? application,
        final String? environment}) =>
    Context._(clock, config, dataFuture, dataProvider, eventHandler,
        variableParser, audienceMatcher, eventLogger, application, environment);

// The events one flush took from the queue and has not delivered yet, in queue
// order.
class _Flush {
  _Flush(this.result, this.nested, this.closes, final List<Exposure> exposures,
      final List<GoalAchievement> achievements, this.deferred, this.goalsFirst)
      : exposures = List.of(exposures),
        achievements = List.of(achievements) {
    exposures.clear();
    achievements.clear();
  }

  final Completer<void> result;
  final batches = PublishBatches();
  final Set<Object> deferred;
  final bool? goalsFirst;
  // The flushes started inside the publisher during the same call.
  final List<Future<void>> nested;
  // Whether a close() made inside the publisher sent it.
  final bool closes;
  // The flush whose publisher call is running around this one's.
  _Flush? outer;
  final List<Exposure> exposures;
  final List<GoalAchievement> achievements;

  int get length => exposures.length + achievements.length;

  bool get isWithinClose => closes || (outer?.isWithinClose ?? false);
}

// The contexts [Context.create] made, as opposed to an app's own class that
// implements [Context] (a fake, say), which has none of the private members.
final Expando<bool> _sdkContexts = Expando<bool>();

// Kept outside Context, so readyError() also answers for an app's own class
// that implements it.
final Expando<Object> _failedErrors = Expando<Object>();

/// Lifecycle aliases with the JavaScript SDK's names, and custom field values.
/// Extension methods rather than members of [Context], so classes that
/// implement [Context] keep compiling; for those they use its public members.
extension ContextExtensions on Context {
  /// Sets several units at once, each a [String] or a [num].
  /// [Context.setUnits] keeps its 2.1 `Map<String, String>` parameter.
  void setUnitValues(final Map<String, Object> units) {
    for (final entry in units.entries) {
      setUnit(entry.key, entry.value);
    }
  }

  /// The error the context data failed to load with, or null.
  dynamic readyError() {
    return _failedErrors[this];
  }

  /// Same as [Context.isClosed].
  bool isFinalized() {
    return isClosed();
  }

  /// Same as [Context.isClosing].
  bool isFinalizing() {
    return isClosing();
  }

  /// Same as [Context.close].
  Future<void> finalize() {
    return close();
  }

  /// The UID of [unitType] as set: a [String] or a [num].
  Object? getUnitValue(final String unitType) {
    final Context self = this;
    return _isSdkContext ? self._units[unitType] : getUnit(unitType);
  }

  /// Every unit as set, numbers included.
  Map<String, Object> getUnitValues() {
    final Context self = this;
    return Map.of(_isSdkContext ? self._units : getUnits());
  }

  bool get _isSdkContext => _sdkContexts[this] == true;

  void _logFieldError(final Object error) {
    if (_isSdkContext) {
      _logError(error);
    }
  }

  Set<String> getCustomFieldKeys() {
    return {
      for (final experiment in getData().experiments)
        for (final field in experiment.customFieldValues ?? []) field.name,
    };
  }

  dynamic getCustomFieldValue(final String experimentName, final String key) {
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
          _logFieldError(e);
          return null;
        }
      case 'boolean':
        return field.value == 'true';
      default:
        _logFieldError(Exception(
            "Unknown custom field type '${field.type}' for experiment '$experimentName' and key '$key' - you may need to upgrade to the latest SDK version"));
        return null;
    }
  }

  String? getCustomFieldValueType(
      final String experimentName, final String key) {
    return _customField(experimentName, key)?.type;
  }

  CustomFieldValue? _customField(
          final String experimentName, final String key) =>
      getData()
          .experiments
          .lastWhereOrNull((experiment) => experiment.name == experimentName)
          ?.customFieldValues
          ?.firstWhereOrNull((field) => field.name == key);

  Set<String> customFieldKeys() => getCustomFieldKeys();

  dynamic customFieldValue(final String experimentName, final String key) =>
      getCustomFieldValue(experimentName, key);

  String? customFieldValueType(final String experimentName, final String key) =>
      getCustomFieldValueType(experimentName, key);
}

class _ExperimentVariables {
  late Experiment data;
  List<Map<String, dynamic>?> variables = [];
  // Rule key of [data], set when installed, and its rules, parsed on first
  // use. _setData installs new entries, so neither outlives its rules.
  String _ruleKey = "";
  List? _rules;
  List<ContextHoldout>? _holdouts;
  bool get _switchback => _grid != null;
  // switchbackClusters in declared order: each linked unit type with its
  // parsed path. Null when the map is missing, empty or unreadable: the
  // legacy path.
  List<SwitchbackSource>? _switchbackSources;
  _SwitchbackGrid? _grid;
  bool _switchbackServable = false;
  // Carried over from the previous install while the switchback identity is
  // unchanged, otherwise a fresh value.
  int _switchbackGeneration = 0;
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

  bool equals(final _SwitchbackGrid other) =>
      id == other.id &&
      iteration == other.iteration &&
      unitType == other.unitType &&
      sameAs(other);

  bool sameAs(final _SwitchbackGrid other) {
    if (identical(this, other)) {
      return true;
    }
    ContextCounters.switchbackGridComparisons++;
    return startAt == other.startAt &&
        periodMs == other.periodMs &&
        designType == other.designType &&
        const ListEquality().equals(clusterEntries, other.clusterEntries) &&
        const ListEquality().equals(clusterValues, other.clusterValues);
  }

  static List<String?>? _copyClusters(final Map<String, String?>? value) =>
      value == null
          ? null
          : List.unmodifiable([
              for (final MapEntry<String, String?> entry in value.entries) ...[
                entry.key,
                entry.value
              ]
            ]);

  static List<String>? _copyValues(final List<String>? value) =>
      value == null ? null : List.unmodifiable(value);
}

// Lifecycle of one switchback experiment's cache slots: the unscheduled slot
// (pre-anchor or an unservable grid) and its period slots, all created under
// one generation. Indices of different generations are never compared: a
// changed start or period length re-maps them.
class _SwitchbackEpoch {
  _SwitchbackEpoch(this.generation);

  final int generation;
  // Sorted ascending; at most _switchbackRetainedPeriods entries.
  final List<int> periods = [];
}

class _Assignment {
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
  bool exposed = false;
  // An equal decision before this one was exposed: only its holdouts still are.
  bool _exposureQueued = false;
  // Set on a switchback's slots only.
  _SwitchbackGrid? _grid;
  SwitchbackServing? _switchbackServing;
  bool _switchbackSilent = false;
  int? _customAssignment;
  // The [Context._installs] at which this decision was last made or confirmed.
  int _checkedInstall = -1;
  int _resolvedAt = 0;
  bool get _switchback => _grid != null;
  int _attrsSeq = 0;
}

/// Test seam: private state of a [Context]. Not exported from the package.
class ContextProbe {
  ContextProbe(this._context);

  final Context _context;

  List<Exposure> get exposures => _context._exposures;
  int get cachedSlots =>
      _context._assignmentCache.length + _context._unscheduledSlots.length;
  bool get hasTimeout => _context._timeout != null;
  bool get hasRefreshTimer => _context._refreshTimer != null;
  void cancelRefreshTimer() => _context._clearRefreshTimer();
  void cancelTimeout() => _context._clearTimeout();
  void install(final ContextData data) => _context._setData(data);
  Uint8List unitHash(final String unitType) => _context._getUnitHash(
      unitType, Hashing.hashInput(_context._units[unitType]!));
}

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
  final _ExperimentVariables? experiment = context._index[experimentName];
  final int? period = experiment != null && experiment._switchback
      ? Context._currentSwitchbackPeriod(experiment, context._clock.millis())
      : null;
  final _Assignment? assignment =
      experiment != null && experiment._switchback && period == null
          ? context._unscheduledSlots[experimentName]
          : context._assignmentCache[period == null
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
/// An app's own class that implements [Context] has only its public members,
/// which read a variable across experiments: the variables are then those of
/// the keys no other experiment defines.
MapEntry<int, Map<String, dynamic>> exposedTreatmentWithVariables(
    final Context context, final String experimentName) {
  if (_sdkContexts[context] == true) {
    return context._exposedTreatment(experimentName);
  }
  final int variant = context.getTreatment(experimentName);
  final Map<String, dynamic> variables = {};
  context.getVariableKeys().forEach((key, experiments) {
    if (experiments.length == 1 && experiments.single == experimentName) {
      final dynamic value = context.peekVariableValue(key, _noValue);
      if (!identical(value, _noValue)) {
        variables[key] = value;
      }
    }
  });
  return MapEntry(variant, variables);
}

const Object _noValue = Object();
