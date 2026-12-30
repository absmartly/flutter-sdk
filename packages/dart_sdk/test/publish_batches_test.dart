import 'dart:async';
import 'dart:convert';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

import 'support/test_response.dart';
import 'switchback_test_support.dart' as sb;

class _Recorder implements HTTPClient {
  final statuses = <int>[];
  final sizes = <int>[];
  final goals = <List<String>>[];
  final units = <List<dynamic>>[];
  final attributes = <List<dynamic>>[];
  final exposures = <List<String>>[];
  void Function()? onPut;
  Future<void> Function()? onPutAsync;

  @override
  Future<Response> put(String url, Map<String, String>? query,
      Map<String, String>? headers, List<int>? body) async {
    sizes.add(body!.length);
    final data = jsonDecode(utf8.decode(body));
    units.add(data['units']);
    attributes.add(data['attributes']);
    exposures
        .add([for (final item in data['exposures']) item['name'] as String]);
    goals.add([for (final goal in data['goals']) goal['name'] as String]);
    onPut?.call();
    final callback = onPutAsync;
    if (callback != null) await callback();
    return TestResponse(
        statusCode: statuses.isEmpty ? 200 : statuses.removeAt(0),
        statusMessage: 'response',
        contentType: 'text/html',
        content: utf8.encode('<html/>'));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<Context> _context(_Recorder recorder,
    {ContextEventSerializer? serializer,
    ContextData? data,
    ContextEventLogger? logger}) async {
  final client = Client.create(
      ClientConfig.create(
          endpoint: 'https://localhost/v1',
          apiKey: 'test',
          application: 'website',
          environment: 'test',
          contextEventSerializer: serializer),
      httpClient: recorder);
  final sdk = ABSmartly(
      ABSmartlyConfig.create(client: client, contextEventLogger: logger));
  final context = sdk.createContextWith(
      ContextConfig.create()
        ..setUnit('user_id', '123')
        ..setUnit('session_id', '456')
        ..setPublishDelay(-1),
      data ?? ContextData());
  await context.waitUntilReady();
  return context;
}

class _PendingLog implements ContextEventLogger {
  final published = <int>[];
  final errors = <int>[];

  @override
  void handleEvent(Context context, EventType type, dynamic data) {
    if (type == EventType.publish) published.add(context.getPendingCount());
    if (type == EventType.error) errors.add(context.getPendingCount());
  }
}

class _RedactingLog implements ContextEventLogger {
  int edits = 0;

  @override
  void handleEvent(Context context, EventType type, dynamic data) {
    if (type != EventType.publish) return;
    final event = data as PublishEvent;
    event.units.first.uid = 'REDACTED';
    event.units.last.type = 'REDACTED';
    event.attributes.first.name = 'REDACTED';
    event.attributes.first.value['tags'][0] = 'REDACTED';
    edits++;
  }
}

class _SameTime implements ContextEventLogger {
  @override
  void handleEvent(Context context, EventType type, dynamic data) {
    if (type == EventType.goal) (data as GoalAchievement).achievedAt = 123;
  }
}

class _CustomSerializer extends DefaultContextEventSerializer {}

void main() {
  const mib = 1024 * 1024;
  const originalUnits = [
    {'type': 'user_id', 'uid': 'ICy5YqxZB1uWSwcVLSNLcA'},
    {'type': 'session_id', 'uid': 'JQz4tRx3Pz-NyLS-hnqaAg'}
  ];

  test('recovers after an outage within the UTF-8 limit', () async {
    final recorder = _Recorder()..statuses.addAll([401, 401, 401]);
    final context = await _context(recorder);
    final payload = {'text': '🌊' * 925000};
    for (final name in ['a', 'b', 'c']) {
      context.track(name, payload);
      await expectLater(context.publish(), throwsException);
    }
    expect(context.getPendingCount(), 3);
    context.track('d', payload);
    await context.publish();
    expect(recorder.sizes, everyElement(lessThanOrEqualTo(9 * mib)));
    expect(recorder.goals.skip(3), [
      ['a', 'b'],
      ['c', 'd']
    ]);
    expect(context.getPendingCount(), 0);
  });

  for (final close in [false, true]) {
    final action = close ? 'close' : 'publish';
    test('a later split request can await a nested $action', () async {
      final recorder = _Recorder()..statuses.add(413);
      final log = _PendingLog();
      final context = await _context(recorder, logger: log);
      context.track('first', null);
      context.track('second', null);
      final pending = <int>[];
      recorder.onPutAsync = () async {
        pending.add(context.getPendingCount());
        if (recorder.goals.length == 2) {
          context.track('nested', null);
          await (close ? context.close() : context.publish());
        }
      };
      await context.publish().timeout(const Duration(seconds: 2));
      if (close) await context.close().timeout(const Duration(seconds: 2));
      expect(recorder.goals, [
        ['first', 'second'],
        ['first'],
        ['nested'],
        ['second']
      ]);
      expect(pending, [0, 1, 1, 0]);
      expect(log.published, [1, 1, 0]);
      expect(context.getPendingCount(), 0);
      expect(context.isClosed(), close);
    });
  }

  test('an external publish waits for a later request', () async {
    final recorder = _Recorder()..statuses.add(413);
    final context = await _context(recorder);
    final started = Completer<void>();
    final release = Completer<void>();
    recorder.onPutAsync = () async {
      if (recorder.goals.length == 2) {
        started.complete();
        await release.future;
      }
    };
    context.track('first', null);
    context.track('second', null);
    final publishing = context.publish();
    await started.future.timeout(const Duration(seconds: 2));
    context.track('external', null);
    final external = context.publish();
    await Future<void>.delayed(Duration.zero);
    expect(recorder.goals, hasLength(2));
    expect(context.getPendingCount(), 2);
    release.complete();
    await Future.wait([publishing, external])
        .timeout(const Duration(seconds: 2));
    expect(recorder.goals.skip(2), [
      ['second'],
      ['external']
    ]);
    expect(context.getPendingCount(), 0);
  });

  test('redacting publish notifications leaves later requests intact',
      () async {
    final recorder = _Recorder()..statuses.addAll([201, 204]);
    final log = _RedactingLog();
    final context = await _context(recorder, logger: log);
    context.setAttribute('profile', {
      'tags': ['original']
    });
    for (int i = 0; i < 4501; i++) {
      context.track('g$i', null);
    }
    await context.publish();
    expect(log.edits, 2);
    expect(recorder.goals.map((batch) => batch.length), [4500, 1]);
    expect(recorder.units, [originalUnits, originalUnits]);
    expect(recorder.attributes.last, recorder.attributes.first);
    expect(context.getAttribute('profile')['tags'], ['original']);
    expect(context.getPendingCount(), 0);
  });

  test('unit fanout, partial failure and concurrent tracking', () async {
    final recorder = _Recorder()..statuses.addAll([200, 401]);
    final log = _PendingLog();
    final context = await _context(recorder, logger: log);
    for (int i = 0; i < 4501; i++) {
      context.track('g$i', null);
    }
    final pending = <int>[];
    recorder.onPut = () {
      pending.add(context.getPendingCount());
      if (pending.length == 1) context.track('later', null);
    };
    await expectLater(context.publish(), throwsException);
    expect(pending, [1, 1]);
    expect(log.published, [2]);
    expect(log.errors, [2]);
    expect(recorder.goals.first.length, 4500);
    expect(context.getPendingCount(), 2);
    await context.publish();
    expect(recorder.goals.last, ['g4500', 'later']);
    expect(pending.last, 0);
    expect(log.published, [2, 0]);
    expect(context.getPendingCount(), 0);
  });

  test('splits a 413 and keeps only the rejected goal', () async {
    final recorder = _Recorder()..statuses.addAll([413, 413]);
    final log = _PendingLog();
    final context = await _context(recorder, logger: log);
    final pending = <int>[];
    recorder.onPut = () => pending.add(context.getPendingCount());
    context.track('bad', null);
    context.track('ok', null);
    await expectLater(context.publish(), throwsException);
    expect(pending, [0, 1, 1]);
    expect(log.published, [1]);
    expect(log.errors, [1]);
    expect(context.getPendingCount(), 1);
    await context.close();
    expect(pending.last, 0);
    expect(log.published, [1, 0]);
    expect(recorder.goals, [
      ['bad', 'ok'],
      ['bad'],
      ['ok'],
      ['bad']
    ]);
  });

  test('bounds consecutive single event rejections', () async {
    final recorder = _Recorder()..statuses.addAll(List.filled(10, 413));
    final context = await _context(recorder);
    for (int i = 0; i < 8; i++) {
      context.track('same', null);
    }
    await expectLater(context.publish(), throwsException);
    expect(recorder.goals.map((batch) => batch.length), [8, 4, 2, 1, 1]);
    expect(context.getPendingCount(), 8);
    recorder.statuses.clear();
    await context.publish();
    expect(recorder.goals.skip(5).expand((batch) => batch).length, 8);
  });

  test('delivers untried and new goals despite a rejected pair', () async {
    final recorder = _Recorder();
    final context = await _context(recorder);
    recorder.onPut = () {
      if (recorder.goals.last.contains('bad')) recorder.statuses.add(413);
    };
    for (final name in ['bad', 'bad', 'ok']) {
      context.track(name, null);
    }
    await expectLater(context.publish(), throwsException);
    context.track('later', null);
    await expectLater(context.publish(), throwsException);
    expect(recorder.goals.where((g) => !g.contains('bad')), [
      ['ok', 'later']
    ]);
    expect(context.getPendingCount(), 2);
  });

  test('delivers fresh goals even after an interrupted retry', () async {
    final recorder = _Recorder();
    final context = await _context(recorder);
    recorder.onPut = () {
      if (recorder.goals.last.contains('bad')) recorder.statuses.add(413);
    };
    for (int i = 0; i < 4; i++) {
      context.track('bad', null);
      context.track('ok', null);
    }
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 4);
    await expectLater(context.publish(), throwsException);
    context.track('fresh', null);
    final index = recorder.goals.length;
    await expectLater(context.publish(), throwsException);
    expect(
        recorder.goals.skip(index).expand((g) => g).where((g) => g == 'fresh'),
        ['fresh']);
    expect(context.getPendingCount(), 4);
  });

  for (final exposures in [true, false]) {
    test(
        'retrieves a deferred goal behind two rejected ${exposures ? 'exposures' : 'goals'}',
        () async {
      final recorder = _Recorder();
      final context = await _context(recorder);
      for (final name in ['bad1', 'bad2']) {
        if (exposures) {
          context.setOverride(name, 1);
          context.getTreatment(name);
        } else {
          context.track(name, null);
        }
      }
      context.track('recover', null);
      recorder.onPut = () => recorder.statuses.add(413);
      for (int i = 0; i < 2; i++) {
        await expectLater(context.publish(), throwsException);
        expect(context.getPendingCount(), 3);
      }
      final accepted = <String>[];
      recorder.onPut = () {
        if (recorder.exposures.last.isNotEmpty ||
            recorder.goals.last.any((g) => g.startsWith('bad'))) {
          recorder.statuses.add(413);
        } else {
          accepted.addAll(recorder.goals.last);
        }
      };
      for (int i = 0; i < 2; i++) {
        await expectLater(context.publish(), throwsException);
      }
      expect(accepted, ['recover']);
      expect(context.getPendingCount(), 2);
    });
  }

  test('retries a recovered goal despite new rejections on every publish',
      () async {
    final recorder = _Recorder()..statuses.add(413);
    final context = await _context(recorder);
    context.track('recover', null);
    await expectLater(context.publish(), throwsException);
    final accepted = <String>[];
    recorder.onPut = () {
      if (recorder.goals.last.contains('bad')) {
        recorder.statuses.add(413);
      } else {
        accepted.addAll(recorder.goals.last);
      }
    };
    for (int i = 0; i < 3; i++) {
      for (final name in ['fresh', 'bad', 'bad']) {
        context.track(name, null);
      }
      await expectLater(context.publish(), throwsException);
    }
    expect(accepted, ['recover', 'fresh', 'fresh', 'fresh']);
    expect(context.getPendingCount(), 6);
  });

  for (final count in [1, 2]) {
    test('delivers goals while $count rejected exposures keep arriving',
        () async {
      final recorder = _Recorder();
      final context = await _context(recorder);
      final accepted = <String>[];
      recorder.onPut = () {
        if (recorder.exposures.last.isNotEmpty) {
          recorder.statuses.add(413);
        } else {
          accepted.addAll(recorder.goals.last);
        }
      };
      for (int round = 0; round < 6; round++) {
        for (int i = 0; i < count; i++) {
          final name = 'bad-$round-$i';
          context.setOverride(name, 1);
          context.getTreatment(name);
        }
        context.track('goal-$round', null);
        await expectLater(context.publish(), throwsException);
        if (round.isOdd) {
          expect(accepted, [for (int i = 0; i <= round; i++) 'goal-$i']);
          expect(context.getPendingCount(), count * (round + 1));
        }
      }
    });
  }

  test('retains exposures while rejected goals keep arriving', () async {
    final recorder = _Recorder();
    final context = await _context(recorder);
    final accepted = <String>[];
    recorder.onPut = () {
      if (recorder.goals.last.isNotEmpty) {
        recorder.statuses.add(413);
      } else {
        accepted.addAll(recorder.exposures.last);
      }
    };
    for (int round = 0; round < 7; round++) {
      final name = 'visible-$round';
      context.setOverride(name, 1);
      context.getTreatment(name);
      context.track('bad1', null);
      context.track('bad2', null);
      await expectLater(context.publish(), throwsException);
      expect(context.getPendingCount() + accepted.length, 3 * (round + 1));
      if (round.isEven) {
        expect(accepted, [for (int i = 0; i <= round; i++) 'visible-$i']);
      }
    }
  });

  test('sends held exposures after the last retry recovers', () async {
    final recorder = _Recorder()..statuses.add(413);
    final context = await _context(recorder);
    context.track('retry', null);
    await expectLater(context.publish(), throwsException);
    context.setOverride('visible', 1);
    context.getTreatment('visible');
    context.track('fresh', null);
    await context.publish();
    expect(context.getPendingCount(), 0);
    expect(recorder.goals.skip(1).expand((g) => g), ['retry', 'fresh']);
    expect(recorder.exposures.expand((e) => e), ['visible']);
  });

  test('nested publishes do not reset the waiting exposure turn', () async {
    final recorder = _Recorder()..statuses.add(413);
    final context = await _context(recorder);
    context.track('bad', null);
    await expectLater(context.publish(), throwsException);
    context.setOverride('visible', 1);
    context.getTreatment('visible');
    final accepted = <String>[];
    for (int round = 0; round < 2; round++) {
      context.track('bad', null);
      var overlap = true;
      recorder.onPut = () {
        final goals = recorder.goals.last;
        final exposures = recorder.exposures.last;
        if (overlap) {
          overlap = false;
          context.track('concurrent', null);
          context.publish();
        }
        if (goals.contains('bad')) {
          recorder.statuses.add(413);
        } else {
          accepted.addAll([...goals, ...exposures]);
        }
      };
      await expectLater(context.publish(), throwsException);
    }
    expect(accepted, ['concurrent', 'concurrent', 'visible']);
    expect(context.getPendingCount(), 3);
  });

  test('interruption does not use up the waiting goal turn', () async {
    final recorder = _Recorder()..statuses.addAll([413, 401]);
    final context = await _context(recorder);
    context.track('bad', null);
    await expectLater(context.publish(), throwsException);
    context.setOverride('bad-exposure', 1);
    context.getTreatment('bad-exposure');
    context.track('visible', null);
    await expectLater(context.publish(), throwsException);
    final accepted = <String>[];
    recorder.onPut = () {
      if (recorder.exposures.last.isNotEmpty ||
          recorder.goals.last.contains('bad')) {
        recorder.statuses.add(413);
      } else {
        accepted.addAll(recorder.goals.last);
      }
    };
    await expectLater(context.publish(), throwsException);
    expect(accepted, ['visible']);
    expect(context.getPendingCount(), 2);
  });

  for (final initial in [63, 64]) {
    test('batch-only 413s let waiting goals pass $initial exposures', () async {
      final recorder = _Recorder();
      final context = await _context(recorder);
      final replenish = initial == 63 ? 27 : 26;
      final tracked = <String>[];
      final delivered = <String>[];
      final requests = <List<String>>[];
      var draining = false;
      recorder.onPut = () {
        final names = [...recorder.exposures.last, ...recorder.goals.last];
        requests.add(names);
        if (draining || names.length == 1) {
          delivered.addAll(names);
        } else {
          recorder.statuses.add(413);
        }
      };
      for (int round = 0; round < 6; round++) {
        for (int i = 0; i < (round == 0 ? initial : replenish); i++) {
          final name = 'e-$round-$i';
          context.setOverride(name, 1);
          context.getTreatment(name);
          tracked.add(name);
        }
        final newGoals = [1, 0, 0, 64, 27, 27][round];
        for (int i = 0; i < newGoals; i++) {
          final name = 'g-$round-$i';
          context.track(name, null);
          tracked.add(name);
        }
        requests.clear();
        final before = delivered.length;
        await expectLater(context.publish(), throwsException);
        expect(requests.skipWhile((batch) => batch.length == 1).length, 33);
        if (round == 0) {
          expect(requests.first, tracked);
          expect(delivered, tracked.take(replenish));
        } else if (round == 1) {
          expect(delivered[before], 'g-0-0');
        } else if (round == 4) {
          expect(delivered[before], 'g-3-0');
        } else if (round == 5) {
          expect(delivered[before], startsWith('e-'));
        }
        expect(delivered.toSet().length, delivered.length);
        expect(context.getPendingCount(), tracked.length - delivered.length);
      }
      draining = true;
      await context.publish();
      expect(delivered, unorderedEquals(tracked));
      expect(context.getPendingCount(), 0);
      requests.clear();
      context.setOverride('new', 1);
      context.getTreatment('new');
      context.track('goal', null);
      await context.publish();
      expect(requests, [
        ['new', 'goal']
      ]);
    });
  }

  test('bounds recovery attempts even with interleaved successes', () async {
    final recorder = _Recorder();
    final context = await _context(recorder);
    recorder.onPut = () {
      if (recorder.goals.last.contains('bad')) recorder.statuses.add(413);
    };
    for (int i = 0; i < 1000; i++) {
      context.track(i.isEven ? 'bad' : 'ok', null);
    }
    await expectLater(context.publish(), throwsException);
    final accepted =
        recorder.goals.where((g) => !g.contains('bad')).expand((g) => g);
    expect(accepted, isNotEmpty);
    expect(recorder.goals.length, lessThanOrEqualTo(33));
    expect(context.getPendingCount() + accepted.length, 1000);
  });

  test('counts shared attributes against the 9 MiB target', () async {
    final recorder = _Recorder();
    final context = await _context(recorder);
    context.setAttribute('text', 'x' * (9 * mib));
    context.track('a', null);
    context.track('b', null);
    await context.publish();
    expect(recorder.goals, [
      ['a'],
      ['b']
    ]);
  });

  test('retains the unconfirmed copy of two identical goals', () async {
    final recorder = _Recorder()..statuses.addAll([413, 200, 401]);
    final context = await _context(recorder, logger: _SameTime());
    context.track('same', null);
    context.track('same', null);
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 1);
    await context.publish();
    expect(recorder.goals.last, ['same']);
    expect(context.getPendingCount(), 0);
  });

