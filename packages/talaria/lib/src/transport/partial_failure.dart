/// Per-item refusals inside an HTTP 200 ingest response.
///
/// The server answers 200 with `acceptedCount`, `failedCount` and
/// `failures: [{index, message}]` when it took some items of a batch and
/// refused others. `index` is the item's position in the array that was sent.
///
/// Only temporary refusals are retried: the ingest queue is full, ingest is
/// overloaded, the per-minute ingest rate limit, a stopped worker, a full
/// spill, or storage that is missing or failed. Everything else (invalid
/// payload, quota, spending cap, paused or blocked workspace, size limits,
/// unknown text) is permanent and is dropped, as before.
library;

/// Refused items are sent again at most this many times, then dropped.
const int maxPartialRetries = 5;

const List<String> _temporaryPrefixes = [
  'ingest queue is full',
  'ingest is overloaded',
  'ingest rate limit exceeded',
  'ingest worker is not running',
  'ingest spill is full',
  'ingest storage is not configured',
  'ingest storage write failed',
];

/// Inline processing (no queue) writes `DomainException.toString()`.
final RegExp _exceptionPrefix = RegExp(
  r'^(?:ratelimitexceeded|serviceunavailable|quotaexceeded|validationfailure|conflict|notfound|unauthorized)\s*:\s*',
);

bool isTemporaryRefusal(Object? message) {
  if (message is! String) return false;
  final text = message.trim().toLowerCase().replaceFirst(_exceptionPrefix, '');
  return _temporaryPrefixes.any(text.startsWith);
}

/// Indexes of items refused for a temporary reason, or `null` when [body]
/// is not a well-formed partial refusal (then the caller keeps today's
/// behaviour: a 2xx is a success).
///
/// Well-formed means `failedCount` is a positive integer, `failures` is a
/// list of exactly `failedCount` entries, and every entry has an integer
/// `index` inside the batch and a string `message`.
List<int>? temporaryRefusedIndexes(Object? body, int batchSize) {
  if (body is! Map) return null;
  final failedCount = body['failedCount'];
  if (failedCount is! int || failedCount <= 0) return null;
  final failures = body['failures'];
  if (failures is! List || failures.length != failedCount) return null;
  final retry = <int>[];
  final seen = <int>{};
  for (final failure in failures) {
    if (failure is! Map) return null;
    final index = failure['index'];
    final message = failure['message'];
    if (index is! int ||
        index < 0 ||
        index >= batchSize ||
        message is! String) {
      return null;
    }
    if (!seen.add(index)) return null;
    if (isTemporaryRefusal(message)) retry.add(index);
  }
  retry.sort();
  return retry;
}

final Expando<int> _attempts = Expando<int>('talaria.partialRetries');

/// Counts one retry of [item]; false when it already used all retries.
bool takePartialRetry(Object item) {
  final used = _attempts[item] ?? 0;
  if (used >= maxPartialRetries) return false;
  _attempts[item] = used + 1;
  return true;
}
