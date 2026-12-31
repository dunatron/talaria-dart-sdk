import '../analytics/analytics_event.dart';
import 'ingest_backoff.dart';
import 'transport.dart';
import 'discards.dart';
import 'partial_failure.dart';

/// In-memory queue that drains via `/v1/analytics`.
class AnalyticsQueue {
  AnalyticsQueue({
    required Transport transport,
    this.maxBatchSize = 50,
    this.maxBufferSize = 200,
    this.flushIntervalMs = 2000,
    void Function(TransportException error)? onError,
    void Function(int count, String reason)? onDiscard,
    DateTime Function()? clock,
    IngestBackoff? backoff,
  })  : _transport = transport,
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

  final List<_QueuedAnalyticsEvent> _buffer = [];
  final List<_QueuedAnalyticsEvent> _retry = [];
  DateTime? _retryAt;
  bool _draining = false;
  bool _closed = false;

  void enqueue(AnalyticsEvent event) {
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
    _buffer.add(_QueuedAnalyticsEvent(event: event, enqueuedAt: _clock()));
    if (_shouldFlush()) {
      // ignore: discarded_futures
      flush();
    }
  }

  /// [finalAttempt]: see EventQueue.flush.
  Future<void> flush({bool finalAttempt = false}) async {
    if (finalAttempt && _retry.isNotEmpty) {
      _retryAt = null;
    }
    final at = _retryAt;
    if (_retry.isNotEmpty && (at == null || !_clock().isBefore(at))) {
      _buffer.insertAll(0, _retry);
      _retry.clear();
      _retryAt = null;
    }
    if (_draining || _buffer.isEmpty || _paused) {
      return;
    }
    _draining = true;
    try {
      while (_buffer.isNotEmpty && !_paused) {
        final take =
            _buffer.length < maxBatchSize ? _buffer.length : maxBatchSize;
        final slice = _buffer.sublist(0, take);
        _buffer.removeRange(0, take);
        final events = [for (final item in slice) item.event];
        try {
          final body = await sendAnalyticsBatchForResponse(_transport, events);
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

  void _holdRefused(List<_QueuedAnalyticsEvent> slice, Object? body) {
    final indexes = temporaryRefusedIndexes(body, slice.length);
    if (indexes == null || indexes.isEmpty) return;
    final held = <_QueuedAnalyticsEvent>[];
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
    // Backoff for the refused items only; the shared backoff is not paused,
    // so newer analytics events still go out.
    const wait = Duration(seconds: 1);
    _retry.addAll(held);
    final at = _clock().add(wait);
    if (_retryAt == null || at.isAfter(_retryAt!)) _retryAt = at;
    final overflow = _buffer.length + _retry.length - maxBufferSize;
    if (overflow > 0) {
      final fromRetry = overflow < _retry.length ? overflow : _retry.length;
      _retry.removeRange(_retry.length - fromRetry, _retry.length);
      if (overflow > fromRetry) {
        _buffer.removeRange(
          _buffer.length - (overflow - fromRetry),
          _buffer.length,
        );
      }
      _onDiscard?.call(overflow, DiscardReason.rateLimited);
    }
  }

  Future<void> close() async {
    await flush(finalAttempt: true);
    if (_retry.isNotEmpty) {
      _onDiscard?.call(_retry.length, DiscardReason.rateLimited);
      _retry.clear();
    }
    if (_buffer.isNotEmpty) {
      // Still paused: nothing more will be sent.
      _onDiscard?.call(_buffer.length, _backoff?.closeReason ?? 'network');
      _buffer.clear();
    }
    _closed = true;
  }

  bool get _paused => _backoff?.isPaused ?? false;

  /// Rate-limited batches go back to the front, as far as the buffer allows;
  /// everything else is dropped with the backoff's reason.
  void _failed(List<_QueuedAnalyticsEvent> slice, TransportException error) {
    final outcome =
        _backoff?.onFailure(error) ?? const ExportFailure('network');
    if (!outcome.requeue) {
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

class _QueuedAnalyticsEvent {
  _QueuedAnalyticsEvent({required this.event, required this.enqueuedAt});

  final AnalyticsEvent event;
  final DateTime enqueuedAt;
}
