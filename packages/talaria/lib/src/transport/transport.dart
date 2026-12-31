import '../analytics/analytics_event.dart';
import '../event.dart';
import '../tracing/span.dart';
import 'discards.dart';
import 'ingest_error.dart';

/// Sends a batch of events to Talaria ingest.
abstract class Transport {
  Future<void> sendBatch(List<Event> events);

  /// Span ingest. Default is a no-op so event-only fakes keep compiling.
  Future<void> sendSpanBatch(List<FinishedSpan> spans) async {}

  /// Analytics ingest. Default is a no-op so event-only fakes keep compiling.
  Future<void> sendAnalyticsBatch(List<AnalyticsEvent> events) async {}

  /// Flutter screen heatmaps. Default is a no-op.
  Future<Map<String, Object?>> sendScreenHeatmapBatch(
    List<Map<String, Object?>> screenViews,
  ) async =>
      const {};

  /// Fold snapshot plus tiles. Default is a no-op.
  Future<void> uploadScreenHeatmapSnapshot(Map<String, Object?> input) async {}

  /// Masked filmstrip. Default is a no-op.
  Future<void> uploadScreenHeatmapRecording(Map<String, Object?> input) async {}

  /// Job check-in: POST /v1/monitors/{slug}/check-ins. Default is a no-op.
  Future<void> checkIn(String slug, Map<String, Object?> input) async {}

  /// Hourly discard telemetry. Default is a no-op.
  Future<void> reportDiscards(List<DiscardRow> discards) async {}

  /// Feature flag evaluate. Default is empty (no flags).
  Future<Map<String, Object?>> evaluateFlags(
    Map<String, Object?> input,
  ) async =>
      const {};

  /// Download flag definitions for local evaluation (`flags:definitions`).
  Future<Map<String, Object?>> downloadFlagDefinitions(
    Map<String, Object?> input,
  ) async =>
      const {};
}

/// Raised when ingest HTTP fails.
class TransportException implements Exception {
  TransportException(
    this.message, {
    this.statusCode,
    this.cause,
    this.code,
    this.className,
    this.retry,
    this.bodyMessage,
    this.retryAfter,
    this.resetAt,
    this.meter,
    this.requestId,
    this.reason,
  });

  final String message;
  final int? statusCode;
  final Object? cause;

  /// Problem+json `code` (`invalid_key`, `rate_limited`, `quota_exceeded`, …).
  final String? code;

  /// Legacy exception class name, when a caller still sets one.
  final String? className;

  /// Wire `retry` flag. `false` means the credential/project will not recover.
  final bool? retry;

  /// Exception `message` field from the body, when present.
  final String? bodyMessage;

  /// How long the server asked us to wait: the `Retry-After` header, or
  /// `retryAfterSeconds` in the body.
  final Duration? retryAfter;

  /// When an exhausted quota period resets (HTTP 402), if the server said.
  final DateTime? resetAt;

  /// The quota meter that is exhausted (`events`, `spans`, `replays`).
  final String? meter;

  /// Problem+json `requestId`, or the `Request-Id` response header.
  final String? requestId;

  /// Block reason (`org_unpaid`, `trial_expired`, …) on `ingest_blocked`.
  final String? reason;

  /// HTTP 429, or problem+json `rate_limited`.
  bool get isRateLimited =>
      statusCode == 429 ||
      code == 'rate_limited' ||
      (className ?? '').contains('ApiRateLimitedException');

  /// HTTP 402, or problem+json `quota_exceeded`. Not retried:
  /// the batch is dropped and the meter paused until [resetAt].
  /// HTTP 402 with `ingest_blocked` is a temporary pause, not a quota drop.
  bool get isQuotaExceeded {
    if (isIngestBlocked) return false;
    return statusCode == 402 ||
        IngestProblemCode.tryParse(code) == IngestProblemCode.quotaExceeded ||
        (className ?? '').contains('ApiQuotaExceededException');
  }

  bool get isIngestBlocked =>
      IngestProblemCode.tryParse(code) == IngestProblemCode.ingestBlocked;

  bool get isForbiddenOrigin =>
      IngestProblemCode.tryParse(code) == IngestProblemCode.forbiddenOrigin;

  /// Worth trying again later: network errors and timeouts (no status),
  /// 408, 5xx, rate limits, or a body that says `retry: true`. A body that
  /// says `retry: false` is never transient.
  bool get isTransient {
    if (isQuotaExceeded || retry == false) return false;
    if (isRateLimited || retry == true) return true;
    final status = statusCode;
    return status == null || status == 408 || status >= 500;
  }

  @override
  String toString() => 'TransportException: $message';
}

/// Optional transport capability: return the decoded 2xx body so queues can
/// see items refused inside a 200. Transports without it keep the old
/// behaviour (a 2xx is a success).
abstract class ResponseTransport {
  Future<Object?> sendBatchForResponse(List<Event> events);
  Future<Object?> sendAnalyticsBatchForResponse(List<AnalyticsEvent> events);
  Future<Object?> sendSpanBatchForResponse(List<FinishedSpan> spans);
}

Future<Object?> sendBatchForResponse(Transport t, List<Event> events) async {
  if (t is ResponseTransport) {
    return (t as ResponseTransport).sendBatchForResponse(events);
  }
  await t.sendBatch(events);
  return null;
}

Future<Object?> sendAnalyticsBatchForResponse(
  Transport t,
  List<AnalyticsEvent> events,
) async {
  if (t is ResponseTransport) {
    return (t as ResponseTransport).sendAnalyticsBatchForResponse(events);
  }
  await t.sendAnalyticsBatch(events);
  return null;
}

Future<Object?> sendSpanBatchForResponse(
  Transport t,
  List<FinishedSpan> spans,
) async {
  if (t is ResponseTransport) {
    return (t as ResponseTransport).sendSpanBatchForResponse(spans);
  }
  await t.sendSpanBatch(spans);
  return null;
}
