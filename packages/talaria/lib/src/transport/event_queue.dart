import 'dart:math' as math;

import '../event.dart';
import '../context/runtime_context.dart';
import 'offline_store.dart';
import 'discards.dart';
import 'ingest_backoff.dart';
import 'transport.dart';
import 'partial_failure.dart';

/// In-memory queue that drains via `/v1/events` on size or age thresholds.
class EventQueue {
  EventQueue({
    required Transport transport,
    this.maxBatchSize = 50,
    this.maxBufferSize = 200,
    this.flushIntervalMs = 2000,
    void Function(TransportException error)? onError,
    void Function(int count, String reason)? onDiscard,
    DateTime Function()? clock,
    IngestBackoff? backoff,
    OfflineEventStore? offline,
  })  : _transport = transport,
        _offline = offline,
        _offlinePending = offline != null,
        _backoff = backoff,
        _onError = onError,
        _onDiscard = onDiscard,
        _clock = clock ?? DateTime.now;

  final Transport _transport;
  final int maxBatchSize;
  final int maxBufferSize;
  final int flushIntervalMs;
  final void Function(TransportException error)? _onError;
  final void Function(int count, String reason)? _onDiscard;
  final DateTime Function() _clock;
  final IngestBackoff? _backoff;
  final OfflineEventStore? _offline;
  bool _offlinePending;

  final List<_QueuedEvent> _buffer = [];

  /// Items refused for a temporary reason inside a 200, waiting for their
  /// backoff. Kept apart from [_buffer] so newer events still go out.
  final List<_QueuedEvent> _retry = [];
  DateTime? _retryAt;
  int _partialRefusals = 0;
  final math.Random _random = math.Random();
  bool _draining = false;
  bool _closed = false;

  void enqueue(Event event) {
    if (_closed) {
      return;
    }
    final refused = _backoff?.refuseReason;
    if (refused != null) {
      _onDiscard?.call(1, refused);
      return;
    }
    if (_buffer.length >= maxBufferSize) {
      _onDiscard?.call(1, _backoff?.overflowReason ?? 'queue_overflow');
      return;
    }
    // One id per enqueue, not per object: the same Event object enqueued
    // twice is two events. Retries and the offline store keep this copy.
    final queued = event.eventId == null
        ? event.withEventId(RuntimeContext.newUuid())
        : event;
    _buffer.add(_QueuedEvent(event: queued, enqueuedAt: _clock()));
    if (_shouldFlush()) {
      // Fire-and-forget drain; callers can also await [flush].
      // ignore: discarded_futures
      flush();
    }
  }

  /// [finalAttempt]: an explicit flush or close. Items waiting out a
  /// partial-refusal backoff get one attempt now. A backoff pause (429,
  /// quota, network) is still respected.
  Future<void> flush({bool finalAttempt = false}) async {
    if (finalAttempt && _retry.isNotEmpty) {
      _retryAt = null;
    }
    if (_paused) {
      // Offline: persist what is waiting, so a crash or an app kill while
      // offline does not lose it.
      if (_offline != null &&
          _buffer.isNotEmpty &&
          _backoff?.pauseReason == DiscardReason.network) {
        _saveOffline(List.of(_buffer));
        _buffer.clear();
      }
      return;
    }
    _releaseDueRetries();
    if (_draining || (_buffer.isEmpty && _retry.isEmpty && !_offlinePending)) {
      return;
    }
    if (_buffer.isEmpty && _retry.isNotEmpty) {
      // Only retries are waiting and their backoff has not passed.
      return;
    }
    _draining = true;
    try {
      await _restoreOffline();
      while (_buffer.isNotEmpty && !_paused) {
        final take =
            _buffer.length < maxBatchSize ? _buffer.length : maxBatchSize;
        final slice = _buffer.sublist(0, take);
        _buffer.removeRange(0, take);
        final events = [for (final item in slice) item.event];
        try {
          final body = await sendBatchForResponse(_transport, events);
          _backoff?.onSuccess();
          _holdRefused(slice, body);
        } on TransportException catch (e) {
          _failed(slice, e);
          _onError?.call(e);
        } catch (e) {
          final error = TransportException('$e', cause: e);
          _failed(slice, error);
          _onError?.call(error);
        }
      }
    } finally {
      _draining = false;
    }
  }

  int get count => _buffer.length + _retry.length;

  void _releaseDueRetries() {
    final at = _retryAt;
    if (_retry.isEmpty || (at != null && _clock().isBefore(at))) return;
    _buffer.insertAll(0, _retry);
    _retry.clear();
    _retryAt = null;
  }

