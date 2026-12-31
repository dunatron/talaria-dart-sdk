import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:talaria/src/event.dart';
import 'package:talaria/src/severity.dart';
import 'package:talaria/src/transport/discards.dart';
import 'package:talaria/src/transport/event_queue.dart';
import 'package:talaria/src/transport/http_transport.dart';
import 'package:talaria/src/transport/ingest_backoff.dart';
import 'package:talaria/src/transport/partial_failure.dart';
import 'package:test/test.dart';

const full = 'Ingest queue is full';

Map<String, Object?> partial(List<Map<String, Object?>> failures, int size) => {
      'acceptedCount': size - failures.length,
      'failedCount': failures.length,
      'events': <Object?>[],
      'failures': failures,
    };

Event ev(String m) => Event(message: m, level: SeverityLevel.error);

void main() {
  test('classifies server reasons', () {
    for (final m in [
      full,
      'Ingest is overloaded',
      'Ingest rate limit exceeded (100/min)',
      'RateLimitExceeded: Ingest queue is full',
      'ServiceUnavailable: Ingest storage write failed',
      'Ingest spill is full',
    ]) {
      expect(isTemporaryRefusal(m), isTrue, reason: m);
    }
    for (final m in [
      'message is required',
      'Data transfer quota exceeded for free plan',
      'New ingest is paused at the stored-bytes limit; nothing is deleted',
      'QuotaExceeded: x',
      'unknown',
      '',
    ]) {
      expect(isTemporaryRefusal(m), isFalse, reason: m);
    }
  });

  test('malformed details mean no retry', () {
    expect(temporaryRefusedIndexes(null, 3), isNull);
    expect(temporaryRefusedIndexes({'failedCount': 1}, 3), isNull);
    expect(
      temporaryRefusedIndexes({
        'failedCount': 2,
        'failures': [
          {'index': 1, 'message': full}
        ]
      }, 3),
      isNull,
    );
    expect(
      temporaryRefusedIndexes({
        'failedCount': 1,
        'failures': [
          {'index': 9, 'message': full}
        ]
      }, 3),
      isNull,
    );
    expect(
      temporaryRefusedIndexes({
        'failedCount': 1,
        'failures': [
          {'index': '1', 'message': full}
        ]
      }, 3),
      isNull,
    );
    expect(
      temporaryRefusedIndexes(
        partial([
          {'index': 2, 'message': full}
        ], 3),
        3,
      ),
      [2],
    );
  });

  group('EventQueue partial 200', () {
    late List<List<Map<String, Object?>>> sent;
    late DateTime now;

    HttpTransport transport(List<Object?> responses) {
      var n = 0;
      return HttpTransport(
        url: 'http://ingest.test',
        apiKey: 'k',
        httpClient: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          sent.add((body['events'] as List).cast<Map<String, Object?>>());
          final r = responses[n < responses.length ? n : responses.length - 1];
          n++;
          if (r is int) return http.Response('{}', r);
          return http.Response(jsonEncode(r ?? {}), 200,
              headers: {'content-type': 'application/json'});
        }),
      );
    }

    EventQueue queue(HttpTransport t, {List<String>? discards}) => EventQueue(
          transport: t,
          backoff: IngestBackoff(clock: () => now),
          clock: () => now,
          onDiscard: (c, r) => discards?.add('$c:$r'),
        );

    setUp(() {
      sent = [];
      now = DateTime.utc(2026, 12, 31);
    });

    Future<void> enqueue20(EventQueue q) async {
      for (var i = 0; i < 20; i++) {
        q.enqueue(ev('e$i'));
      }
    }

    test('retries only refused items after backoff, with the same eventId',
        () async {
      final failures = [
        for (var i = 6; i < 20; i++) {'index': i, 'message': full}
      ];
      final q = queue(transport([partial(failures, 20), partial([], 0)]));
      await enqueue20(q);
      await q.flush();
      expect(sent.length, 1);
      await q.flush();
      expect(sent.length, 1, reason: 'still in backoff');
      now = now.add(const Duration(seconds: 5));
      await q.flush();
      expect(sent.length, 2);
      expect(sent[1].map((e) => e['message']).toList(),
          [for (var i = 6; i < 20; i++) 'e$i']);
      expect(sent[1].map((e) => e['eventId']).toList(),
          sent[0].skip(6).map((e) => e['eventId']).toList());
      expect(sent[0].map((e) => e['eventId']).toSet().length, 20);
      now = now.add(const Duration(minutes: 10));
      await q.flush();
      expect(sent.length, 2);
    });

    test('mixed temporary and permanent retries only temporary', () async {
      final q = queue(transport([
        partial([
          {'index': 1, 'message': 'message is required'},
          {'index': 2, 'message': full},
          {'index': 3, 'message': 'Data transfer quota exceeded for free plan'},
          {'index': 4, 'message': 'RateLimitExceeded: Ingest queue is full'},
        ], 20),
        partial([], 0),
      ]));
      await enqueue20(q);
      await q.flush();
      now = now.add(const Duration(seconds: 5));
      await q.flush();
      expect(sent[1].map((e) => e['message']).toList(), ['e2', 'e4']);
    });

    test('repeated refusal stops after maxPartialRetries', () async {
      final discards = <String>[];
      final q = queue(
        transport([
          partial([
            {'index': 0, 'message': full}
          ], 20)
        ]),
        discards: discards,
      );
      await enqueue20(q);
      await q.flush();
      for (var i = 0; i < 12; i++) {
        now = now.add(const Duration(minutes: 10));
        await q.flush();
      }
      expect(sent.length, 1 + maxPartialRetries);
      expect(discards, contains('1:${DiscardReason.rateLimited}'));
    });

    test('malformed response keeps today\'s behaviour', () async {
      final q = queue(transport([
        {'failedCount': 3, 'failures': 'nope'}
      ]));
      await enqueue20(q);
      await q.flush();
      now = now.add(const Duration(minutes: 10));
      await q.flush();
      expect(sent.length, 1);
    });

    test('close makes one attempt at retries still waiting on backoff', () async {
      final discards = <String>[];
      final q = queue(
        transport([
          partial([
            {'index': 0, 'message': full}
          ], 20),
          partial([], 0),
        ]),
        discards: discards,
      );
      await enqueue20(q);
      await q.flush();
      await q.close();
      expect(sent.length, 2);
      expect(sent[1].map((e) => e['message']).toList(), ['e0']);
      expect(sent[1].single['eventId'], sent[0][0]['eventId']);
      expect(discards, isEmpty);
    });

    test('close drops retries the final attempt could not store', () async {
      final discards = <String>[];
      final refusal = partial([
        {'index': 0, 'message': full}
      ], 20);
      final q = queue(
        transport([refusal, partial([{'index': 0, 'message': full}], 1)]),
        discards: discards,
      );
      await enqueue20(q);
      await q.flush();
      await q.close();
      expect(sent.length, 2);
      expect(discards, contains('1:${DiscardReason.rateLimited}'));
    });

    test('explicit flush makes one attempt at waiting retries', () async {
      final q = queue(transport([
        partial([
          {'index': 0, 'message': full}
        ], 20),
        partial([], 0),
      ]));
      await enqueue20(q);
      await q.flush();
      expect(sent.length, 1);
      await q.flush(finalAttempt: true);
      expect(sent.length, 2);
      expect(sent[1].map((e) => e['message']).toList(), ['e0']);
    });

    test('the same Event object enqueued twice gets two eventIds', () async {
      final q = queue(transport([partial([], 0)]));
      final same = ev('same');
      q.enqueue(same);
      q.enqueue(same);
      await q.flush();
      expect(sent.single.length, 2);
      expect(sent.single[0]['eventId'], isNotNull);
      expect(sent.single[0]['eventId'], isNot(sent.single[1]['eventId']));
    });

    test('a partial refusal does not pause newer events', () async {
      final q = queue(transport([
        partial([
          {'index': 0, 'message': full}
        ], 20),
        partial([], 0),
      ]));
      await enqueue20(q);
      await q.flush();
      expect(sent.length, 1);
      q.enqueue(ev('later'));
      await q.flush();
      expect(sent.length, 2);
      expect(sent[1].map((e) => e['message']).toList(), ['later']);
    });

    test('429 on a retry keeps the refused items only', () async {
      final failures = [
        for (var i = 6; i < 20; i++) {'index': i, 'message': full}
      ];
      final q = queue(transport([partial(failures, 20), 429, partial([], 0)]));
      await enqueue20(q);
      await q.flush();
      now = now.add(const Duration(seconds: 5));
      await q.flush();
      expect(sent.length, 2);
      now = now.add(const Duration(minutes: 10));
      await q.flush();
      expect(sent.length, 3);
      expect(sent[2].map((e) => e['message']).toList(),
          [for (var i = 6; i < 20; i++) 'e$i']);
    });
  });
}
