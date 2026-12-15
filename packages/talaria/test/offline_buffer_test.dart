import 'dart:convert';

import 'package:talaria/src/transport/event_queue.dart';
import 'package:talaria/src/transport/ingest_backoff.dart';
import 'package:talaria/src/transport/offline_store.dart';
import 'package:talaria/talaria.dart';
import 'package:test/test.dart';

class _Transport extends Transport {
  _Transport({this.offline = false, this.status});

  bool offline;
  int? status;
  final sent = <Event>[];

  @override
  Future<void> sendBatch(List<Event> events) async {
    if (offline) throw TransportException('SocketException: offline');
    if (status != null) {
      throw TransportException('HTTP $status', statusCode: status);
    }
    sent.addAll(events);
  }
}

Event _event(String message) =>
    Event(message: message, level: SeverityLevel.error);

void main() {
  final now = DateTime.utc(2026, 12, 15, 2);
  DateTime clock() => now;

  test('an offline send is stored and sent after a restart', () async {
    final storage = MemoryTalariaStorage();
    final offline = _Transport(offline: true);
    final first = EventQueue(
      transport: offline,
      backoff: IngestBackoff(clock: clock),
      offline: OfflineEventStore(storage, clock: clock),
      clock: clock,
    );
    first.enqueue(_event('crash while offline'));
    await first.flush();
    await Future<void>.delayed(Duration.zero);
    expect(storage.read(OfflineEventStore.storageKey), isNotNull);

    // Captured while the backoff is paused: persisted on the next flush.
    first.enqueue(_event('second while offline'));
    await first.flush();
    await Future<void>.delayed(Duration.zero);
    expect(first.count, 0);

    final online = _Transport();
    final second = EventQueue(
      transport: online,
      backoff: IngestBackoff(clock: clock),
      offline: OfflineEventStore(storage, clock: clock),
      clock: clock,
    );
    await second.flush();
    expect(online.sent.map((e) => e.message),
        ['crash while offline', 'second while offline']);
    expect(storage.read(OfflineEventStore.storageKey), isNull);
  });

  test('an HTTP error is not stored', () async {
    final storage = MemoryTalariaStorage();
    final queue = EventQueue(
      transport: _Transport(status: 400),
      backoff: IngestBackoff(clock: clock),
      offline: OfflineEventStore(storage, clock: clock),
      clock: clock,
    );
    queue.enqueue(_event('bad request'));
    await queue.flush();
    await Future<void>.delayed(Duration.zero);
    expect(storage.read(OfflineEventStore.storageKey), isNull);
  });

  test('the store keeps the newest maxEvents and drops stale entries',
      () async {
    final storage = MemoryTalariaStorage();
    final store = OfflineEventStore(storage, maxEvents: 2, clock: clock);
    await store.save([_event('a'), _event('b'), _event('c')]);
    expect((await store.take()).map((e) => e.message), ['b', 'c']);

    await storage.write(
      OfflineEventStore.storageKey,
      jsonEncode([
        {
          'savedAt': now.subtract(const Duration(hours: 25)).toIso8601String(),
          'event': _event('old').toWire(),
        },
      ]),
    );
    expect(await store.take(), isEmpty);
  });

  test('scrubFields extends the default scrubber', () {
    TalariaClient(TalariaOptions(apiKey: '', scrubFields: ['customerRef']),
        warnIfDisabled: false);
    try {
      expect(Scrubber.isSensitiveKey('customer_ref'), isTrue);
      expect(Scrubber.isSensitiveKey('password'), isTrue);
      expect(Scrubber.isSensitiveKey('plan'), isFalse);
    } finally {
      Scrubber.setExtraFields(const []);
    }
  });
}