  /// Holds items the server refused for a temporary reason inside a 200.
  /// Permanent refusals and items past [maxPartialRetries] are dropped and
  /// counted. Accepted items are never resent.
  void _holdRefused(List<_QueuedEvent> slice, Object? body) {
    final indexes = temporaryRefusedIndexes(body, slice.length);
    if (indexes == null || indexes.isEmpty) {
      _partialRefusals = 0;
      return;
    }
    final held = <_QueuedEvent>[];
    var exhausted = 0;
    for (final index in indexes) {
      final item = slice[index];
      if (takePartialRetry(item.event)) {
        held.add(item);
      } else {
        exhausted++;
      }
    }
    if (exhausted > 0) {
      _onDiscard?.call(exhausted, DiscardReason.rateLimited);
    }
    if (held.isEmpty) return;
    _partialRefusals++;
    // Own backoff for the refused items only. The shared backoff is not
    // told: a partial 200 means the server is reachable, and pausing it
    // would hold back newer events and let the buffer overflow.
    final shift = (_partialRefusals - 1).clamp(0, 8);
    var waitMs = (Duration(seconds: 1).inMilliseconds << shift)
        .clamp(0, const Duration(minutes: 5).inMilliseconds)
        .toInt();
    waitMs += (_random.nextDouble() * 0.2 * waitMs).round();
    final wait = Duration(milliseconds: waitMs);
    _retry.addAll(held);
    final at = _clock().add(wait);
    if (_retryAt == null || at.isAfter(_retryAt!)) _retryAt = at;
    final overflow = _buffer.length + _retry.length - maxBufferSize;
    if (overflow > 0) {
      // Drop the newest waiting items, as the buffer cap does.
      final fromRetry = overflow < _retry.length ? overflow : _retry.length;
      _retry.removeRange(_retry.length - fromRetry, _retry.length);
      if (overflow > fromRetry) {
        _buffer.removeRange(
            _buffer.length - (overflow - fromRetry), _buffer.length);
      }
      _onDiscard?.call(overflow, DiscardReason.rateLimited);
    }
  }

  Future<void> close() async {
    await flush(finalAttempt: true);
    if (_retry.isNotEmpty) {
      // Retries still refused (or paused) after the final attempt.
      _onDiscard?.call(_retry.length, DiscardReason.rateLimited);
      _retry.clear();
    }
    if (_buffer.isNotEmpty &&
        _offline != null &&
        (_backoff?.closeReason ?? DiscardReason.network) ==
            DiscardReason.network) {
      _saveOffline(List.of(_buffer));
      _buffer.clear();
    }
    if (_buffer.isNotEmpty) {
      // Still paused: nothing more will be sent.
      _onDiscard?.call(_buffer.length, _backoff?.closeReason ?? 'network');
      _buffer.clear();
    }
    _closed = true;
  }

  bool get _paused => _backoff?.isPaused ?? false;

  /// Moves stored offline events to the front of the buffer, once per
  /// offline spell.
  Future<void> _restoreOffline() async {
    final offline = _offline;
    if (offline == null || !_offlinePending) return;
    _offlinePending = false;
    final stored = await offline.take();
    final room = maxBufferSize - _buffer.length;
    if (stored.isEmpty || room <= 0) return;
    final keep = stored.length <= room ? stored : stored.sublist(0, room);
    _buffer.insertAll(0, [
      for (final event in keep)
        _QueuedEvent(event: event, enqueuedAt: _clock()),
    ]);
  }

  /// A send that never reached the server (no HTTP status).
  bool _offlineFailure(TransportException error) =>
      _offline != null && error.statusCode == null;

  void _saveOffline(List<_QueuedEvent> items) {
    _offlinePending = true;
    // ignore: discarded_futures
    _offline!.save([for (final item in items) item.event]);
  }

  /// Rate-limited batches go back to the front, as far as the buffer allows;
  /// everything else is dropped with the backoff's reason.
  void _failed(List<_QueuedEvent> slice, TransportException error) {
    final outcome =
        _backoff?.onFailure(error) ?? const ExportFailure('network');
    if (!outcome.requeue) {
      if (_offlineFailure(error)) {
        _saveOffline(slice);
        return;
      }
      _onDiscard?.call(slice.length, outcome.reason);
      return;
    }
    final room = maxBufferSize - _buffer.length;
    final keep = room <= 0 ? 0 : (room < slice.length ? room : slice.length);
    _buffer.insertAll(0, slice.sublist(0, keep));
    if (keep < slice.length) {
      _onDiscard?.call(slice.length - keep, outcome.reason);
    }
  }

  bool _shouldFlush() {
    if (_buffer.length >= maxBatchSize) {
      return true;
    }
    if (flushIntervalMs <= 0 || _buffer.isEmpty) {
      return false;
    }
    final oldest = _buffer.first.enqueuedAt;
    final ageMs = _clock().difference(oldest).inMilliseconds;
    return ageMs >= flushIntervalMs;
  }
}

class _QueuedEvent {
  _QueuedEvent({required this.event, required this.enqueuedAt});

  final Event event;
  final DateTime enqueuedAt;
}
