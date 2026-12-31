# Changelog

## 0.4.3

- Fixed: when ingest answers HTTP 200 but refuses some items of a batch (for example `Ingest queue is full` while the ingest queue is full), the refused items were treated as sent and lost. The events queue now reads `failedCount` and `failures[].index` and resends only the items refused for a temporary reason, after its own exponential backoff with jitter, without pausing the shared backoff, so newer events still go out, at most 5 times per item. Permanent refusals (invalid payload, quota, paused workspace) are dropped as before, and a missing or malformed failure list keeps the old behaviour. Retries share the existing buffer cap (200) and are counted as `rate_limited` discards when dropped, including retries still refused after the one attempt that an explicit `flush()` or `close()` makes. Analytics events and spans refused for a temporary reason are retried the same way.
- Changed: every event now carries a client `eventId` (UUID), assigned once per enqueue and kept on retries, so the same `Event` object queued twice is stored twice, so the server acknowledges a resend without storing or billing it twice.
- Added: optional `ResponseTransport` capability so a custom transport can return the decoded 2xx body; transports without it keep the old behaviour.

## 0.4.2

- Added (K-1): every event and analytics event carries top-level `serviceName` (option, `TALARIA_SERVICE_NAME`, `OTEL_SERVICE_NAME`, then `dart`/`flutter`) and `serviceVersion` (new option, `TALARIA_SERVICE_VERSION`, then the release), cleaned by `normalizeServiceField` (trim, invalid characters to `-`, max 128); spans use the same values. `tags.service` is a plain tag and no longer names the service.
- Added: `scrubFields` option (extra key names for the default scrubber).
- Added: `offlineBufferSize` and `OfflineEventStore` (C28): events that fail with no HTTP response, or wait behind a network pause, are kept in `storage` (newest N, at most 24 h) and sent on the next successful flush, also after a restart. Off by default in Dart.
- Removed: the span export tuning options `spanBatchSize`, `spanFlushIntervalMs`, `maxSpanExportsPerMinute` and `maxSpanQueueSize`. They are internal constants now (200, 5 s, 30 a minute, 2048).
- Added: `serviceName` option (C09), falling back to `TALARIA_SERVICE_NAME`, then `OTEL_SERVICE_NAME`.
- Added: default key-name scrubber (C30). Values under credential-like keys in tags, extra and breadcrumbs are sent as `[Filtered]`.
- Added: `sdk-options.json` at the repo root (`dart tool/sdk_options.dart --check`), the source for the docs configuration pages.
- Added: `Talaria.checkIn(slug, status:, schedule:)` and `Talaria.withMonitor(slug, job)` for job check-ins (`POST /v1/monitors/{slug}/check-ins`, environment from the key).
- Added: every event carries `sdkVersion`, stored as `events.sdk_version`.
- Removed (greenfield cleanup): the `environment` option (the key decides the environment), the `sampleRate` option (event sampling comes from project policy), `enforceDefaultLevel` and `isEnforceDefaultLevel`/`setEnforceDefaultLevel`, and the legacy discard-reason fallback for servers without `rate_limited`/`quota`.

- IB3 ingest control: `ingest_blocked` is not a quota drop and not a permanent failure. The SDK backs off for `retryAfterSeconds` (clamped 15 minutes to 24 hours), logs one warning, and does not send in between. Queues hold their current batch and resume after the pause, or earlier if `GET /v1/sdk-config` reports `ingestBlock.state: ok`.
- `forbidden_origin` is a permanent in-process stop. HTTP 402 is only `quota_exceeded` when the code says so; a 402 `ingest_blocked` is a pause.
- New `IngestProblemCode` enum with exhaustive switches. `TransportException` and `IngestError` carry `reason`. `TalariaClient.isIngestBlocked` reports the pause.


## 0.4.1

- A bad key never breaks the host app (D19). `TalariaOptions` and `Talaria.init` never throw. A missing, empty, malformed or wrong-checksum key, a `tal_mon_` token, a `self` cell without `url`, or a non-finite `sampleRate` / `httpTimeoutSeconds` gives a disabled no-op client: no network, no timers, no zone hooks, and every public call returns normally.
- One `[Talaria] Talaria is disabled: …` warning per process, showing at most the first 8 characters of the key.
- New `TalariaClient.isEnabled`, `TalariaClient.disabledReason`, `TalariaOptions.enabled`, `TalariaOptions.disabledReason` and `Talaria.isEnabled`. `TalariaOptions.credential` is null when disabled.
- The `Talaria` facade is a no-op before `init` instead of throwing `StateError`. A later valid `init` replaces a disabled client.
- Capture, flush and close never throw. Transport errors are swallowed and logged at most once a minute per channel (`FailSafe`).

## 0.4.0

