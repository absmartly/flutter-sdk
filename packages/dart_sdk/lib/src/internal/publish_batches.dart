import 'dart:convert';
import 'dart:math';

import '../http_client.dart';
import '../json/publish_event.dart';

typedef PublishSender = Future<Response> Function(List<int> body);

class PublishBatches {
  static const _targetBytes = 9 * 1024 * 1024;
  static const _maxBytes = 10 * 1024 * 1024;

  final confirmed = Set<Object>.identity();
  final rejected = Set<Object>.identity();
  int? _remainingAttempts;
  int _consecutiveRejections = 0;
  Exception? failure;

  Future<void> send(
      PublishEvent event,
      Future<Response> Function(List<int> body, int pending) sender,
      void Function(PublishEvent)? accepted) async {
    final split = event.exposures.length;
    final total = split + event.goals.length;
    final maxEvents = max(1, 9000 ~/ max(1, event.units.length));
    int limit = maxEvents;

    PublishEvent batch(int start, int end) => PublishEvent(
        hashed: event.hashed,
        units: List.of(event.units),
        publishedAt: event.publishedAt,
        exposures: event.exposures.sublist(min(start, split), min(end, split)),
        goals: event.goals.sublist(max(0, start - split), max(0, end - split)),
        attributes: List.of(event.attributes));

    final encoder = JsonUtf8Encoder();
    final envelope =
        total > 1 ? encoder.convert(batch(0, 0).toMap()).length : 0;
    if (envelope >= _maxBytes) {
      throw Exception('Publish metadata exceeds 10 MiB');
    }

    int start = 0;
    while (start < total) {
      int end = start;
      int bytes = envelope;
      while (end < total && end - start < limit) {
        if (total > 1) {
          final item = end < split
              ? event.exposures[end].toMap()
              : event.goals[end - split].toMap();
          bytes += encoder.convert(item).length;
          if (end != start && end != split) bytes++;
          if (bytes > _targetBytes && end != start) break;
        }
        end++;
      }
      final part = batch(start, end);
      final body = encoder.convert(part.toMap());
      final single = end == start + 1;
      final local = body.length > (single ? _maxBytes : _targetBytes);
      if (!local) {
        final remaining = _remainingAttempts;
        if (remaining != null) {
          if (remaining == 0) throw Exception('HTTP 413');
          _remainingAttempts = remaining - 1;
        }
        final notification = accepted == null
            ? null
            : PublishEvent.fromMap(utf8.decoder.fuse(json.decoder).convert(body)
                as Map<String, dynamic>);
        final response = await sender(body, total - end + rejected.length);
        final status = response.getStatusCode() ?? 0;
        if (status >= 200 && status < 300) {
          confirmed.addAll(part.exposures);
          confirmed.addAll(part.goals);
          if (_consecutiveRejections > 0) limit = maxEvents;
          _consecutiveRejections = 0;
          start = end;
          accepted?.call(notification!);
          continue;
        }
        if (status != 413) throw Exception(response.getStatusMessage() ?? '');
        _remainingAttempts ??= 32;
      }
      if (!single) {
        limit = (end - start + 1) ~/ 2;
        continue;
      }
      failure =
          Exception(local ? 'Publish payload exceeds 10 MiB' : 'HTTP 413');
      rejected.addAll(part.exposures);
      rejected.addAll(part.goals);
      start = end;
      if (!local && ++_consecutiveRejections >= 2) throw failure!;
    }
  }
}
