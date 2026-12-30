import 'dart:convert';

import 'package:absmartly_dart/absmartly_dart.dart';
import 'package:test/test.dart';

import 'support/test_response.dart';
import 'switchback_test_support.dart' as sb;

class _Recorder implements HTTPClient {
  final statuses = <int>[];
  final sizes = <int>[];
  final goals = <List<String>>[];
  final units = <int>[];
  final exposures = <List<String>>[];
  void Function()? onPut;

  @override
  Future<Response> put(String url, Map<String, String>? query,
      Map<String, String>? headers, List<int>? body) async {
    sizes.add(body!.length);
    final data = jsonDecode(utf8.decode(body));
    units.add((data['units'] as List).length);
    exposures
        .add([for (final item in data['exposures']) item['name'] as String]);
    goals.add([for (final goal in data['goals']) goal['name'] as String]);
    onPut?.call();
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
    {ContextEventSerializer? serializer, ContextData? data}) async {
  final client = Client.create(
      ClientConfig.create(
          endpoint: 'https://localhost/v1',
          apiKey: 'test',
          application: 'website',
          environment: 'test',
          contextEventSerializer: serializer),
      httpClient: recorder);
  final sdk = ABSmartly(ABSmartlyConfig.create(client: client));
  final context = sdk.createContextWith(
      ContextConfig.create()
        ..setUnit('user_id', '123')
        ..setUnit('session_id', '456')
        ..setPublishDelay(-1),
      data ?? ContextData());
  await context.waitUntilReady();
  return context;
}

class _CustomSerializer extends DefaultContextEventSerializer {}

void main() {
  const mib = 1024 * 1024;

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

  test('unit fanout, partial failure and concurrent tracking', () async {
    final recorder = _Recorder()..statuses.addAll([200, 401]);
    final context = await _context(recorder);
    for (int i = 0; i < 4501; i++) {
      context.track('g$i', null);
    }
    recorder.onPut = () {
      recorder.onPut = null;
      context.track('later', null);
    };
    await expectLater(context.publish(), throwsException);
    expect(recorder.goals.first.length, 4500);
    expect(context.getPendingCount(), 2);
    await context.publish();
    expect(recorder.goals.last, ['g4500', 'later']);
    expect(context.getPendingCount(), 0);
  });

  test('splits a 413 and keeps only the rejected goal', () async {
    final recorder = _Recorder()..statuses.addAll([413, 413]);
    final context = await _context(recorder);
    context.track('bad', null);
    context.track('ok', null);
    await expectLater(context.publish(), throwsException);
    expect(context.getPendingCount(), 1);
    await context.close();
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
    expect(recorder.goals.last.length, 8);
  });

  test('allows one large goal past a locally oversized one', () async {
    final recorder = _Recorder();
    final context = await _context(recorder);
    context.track('huge', {'text': 'x' * (10 * mib)});
    context.track('large', {'text': 'x' * (9 * mib)});
    await expectLater(context.publish(), throwsException);
    expect(recorder.sizes.single, inInclusiveRange(9 * mib, 10 * mib));
    expect(recorder.goals.single, ['large']);
    expect(context.getPendingCount(), 1);
  });

  test('retries rejected switchback exposures with their original units',
      () async {
    final recorder = _Recorder()..statuses.add(413);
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
    expect(recorder.units, [3, 4, 3]);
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
  });
}