- Analytics, event (log and exception), span, breadcrumb, and screen-heatmap bodies are plain JSON. They do not include Serverpod `__className__` or other wire class markers.
- Hard cut onto the locked `/v1` contract (platform PR #234 at `571c590c`).
- API keys are `tal_pk_<env>_<cell>_<43 base62><6 CRC32 base62>` or `tal_sk_…`, checksum alphabet `0-9A-Za-z`. `tal_live_` and class-less `tal_<env>_` keys are invalid. Monitor tokens (`tal_mon_…`) are not SDK api keys.
- The ingest URL is `https://ingest-<cell>.newtalaria.com` unless `url` or `TALARIA_URL` is set. A `self` cell fails fast without that override.
- A Dart VM / server client logs one warning when given a `tal_pk_` key.
- Auth is `Authorization: Bearer` only.
- Bodies are plain JSON. Batch keys are `{"events":[…]}` for `POST /v1/events` and `POST /v1/analytics`, `{"spans":[…]}` for `POST /v1/spans`, and `{"screenViews":[…]}` for `POST /v1/screen-heatmaps`. `analytics` and `screenHeatmaps` are not schema keys.
- `GET /v1/sdk-config`, `POST /v1/client-reports`, `POST /v1/flags/evaluate`, `GET /v1/flags` (definitions).
- Errors are RFC 9457 `application/problem+json` (`code`, `detail`, `requestId`, and `cell` / `url` on `wrong_cell`).
- CI release names replace `/` with `-` (`feature-x@a8f31c2`).

## 0.3.9

- Ingest and control calls send `Content-Encoding: gzip` JSON bodies (1 KB and up) once `sdk/getConfig` returns `capabilities.gzipRequests: true`. Older servers never advertise it, so they keep getting plain JSON. Web builds have no gzip codec and stay plain.
- The sends made by `close()` are never gzipped.
- If a server answers 415 to a gzipped body, the SDK resends that body plain and stops compressing until `getConfig` advertises gzip again.
- `capabilities.binaryUploads` is ignored: this SDK uploads no web replays or web heatmap snapshots. Screen heatmap PNGs still go base64 inside (now gzipped) JSON.

## 0.3.9

- Spans are exported in batches: on a full batch (`spanBatchSize`, default 200) or after `spanFlushIntervalMs` (default 5 s), at most `maxSpanExportsPerMinute` (default 30) automatic exports a minute, from a buffer of `maxSpanQueueSize` (default 2048) spans. Spans used to share `maxBatchSize` (50) and went out on every 2 s flush tick.
- The periodic flush no longer forces a span export. `flush()` and `close()` still send everything, and now wait for an export already in flight.
- `close()` leaves no span timer armed. `spanQueueSize()` reports spans waiting to export.
- With `flushIntervalMs: 0` the SDK still starts no timers, spans included: a due span batch goes out when the next span finishes, or on `flush()`/`close()`. Widget tests that set it to 0 keep passing the pending-timer check.
- Rate limits (HTTP 429): exports for that signal pause for at least `Retry-After` (else `retryAfterSeconds` in the body), growing exponentially on repeats up to 5 minutes, plus up to 20% jitter. The batch is kept and sent again after the pause. Items that overflow the buffer meanwhile are counted as `rate_limited`.
- Quota exhausted (HTTP 402 `ApiQuotaExceededException`): the batch is dropped as `quota`, not retried, and that signal (and the meter the body names) stops sending until the quota resets (body `resetAt`, else `Retry-After`, else 10 minutes). The SDK re-checks at most hourly, so a plan upgrade takes effect without a restart. New items are refused as `quota` while paused.
- Network errors, timeouts, 408 and 5xx: the batch is still dropped as `network`, and exports now back off exponentially with jitter (1 s doubling to 5 minutes).
- While a signal is paused, `flush()` sends nothing for it. `close()` counts anything still held as a discard.
- New discard reasons `rate_limited` and `quota`. A server that rejects them (400 `ApiValidationException`) gets only the older reasons from then on.
- `sdk/reportDiscards` has its own backoff and never reports on itself: a failed or rate-limited report is retried later, and makes no `onTransportError` call, no event, no span and no discard row.
- A rate-limited `sdk/getConfig` waits for `Retry-After` (at least 60 s) before refreshing.
- `TransportException` gains `retryAfter`, `resetAt`, `meter`, `isRateLimited`, `isQuotaExceeded` and `isTransient`. Rate limits are recognised by HTTP 429 or `ApiRateLimitedException`; the old 400 `ApiConflictException` `retry: true` shape is now just a transient error.
- `TalariaHttpClient.isTalariaIngestUrl` matches every SDK ingest and control call (`TalariaHttpClient.sdkEndpointMethods`): events `ingest`/`ingestBatch`, spans and analytics `ingestBatch`, `sdk/getConfig`, `sdk/reportDiscards`, `replays/ingestSegment*`, the heatmap and screen-heatmap uploads, and `flags/evaluate` / `flags/downloadDefinitions`. It matches `/<endpoint>/<method>` path segments, so a DSN with a path prefix still matches, and lookalike paths no longer do.
- Screen heatmap uploads (`sendScreenHeatmapBatch`, `uploadScreenHeatmapSnapshot`, `uploadScreenHeatmapRecording`) and flag reads (`flags/evaluate`, `flags/downloadDefinitions`) back off the same way, one pause for heatmaps and one for flags. After a 429 they wait for `Retry-After` plus jitter, growing up to 5 minutes. After a 402 they wait until `resetAt` (at most 1 hour, or 10 minutes when no reset is given). While paused they throw `IngestPausedException` (a `TransportException` whose `retryAfter` is the time left) without sending. `heatmapsPausedFor` and `flagsPausedFor` report the time left.
- A 402 on a heatmap upload counts as a `heatmaps`/`quota` discard (`DiscardSignal.heatmaps`). Rate-limited heatmap data stays with the caller, so it isn't counted. Flags report no discards. While paused they keep their last evaluations and log nothing.
- A 402 that names the `transactions` meter (the server's name for spans) or `analytics` now pauses that queue too. Before, only `events` and `spans` were matched.

## 0.3.8

- `RuntimeContext.zoneUrl` reads the URL bound on this Zone only. It ignores the isolate-wide fallback.
- `RuntimeContext.runWithAsync` takes `blankUnset`. When it is true, omitted request fields stay empty instead of inheriting a parent zone or the isolate, so one request cannot keep another's URL or user id.

## 0.3.7

- Event, span, and analytics payloads no longer include `environment`. The API key decides it. `init` still accepts the argument so code built against 0.3.6 compiles; the value is not sent.
- `sdk/getConfig` waits 5 seconds. A slower policy response still enables heatmaps and analytics.
- Identical SQL under one parent is one span with `db.query.count` and `db.query.duration_sum_ms`. The span stays the slowest execution. Queries of 200ms or more, and failed queries, stay their own spans.
- A trace stores at most 200 spans and keeps 32 slots for non-SQL spans. The root records `dropped_span_count` when a span is dropped.
- `withoutQuerySpans` and `setRecordQuerySpans(false)` turn automatic SQL spans off for one run.
- Query breadcrumbs use at most 15 of the 50 breadcrumb slots.

## 0.3.6

- Feature flags: `Talaria.flags` with `boolVariation` / `stringVariation` / `jsonVariation`, `setContext`, disk cache, TTL poll, and `loadDefinitions` for local evaluation.
- Stamp up to 20 `flag.<key>` tags on events, spans, and analytics. Optional `$feature_flag_called` once per key per session.
- Apply `flags.enabled` from `sdk/getConfig`.

## 0.3.5

- Screen heatmap snapshot and recording uploads wait up to 20 seconds. The default ingest timeout was cutting off the PNG before the API stored it.

## 0.3.4

- Flutter screen heatmaps: `sendScreenHeatmapBatch`, `uploadScreenHeatmapSnapshot`, and `uploadScreenHeatmapRecording`.
- Apply `heatmaps.enabled` from `sdk/getConfig`. Taps are not analytics events.

## 0.3.3

- Stamp `device`, `osName`, `osVersion`, and (when known) browser fields on analytics events.
- `Talaria.setUser`, `anonymousId`, and `sessionId` on the static facade.
- Honor `ingest.*.state: paused` from `sdk/getConfig`.
- Report discard counts to `sdk/reportDiscards` (`sample_rate`, `queue_overflow`, `signal_disabled`, `network`).
- Refresh the project policy document on `ttlSeconds` in a long-lived isolate.
- `getConfig` sends `sdkVersion` and the client's `platform` (`dart` or `flutter`).

## 0.3.2

- Span and event timestamps keep sub-millisecond precision when the clock has it.

## 0.3.1

- Package docs point at the marketing guides.

## 0.3.0

- Tracing and analytics follow `POST /sdk/getConfig`. Until that document is cached, the SDK sends errors only.
- A disabled signal stops that signal. A rejected key stops the isolate.

## 0.2.4

- Durable `anonymousId` and session rotation (30 minutes idle or midnight UTC) via a storage port; Flutter persists with SharedPreferences.
- Product analytics (`Talaria.analytics`) with consent default off (`enableAnalytics` / `optIn`), batch ingest to `/analytics/ingestBatch`.
- Stamp `anonymousId` on event and span payloads.

## 0.2.3

- Documentation: public README rewrite; no API changes.

## 0.2.2

- Disable event and span ingest for the process after a permanent client error (`retry: false` / invalid API key). Quota and 5xx keep sending.
- Sanitize generated `_…Impl` exception type names in payloads.

## 0.2.1

- Deny `package:serverpod*`, `package:relic*`, and `package:talaria*` frames in `inApp`.
- ORM-style spans include a `db.query.text` stand-in (`SELECT Product`) when raw SQL is unavailable.
- Copy `userId` from the current span (`enduser.id` / `user.id`) and `userAgent` from `RuntimeContext` onto events and finished spans.
- Expose `Span.status` and `Span.getAttribute`.

## 0.2.0

- SQL sanitizer, `DbSpan`, and concurrent [SpanScope] for multi-session servers.
- `ignoreErrors` / `ignoreUrls` on `TalariaOptions` (Sentry substring/regex semantics).
- Optional `userAgent` on the event wire payload.

## 0.1.0

- Initial release: capture exceptions and logs via `POST /events/ingestBatch`.
- Optional tracing (off by default) with spans, breadcrumbs, and W3C `traceparent`.
- In-memory batching with `flush` / `close`; fingerprinting stays on the server.