  test('keeps accepted exposures out of a retry after a goal fails', () async {
    final recorder = _Recorder()..statuses.addAll([413, 200, 401]);
    final context = await _context(recorder);
    context.setOverride('example', 1);
    context.getTreatment('example');
    context.track('retry', null);
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 1);
    await context.publish();
    expect(recorder.exposures, [
      ['example'],
      ['example'],
      [],
      []
    ]);
    expect(recorder.goals.last, ['retry']);
  });

  test('continues past an accepted earlier switchback group', () async {
    final recorder = _Recorder()..statuses.addAll([200, 401]);
    final experiment = sb.sb(2, sb.hour)..switchbackStartAt = 0;
    final context = await _context(recorder, data: sb.dataOf([experiment]));
    context.setUnit(sb.unitType, sb.uid);
    context.setAttribute(sb.clusterPath, sb.clusterKey);
    context.getTreatment('exp_sb');
    context.setUnit('extra', 'abc');
    context.track('after', null);
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 1);
    await context.publish();
    expect(recorder.units.map((units) => units.length), [3, 4, 4]);
    expect(recorder.exposures, [
      ['exp_sb'],
      [],
      []
    ]);
    expect(recorder.goals.last, ['after']);
  });

  test('allows one large goal past a locally oversized one', () async {
    final recorder = _Recorder();
    final log = _PendingLog();
    final context = await _context(recorder, logger: log);
    final pending = <int>[];
    recorder.onPut = () => pending.add(context.getPendingCount());
    context.track('huge', {'text': 'x' * (10 * mib)});
    context.track('large', {'text': 'x' * (9 * mib)});
    await expectLater(context.publish(), throwsException);
    expect(recorder.sizes.single, inInclusiveRange(9 * mib, 10 * mib));
    expect(recorder.goals.single, ['large']);
    expect(pending, [1]);
    expect(log.published, [1]);
    expect(log.errors, [1]);
    expect(context.getPendingCount(), 1);
  });

  test('retries rejected switchback exposures with their original units',
      () async {
    final recorder = _Recorder()..statuses.add(413);
    final experiment = sb.sb(2, sb.hour)..switchbackStartAt = 0;
    final log = _PendingLog();
    final context =
        await _context(recorder, data: sb.dataOf([experiment]), logger: log);
    final pending = <int>[];
    recorder.onPut = () => pending.add(context.getPendingCount());
    context.setUnit(sb.unitType, sb.uid);
    context.setAttribute(sb.clusterPath, sb.clusterKey);
    context.getTreatment('exp_sb');
    context.setUnit('extra', 'abc');
    context.track('after', null);
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 1);
    await context.publish();
    expect(recorder.units.first, [
      ...originalUnits,
      {'type': sb.unitType, 'uid': sb.uidHash}
    ]);
    expect(recorder.units[1], hasLength(4));
    expect(recorder.units[1].last['type'], 'extra');
    expect(recorder.units.last, recorder.units.first);
    expect(pending, [1, 1, 0]);
    expect(log.published, [1, 0]);
    expect(log.errors, [1]);
    expect(context.getPendingCount(), 0);
    expect(recorder.goals, [
      [],
      ['after'],
      []
    ]);
    expect(recorder.exposures, [
      ['exp_sb'],
      [],
      ['exp_sb']
    ]);
  });

  test('keeps the custom serializer contract', () async {
    final recorder = _Recorder()..statuses.add(413);
    final context = await _context(recorder, serializer: _CustomSerializer());
    context.track('a', null);
    context.track('b', null);
    await expectLater(context.publish(), throwsException);
    expect(recorder.goals.single, ['a', 'b']);
    expect(context.getPendingCount(), 2);
    recorder.statuses.add(204);
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 2);
    await context.publish();
    expect(context.getPendingCount(), 0);
  });
}
