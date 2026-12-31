import 'dart:async';
import 'dart:developer' as developer;

import 'analytics/analytics.dart';
import 'capture_context.dart';
import 'config.dart';
import 'event_filters.dart';
import 'fail_safe.dart';
import 'context/runtime_context.dart';
import 'event.dart';
import 'flags/flags_client.dart';
import 'identity/identity.dart';
import 'scrub.dart';
import 'transport/offline_store.dart';
import 'identity/storage.dart';
import 'logger.dart';
import 'credential.dart';
import 'protocol/exception_payload_builder.dart';
import 'release_identity.dart';
import 'service_field.dart';
import 'severity.dart';
import 'tracing/breadcrumbs.dart';
import 'tracing/span.dart';
import 'tracing/span_scope.dart';
import 'tracing/tracer.dart';
import 'tracing/trace_context.dart';
import 'transport/analytics_queue.dart';
import 'transport/discards.dart';
import 'transport/event_queue.dart';
import 'transport/http_transport.dart';
import 'transport/ingest_backoff.dart';
import 'transport/ingest_error.dart';
import 'transport/span_queue.dart';
import 'transport/transport.dart';
import 'integration/zone_integration.dart';

/// Capture-time processor for per-request tags/extra enrichment.
typedef EventProcessor = Map<String, Object?> Function(
  Map<String, Object?> bag,
);

/// Sends nothing. A disabled client (bad key or option) uses it (D19).
class _NoopTransport extends Transport {
  @override
  Future<void> sendBatch(List<Event> events) async {}
}

/// Talaria capture client — enqueues events for batch ingest.
///
/// Never throws from its constructor or public methods (D19). Built from a
/// disabled [TalariaOptions] (missing or invalid key, bad option) it is a
/// no-op: no network, no timers, no zone hooks, and [isEnabled] is false.
/// It logs one warning per process unless [warnIfDisabled] is false.
class TalariaClient {
  TalariaClient(
    TalariaOptions options, {
    Transport? transport,
    EventQueue? queue,
    void Function(Object error, [StackTrace? stack])? onTransportError,
    DateTime Function()? clock,
    TalariaStorage? storage,
    bool warnIfDisabled = true,
  })  : _options = options,
        _disabledAtInit = !options.enabled,
        _identity = Identity(storage: storage ?? options.storage, clock: clock),
        _globalTags = Map<String, String>.from(options.tags),
        _globalUserId = options.userId,
        _minLevel = options.minLevel,
        _loggers = Map<String, LoggerPreset>.from(options.loggers),
        _beforeSend = options.beforeSend {
    Scrubber.setExtraFields(options.scrubFields);
    if (_disabledAtInit) {
      if (warnIfDisabled) {
        FailSafe.warnDisabledOnce(options.disabledReason ?? 'disabled');
      }
      transport = _NoopTransport();
      _eventsDisabled = true;
      _spansDisabled = true;
      _analyticsDisabled = true;
    }
    final credential = options.credential;
    if (credential != null) {
      TalariaCredential.warnIfPublishableOnServer(
        credential,
        platform: options.platform,
      );
    }
    final httpTransport = transport is HttpTransport
        ? transport
        : (transport == null
            ? HttpTransport(
                url: options.url,
                apiKey: options.apiKey,
                timeout: Duration(
                  milliseconds: (options.httpTimeoutSeconds * 1000).round(),
                ),
              )
            : null);

    _ownedHttp = httpTransport;
    final resolvedTransport = transport ?? httpTransport!;
    _discardTransport = resolvedTransport;
    _eventsBackoff = IngestBackoff(clock: clock);
    _spansBackoff = IngestBackoff(clock: clock);
    _analyticsBackoff = IngestBackoff(clock: clock);
    _discardsBackoff = IngestBackoff(clock: clock);
    _heatmapsBackoff = IngestBackoff(clock: clock);
    _flagsBackoff = IngestBackoff(clock: clock);

    _queue = queue ??
        EventQueue(
          transport: resolvedTransport,
          maxBatchSize: options.maxBatchSize,
          flushIntervalMs: options.flushIntervalMs,
          onError: (e) {
            _handleTransportError(e, IngestSignal.events);
            onTransportError?.call(e);
            FailSafe.logRateLimited('events', '[Talaria] ${e.message}');
          },
          onDiscard: (count, reason) =>
              _recordDiscard(DiscardSignal.events, reason, count),
          backoff: _eventsBackoff,
          offline: (options.offlineBufferSize ?? 0) > 0 &&
                  (storage ?? options.storage) != null
              ? OfflineEventStore(
                  (storage ?? options.storage)!,
                  maxEvents: options.offlineBufferSize!,
                  clock: clock,
                )
              : null,
        );

    _spanQueue = SpanQueue(
      transport: resolvedTransport,
      maxBatchSize: TalariaOptions.spanBatchSize,
      maxBufferSize: TalariaOptions.maxSpanQueueSize,
      flushIntervalMs: TalariaOptions.spanFlushIntervalMs,
      maxExportsPerMinute: TalariaOptions.maxSpanExportsPerMinute,
      // flushIntervalMs: 0 means no SDK timers at all, spans included.
      timers: options.flushIntervalMs > 0,
      onError: (e) {
        _handleTransportError(e, IngestSignal.spans);
        onTransportError?.call(e);
        FailSafe.logRateLimited('spans', '[Talaria] ${e.message}');
      },
      onDiscard: (count, reason) =>
          _recordDiscard(DiscardSignal.spans, reason, count),
      backoff: _spansBackoff,
    );

    _analyticsQueue = AnalyticsQueue(
      transport: resolvedTransport,
      maxBatchSize: options.maxBatchSize,
      flushIntervalMs: options.flushIntervalMs,
      onError: (e) {
        _handleTransportError(e, IngestSignal.analytics);
        onTransportError?.call(e);
        FailSafe.logRateLimited('analytics', '[Talaria] ${e.message}');
      },
      onDiscard: (count, reason) =>
          _recordDiscard(DiscardSignal.analytics, reason, count),
      backoff: _analyticsBackoff,
    );

    analytics = TalariaAnalytics(
      identity: _identity,
      queue: _analyticsQueue,
      enabled: options.enableAnalytics,
      isDisabled: () => _analyticsDisabled || _options.analyticsPaused,
      isClosed: () => _closed,
      isFlutter: () =>
          platformOverride == 'flutter' || _options.platform == 'flutter',
      platform: () => platformOverride ?? _options.platform,
      release: () => _options.release,
      serviceName: () => _serviceName,
      serviceVersion: () => _serviceVersion,
      userId: () => _globalUserId,
      setUser: setUser,
      currentSpan: _spanForCapture,
      requestId: () => currentRequestId,
      onDiscard: (reason) => _recordDiscard(DiscardSignal.analytics, reason),
      propertyEnricher: () => {
        for (final entry in flags.stampTags().entries) entry.key: entry.value,
      },
    );

    flags = TalariaFlags(
      options: options,
      identity: _identity,
      storage: storage ?? options.storage ?? MemoryTalariaStorage(),
      evaluate: (input) => _guarded(
        _flagsBackoff,
        'flags/evaluate',
        () => resolvedTransport.evaluateFlags(input),
      ),
      downloadDefinitions: (input) => _guarded(
        _flagsBackoff,
        'flags/downloadDefinitions',
        () => resolvedTransport.downloadFlagDefinitions(input),
      ),
      userId: () => _globalUserId,
      analytics: analytics,
    );

    tracer = Tracer(
      options: options,
      enqueue: (span) {
        if (_spansDisabled || _options.transactionsPaused) {
          _recordDiscard(DiscardSignal.spans, DiscardReason.signalDisabled);
          return;
        }
        _spanQueue.enqueue(span);
      },
      enrichment: _spanEnrichment,
    );

    if (_disabledAtInit) {
      _screenTransport = null;
      return;
    }

    if (httpTransport != null) {
      unawaited(_bootstrapPolicy(httpTransport));
    }

    if (options.flushIntervalMs > 0) {
      _flushTimer = Timer.periodic(
        Duration(milliseconds: options.flushIntervalMs),
        (_) {
          // ignore: discarded_futures
          _timedFlush();
        },
      );
    }

    if (options.defaultIntegrations) {
      _zoneIntegration = ZoneIntegration()..register();
    }
    _screenTransport = resolvedTransport;

    if (options.enableFlags) {
      flags.onPolicyUpdated();
    }
  }

  final TalariaOptions _options;

  /// Built from a disabled [TalariaOptions]: everything is a no-op.
  final bool _disabledAtInit;
  late final EventQueue _queue;
  late final SpanQueue _spanQueue;
  late final AnalyticsQueue _analyticsQueue;
  late final Tracer tracer;
  late final TalariaAnalytics analytics;
  late final TalariaFlags flags;
  final Identity _identity;
  final BreadcrumbBuffer _breadcrumbs = BreadcrumbBuffer();
  HttpTransport? _ownedHttp;
  Transport? _screenTransport;
  bool _closed = false;
  bool _eventsDisabled = false;
  bool _spansDisabled = false;
  bool _analyticsDisabled = false;
  bool _loggedIngestDisable = false;
  bool _loggedIngestBlock = false;
  String? _ingestBlockReason;

  SeverityLevel _minLevel;
  final Map<String, LoggerPreset> _loggers;
  final BeforeSendCallback? _beforeSend;

  Map<String, String> _globalTags;
  Map<String, Object?> _globalExtra = {};
  String? _globalUserId;
  final List<EventProcessor> _processors = [];

  ZoneIntegration? _zoneIntegration;
  Timer? _flushTimer;
  Timer? _policyTimer;
  Transport? _discardTransport;
  final DiscardBuffer _discards = DiscardBuffer();
  late final IngestBackoff _eventsBackoff;
  late final IngestBackoff _spansBackoff;
  late final IngestBackoff _analyticsBackoff;
  late final IngestBackoff _discardsBackoff;
  late final IngestBackoff _heatmapsBackoff;
  late final IngestBackoff _flagsBackoff;

  /// Optional override for platform wire field (Flutter sets `flutter`).
  String? platformOverride;

  /// `enduser.id` / `user.id` on the current span when no global user is set.
  static String? userIdFromSpan(Span? span) {
    if (span == null || !span.isRecording) {
      return null;
    }
    final id = span.getAttribute('enduser.id') ?? span.getAttribute('user.id');
    if (id == null || id.isEmpty) {
      return null;
    }
    return id;
  }

  TalariaOptions get options => _options;

  /// False when the key or an option was bad (see [disabledReason]), and
  /// after [close].
  bool get isEnabled => !_disabledAtInit && !_closed;

  /// Why init left Talaria disabled, or null.
  String? get disabledReason => _options.disabledReason;

  /// Run a public capture; any Talaria fault is logged, never thrown (D19).
  Future<void> _safely(String channel, Future<void> Function() body) async {
    if (_disabledAtInit) return;
    try {
      await body();
    } catch (e) {
      FailSafe.logRateLimited(
        channel,
        '[Talaria] $channel failed (ignored): $e',
      );
    }
  }

  /// User id from [setUser], falling back to the id in options.
  String? get userId => _globalUserId;

  SeverityLevel getMinLevel() => _minLevel;

  void setMinLevel(Object level) {
    _minLevel = SeverityLevel.tryFromMixed(level) ?? _minLevel;
  }

  bool isLevelEnabled(Object level) {
    final severity = SeverityLevel.tryFromMixed(level) ?? SeverityLevel.info;
    return severity.atLeast(_minLevel);
  }

  TalariaLogger logger({
    String? name,
    Map<String, String>? tags,
    SeverityLevel? minLevel,
  }) {
    return TalariaLogger(
      this,
      resolveLoggerOptions(name: name, tags: tags, minLevel: minLevel),
    );
  }

  LoggerOptions resolveLoggerOptions({
    String? name,
    Map<String, String>? tags,
    SeverityLevel? minLevel,
  }) {
    final preset = name != null ? _loggers[name] : null;
    final mergedTags = <String, String>{...?preset?.tags, ...?tags};
    final resolvedMin = minLevel ?? preset?.minLevel;
    return LoggerOptions(
      name: name,
      tags: mergedTags.isEmpty ? null : mergedTags,
      minLevel: resolvedMin,
    );
  }

  TalariaLogger withTags(Map<String, String> tags) => logger(tags: tags);

  Future<void> debug(String message, {CaptureContext? context}) =>
      captureMessage(message, level: SeverityLevel.debug, context: context);

  Future<void> info(String message, {CaptureContext? context}) =>
      captureMessage(message, level: SeverityLevel.info, context: context);

  Future<void> warning(String message, {CaptureContext? context}) =>
      captureMessage(message, level: SeverityLevel.warning, context: context);

  Future<void> warn(String message, {CaptureContext? context}) =>
      warning(message, context: context);

  Future<void> error(String message, {CaptureContext? context}) =>
      captureMessage(message, level: SeverityLevel.error, context: context);

  Future<void> fatal(String message, {CaptureContext? context}) =>
      captureMessage(message, level: SeverityLevel.fatal, context: context);

  Future<void> log(Object level, String message, {CaptureContext? context}) =>
      captureMessage(message, level: level, context: context);

  Future<void> captureException(
    Object error, {
    StackTrace? stackTrace,
    CaptureContext? context,
  }) =>
      _safely(
        'capture',
        () => _captureExceptionInternal(
          error,
          stackTrace: stackTrace,
          context: context,
          respectMinLevel: true,
        ),
      );

  /// Logger-originated exception capture.
  Future<void> captureExceptionFromLogger(
    Object error, {
    StackTrace? stackTrace,
    CaptureContext? context,
  }) =>
      _safely(
        'capture',
        () => _captureExceptionInternal(
          error,
          stackTrace: stackTrace,
          context: context,
          respectMinLevel: false,
        ),
      );

  Future<void> captureMessage(
    String message, {
    Object level = SeverityLevel.info,
    CaptureContext? context,
  }) =>
      _safely(
        'capture',
        () => _captureMessageInternal(
          message,
          level: level,
          context: context,
          respectMinLevel: true,
        ),
      );

  /// Logger-originated message capture.
  Future<void> captureMessageFromLogger(
    String message, {
    Object level = SeverityLevel.info,
    CaptureContext? context,
  }) =>
      _safely(
        'capture',
        () => _captureMessageInternal(
          message,
          level: level,
          context: context,
          respectMinLevel: false,
        ),
      );

  void setTags(Map<String, String> tags) {
    _globalTags = {..._globalTags, ...TalariaOptions.normalizeTags(tags)};
  }

  void addProcessor(EventProcessor processor) {
    _processors.add(processor);
  }

  void addBreadcrumb(Breadcrumb breadcrumb) {
    final scoped = BreadcrumbScope.current();
    if (scoped != null) {
      scoped.add(breadcrumb);
      return;
    }
    _breadcrumbs.add(breadcrumb);
  }

  /// True after a permanent ingest auth error (`retry: false` / invalid key).
  bool get isIngestDisabled =>
      _eventsDisabled && _spansDisabled && _analyticsDisabled;

  bool get isEventsIngestDisabled => _eventsDisabled;

  bool get isSpansIngestDisabled => _spansDisabled;

  bool get isAnalyticsIngestDisabled => _analyticsDisabled;

  /// True while an `ingest_blocked` pause is in force (IB3).
  bool get isIngestBlocked =>
      _eventsBackoff.pauseReason == 'ingest_blocked' ||
      _spansBackoff.pauseReason == 'ingest_blocked' ||
      _analyticsBackoff.pauseReason == 'ingest_blocked';

  /// Wire reason of the current ingest block (`org_unpaid`, …), or null.
  String? get ingestBlockReason => isIngestBlocked ? _ingestBlockReason : null;

  bool get isClosed => _closed;

  /// Durable visitor id (persisted when [TalariaStorage] is durable).
  String get anonymousId => _identity.anonymousId;

  /// Current session id (rotates after 30 minutes idle or midnight UTC).
  String get sessionId => _identity.sessionId;

  Span startTransaction(
    String name, {
    SpanKind kind = SpanKind.internal,
    Map<String, Object?>? attributes,
    Traceparent? parent,
  }) {
    return tracer.startTransaction(
      name,
      kind: kind,
      attributes: attributes,
      parent: parent,
    );
  }

  Span startSpan(
    String name, {
    SpanKind kind = SpanKind.internal,
    Map<String, Object?>? attributes,
    Span? parent,
  }) {
    return tracer.startSpan(
      name,
      kind: kind,
      attributes: attributes,
      parent: parent,
    );
  }

  bool get recordsQuerySpans => tracer.recordQuerySpans;

  void setRecordQuerySpans(bool record) {
    tracer.setRecordQuerySpans(record);
  }

  /// Automatic SQL spans stay off for [body], including when it throws.
  T withoutQuerySpans<T>(T Function() body) => tracer.withoutQuerySpans(body);

  /// W3C `traceparent` for the active span, or null when tracing is off / idle.
  String? getTraceparent() {
    final span = tracer.currentSpan;
    if (span == null || !span.isRecording) {
      return null;
    }
    if (span.traceId == '0' * 32 || span.spanId == '0' * 16) {
      return null;
    }
    return Traceparent(
      traceId: span.traceId,
      spanId: span.spanId,
      sampled: span.sampled,
    ).toHeader();
  }

  String? get currentRequestId {
    final fromRuntime = RuntimeContext.requestId;
    if (fromRuntime != null && fromRuntime.isNotEmpty) {
      return fromRuntime;
    }
    final span = tracer.currentSpan;
    if (span != null && span.isRecording) {
      return span.spanId;
    }
    return null;
  }

  void setExtra(Map<String, Object?> extra) {
    _globalExtra = {..._globalExtra, ...extra};
  }

  void setUser(String? userId) {
    _globalUserId = (userId != null && userId.isNotEmpty) ? userId : null;
    unawaited(flags.setContext(userId: _globalUserId));
  }

  /// Flutter screen heatmap ingest. No-op until a transport implements it.
  ///
  /// Heatmap calls share one backoff: after a 429 or 402 (or a network
  /// error) they throw [IngestPausedException] without sending until the
  /// pause ends (see [heatmapsPausedFor]). The caller keeps its data and
  /// tries again later. A 402 is counted as a `heatmaps`/`quota` discard.
  Future<Map<String, Object?>> sendScreenHeatmapBatch(
    List<Map<String, Object?>> screenViews,
  ) {
    final transport = _screenTransport;
    if (transport == null || screenViews.isEmpty) return Future.value(const {});
    return _guarded(
      _heatmapsBackoff,
      'v1/screen-heatmaps',
      () => transport.sendScreenHeatmapBatch(screenViews),
      discardSignal: DiscardSignal.heatmaps,
      discardCount: screenViews.length,
    );
  }

  Future<void> uploadScreenHeatmapSnapshot(Map<String, Object?> input) {
    final transport = _screenTransport;
    if (transport == null) return Future.value();
    return _guarded(
      _heatmapsBackoff,
      'v1/screen-heatmaps/snapshots',
      () => transport.uploadScreenHeatmapSnapshot(input),
      discardSignal: DiscardSignal.heatmaps,
    );
  }

  Future<void> uploadScreenHeatmapRecording(Map<String, Object?> input) {
    final transport = _screenTransport;
    if (transport == null) return Future.value();
    return _guarded(
      _heatmapsBackoff,
      'v1/screen-heatmaps/recordings',
      () => transport.uploadScreenHeatmapRecording(input),
      discardSignal: DiscardSignal.heatmaps,
    );
  }

  /// Time left before heatmap uploads may send again, or null when they can
  /// send now. Lets screen capture skip work it couldn't upload.
  Duration? get heatmapsPausedFor => _heatmapsBackoff.remaining;

  /// Time left before flag reads may hit the network again, or null.
  Duration? get flagsPausedFor => _flagsBackoff.remaining;

  /// One unqueued request under [backoff]: refused with
  /// [IngestPausedException] while paused; 429/402/transient failures pause
  /// it (Retry-After plus jitter up to 5 min; 402 until the reset, at most
  /// 1 h, else 10 min). Errors are rethrown so callers keep their data.
  Future<T> _guarded<T>(
    IngestBackoff backoff,
    String label,
    Future<T> Function() send, {
    String? discardSignal,
    int discardCount = 1,
  }) async {
    final remaining = backoff.remaining;
    if (remaining != null) {
      throw IngestPausedException(
        backoff.pauseReason ?? DiscardReason.network,
        remaining,
        label: label,
      );
    }
    try {
      final result = await send();
      backoff.onSuccess();
      return result;
    } on TransportException catch (e) {
      backoff.onFailure(e);
      if (e.isIngestBlocked) {
        _pauseAllForIngestBlock(
          Duration(
              seconds:
                  IngestProblemCode.clampRetryAfter(e.retryAfter?.inSeconds)),
          e.reason,
        );
        rethrow;
      }
      if (e.isQuotaExceeded) {
        _pauseNamedMeter(e);
        if (discardSignal != null) {
          _recordDiscard(discardSignal, DiscardReason.quota, discardCount);
        }
      }
      rethrow;
    } catch (e) {
      backoff.onFailure(TransportException('$e', cause: e));
      rethrow;
    }
  }

  final List<Future<void> Function()> _beforeFlush = [];

  /// Runs before the queues drain. Flutter screen heatmaps register here.
  void addBeforeFlush(Future<void> Function() hook) {
    _beforeFlush.add(hook);
  }

  void removeBeforeFlush(Future<void> Function() hook) {
    _beforeFlush.remove(hook);
  }

  /// Job check-in: POST /v1/monitors/{slug}/check-ins with the secret key.
  /// [status] is ok, error or in_progress. [schedule] may carry crontab,
  /// timezone, intervalSeconds, marginSeconds, maxRuntimeSeconds,
  /// durationSeconds, runId or logTail; a schedule upserts the monitor. The
  /// environment comes from the key. Never throws; returns false when nothing
  /// was recorded.
  Future<bool> checkIn(
    String slug, {
    String status = 'ok',
    Map<String, Object?> schedule = const {},
  }) async {
    final transport = _discardTransport;
    if (!isEnabled || isIngestDisabled || transport == null || slug.isEmpty) {
      return false;
    }
    try {
      await transport.checkIn(slug, {
        'status': status,
        for (final entry in schedule.entries)
          if (entry.value != null && entry.value != '') entry.key: entry.value,
      });
      return true;
    } catch (e) {
      developer.log('[Talaria] check-in failed (ignored): $e', name: 'talaria');
      return false;
    }
  }

  /// Runs [job], then checks in ok or error with its duration. The job's own
  /// error is rethrown.
  Future<T> withMonitor<T>(
    String slug,
    FutureOr<T> Function() job, {
    Map<String, Object?> schedule = const {},
  }) async {
    final watch = Stopwatch()..start();
    try {
      final result = await job();
      await checkIn(slug, schedule: {
        ...schedule,
        'durationSeconds': watch.elapsedMilliseconds / 1000,
      });
      return result;
    } catch (_) {
      await checkIn(slug, status: 'error', schedule: {
        ...schedule,
        'durationSeconds': watch.elapsedMilliseconds / 1000,
      });
      rethrow;
    }
  }

  /// Sends everything buffered now: events, spans, analytics and discard
  /// counts. Spans also go out on their own in batches (see
  /// the internal span batch size and flush interval),
  /// so long-running servers don't need to call this per request.
  ///
  /// Never throws: transport faults are logged, rate-limited (D19).
  Future<void> flush() => _safely('flush', () async {
        await _runBeforeFlush();
        await _queue.flush(finalAttempt: true);
        await _spanQueue.flush();
        await _analyticsQueue.flush(finalAttempt: true);
        await _flushDiscards();
      });

  /// The periodic tick. Spans are left to their own batch schedule.
  Future<void> _timedFlush() => _safely('flush', () async {
        await _runBeforeFlush();
        await _queue.flush();
        await _analyticsQueue.flush();
        await _flushDiscards();
      });

  Future<void> _runBeforeFlush() async {
    for (final hook in List<Future<void> Function()>.from(_beforeFlush)) {
      await hook();
    }
  }

  /// Finished spans waiting to export.
  int spanQueueSize() => _spanQueue.count;

  /// Never throws (D19).
  Future<void> close() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    _policyTimer?.cancel();
    _policyTimer = null;
    if (_disabledAtInit) {
      _closed = true;
      return;
    }
    try {
      flags.close();
      tracer.finishAll();
      // Shutdown sends go uncompressed (no gzip while the app is closing).
      _ownedHttp?.beginFinalFlush();
      await flush();
      // Anything still held behind a backoff pause is dropped and counted.
      // No span timer is left armed, and nothing exports after the HTTP
      // client is closed.
      await _queue.close();
      await _spanQueue.close();
      await _analyticsQueue.close();
      await _flushDiscards();
    } catch (e) {
      FailSafe.logRateLimited('flush', '[Talaria] close failed (ignored): $e');
    } finally {
      _closed = true;
      _zoneIntegration?.unregister();
      _ownedHttp?.close();
    }
  }

  int queueSize() => _queue.count;

  Span? _spanForCapture() {
    final sessionId = SpanScope.currentSessionId;
    if (sessionId != null) {
      final bound = SpanScope.forSession(sessionId);
      if (bound != null && bound.isRecording) {
        return bound;
      }
    }
    final zone = SpanScope.zoneStack();
    if (zone != null) {
      for (var i = zone.length - 1; i >= 0; i--) {
        final span = zone[i];
        if (span.isRecording) {
          return span;
        }
      }
      // A server Zone must not borrow the process-wide span stack.
      return null;
    }
    return tracer.currentSpan;
  }

  static final Map<String, ({int fetchedAt, Map<String, Object?> document})>
      _policyCache = {};

  /// Test-only. Policy cache is process-wide so tests do not share documents.
  static void clearPolicyCache() => _policyCache.clear();

  Future<void> _bootstrapPolicy(HttpTransport transport) async {
    final key = _options.apiKey.hashCode.toRadixString(16);
    final cached = _policyCache[key];
    final now = DateTime.now().millisecondsSinceEpoch;
    if (cached != null) {
      _applyPolicyDocument(cached.document);
      transport.applyCapabilities(cached.document['capabilities']);
      final ttlMs = _ttlMs(cached.document);
      if (now - cached.fetchedAt < ttlMs) {
        _schedulePolicyRefresh(transport, ttlMs - (now - cached.fetchedAt));
        return;
      }
    }
    await _refreshPolicy(transport);
  }

  Future<void> _refreshPolicy(HttpTransport transport) async {
    if (_closed) {
      return;
    }
    final key = _options.apiKey.hashCode.toRadixString(16);
    final cached = _policyCache[key];
    try {
      final document = await transport.fetchSdkConfig(
        revision: cached?.document['revision'] as String?,
        platform: platformOverride ?? _options.platform,
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      transport.applyCapabilities(document['capabilities']);
      if (document['unchanged'] == true && cached != null) {
        _policyCache[key] = (fetchedAt: now, document: cached.document);
        _schedulePolicyRefresh(transport, _ttlMs(cached.document));
        return;
      }
      _applyPolicyDocument(document);
      _policyCache[key] = (fetchedAt: now, document: document);
      _schedulePolicyRefresh(transport, _ttlMs(document));
    } on TransportException catch (e) {
      // Honour Retry-After on a rate-limited getConfig; never under 60 s.
      _schedulePolicyRefresh(
        transport,
        e.retryAfter?.inMilliseconds ?? 60 * 1000,
      );
    } catch (_) {
      _schedulePolicyRefresh(transport, 60 * 1000);
    }
  }

  void _applyPolicyDocument(Map<String, Object?> document) {
    _options.applySdkDocument(document);
    _applyIngestBlock(document['ingestBlock']);
    if (_options.enableAnalytics) {
      analytics.optIn();
    } else {
      analytics.optOut();
    }
    final ttlSeconds = ((document['ttlSeconds'] as num?)?.toInt() ?? 300).clamp(
      60,
      3600,
    );
    flags.onPolicyUpdated(pollInterval: Duration(seconds: ttlSeconds));
  }

  void _schedulePolicyRefresh(HttpTransport transport, int delayMs) {
    _policyTimer?.cancel();
    if (_closed) {
      return;
    }
    final wait = delayMs.clamp(60 * 1000, 60 * 60 * 1000);
    _policyTimer = Timer(Duration(milliseconds: wait), () {
      unawaited(_refreshPolicy(transport));
    });
  }

  static int _ttlMs(Map<String, Object?> document) {
    return (((document['ttlSeconds'] as num?)?.toInt() ?? 300).clamp(
          60,
          3600,
        )) *
        1000;
  }

  void _recordDiscard(String signal, String reason, [int count = 1]) {
    if (_closed || isIngestDisabled) {
      return;
    }
    _discards.record(signal: signal, reason: reason, count: count);
  }

  /// Discard telemetry is best effort and never reports on itself: a failed
  /// or rate-limited report is kept for the next try (or dropped), with no
  /// `onTransportError`, no event, no span and no discard row of its own.
  Future<void> _flushDiscards() async {
    if (_discards.isEmpty || isIngestDisabled || _discardsBackoff.isPaused) {
      return;
    }
    final transport = _discardTransport;
    if (transport == null) {
      return;
    }
    final rows = _discards.drain();
    if (rows.isEmpty) {
      return;
    }
    try {
      await transport.reportDiscards(rows);
      _discardsBackoff.onSuccess();
      return;
    } on TransportException catch (e) {
      _discardsBackoff.onFailure(e);
    } catch (e) {
      _discardsBackoff.onFailure(TransportException('$e', cause: e));
    }
    for (final row in rows) {
      _discards.record(
        signal: row.signal,
        reason: row.reason,
        count: row.count,
      );
    }
  }

  void _applyIngestBlock(Object? raw) {
    if (raw is! Map) return;
    final state = raw['state'];
    if (state == 'ok') {
      _clearIngestBlock();
      return;
    }
    if (state != 'blocked') return;
    final seconds = IngestProblemCode.clampRetryAfter(
      (raw['retryAfterSeconds'] as num?)?.toInt(),
    );
    final reason = raw['reason'] is String ? raw['reason'] as String : null;
    _pauseAllForIngestBlock(Duration(seconds: seconds), reason);
  }

  void _pauseAllForIngestBlock(Duration wait, String? reason) {
    _ingestBlockReason = reason;
    for (final backoff in [
      _eventsBackoff,
      _spansBackoff,
      _analyticsBackoff,
      _discardsBackoff,
      _heatmapsBackoff,
      _flagsBackoff,
    ]) {
      backoff.pauseForIngestBlock(wait);
    }
    if (_loggedIngestBlock) return;
    _loggedIngestBlock = true;
    final suffix = reason == null || reason.isEmpty ? '' : ' ($reason)';
    FailSafe.logRateLimited(
      'ingest_blocked',
      '[Talaria] Ingest is blocked$suffix; backing off for ${wait.inSeconds}s',
    );
  }

  void _clearIngestBlock() {
    _ingestBlockReason = null;
    _loggedIngestBlock = false;
    for (final backoff in [
      _eventsBackoff,
      _spansBackoff,
      _analyticsBackoff,
      _discardsBackoff,
      _heatmapsBackoff,
      _flagsBackoff,
    ]) {
      backoff.clearIngestBlock();
    }
  }

  /// A 402 names the exhausted meter; pause the signals it covers. The
  /// server calls the span meter `transactions`.
  void _pauseNamedMeter(TransportException error) {
    switch (error.meter) {
      case 'events':
        _eventsBackoff.pauseForQuota(error);
      case 'spans' || 'transactions':
        _spansBackoff.pauseForQuota(error);
      case 'analytics':
        _analyticsBackoff.pauseForQuota(error);
    }
  }

  void _handleTransportError(TransportException error, IngestSignal signal) {
    if (error.isIngestBlocked) {
      _pauseAllForIngestBlock(
        Duration(
            seconds:
                IngestProblemCode.clampRetryAfter(error.retryAfter?.inSeconds)),
        error.reason,
      );
      return;
    }
    if (error.isQuotaExceeded) {
      // The refusing queue pauses itself; also pause the meter it names.
      _pauseNamedMeter(error);
      return;
    }
    final parsed = IngestError(
      code: error.code,
      className: error.className,
      message: error.bodyMessage ?? error.message,
      retry: error.retry,
    );
    if (!parsed.isPermanent) {
      return;
    }
    final signalOff = parsed.disabledSignal;
    if (signalOff == 'spans') {
      _spansDisabled = true;
      return;
    }
    if (signalOff == 'analytics') {
      _analyticsDisabled = true;
      return;
    }
    if (signalOff == 'events') {
      _eventsDisabled = true;
      return;
    }
    if (parsed.isScopeOnly) {
      switch (signal) {
        case IngestSignal.events:
          _eventsDisabled = true;
        case IngestSignal.spans:
          _spansDisabled = true;
        case IngestSignal.replay:
          _eventsDisabled = true;
          _spansDisabled = true;
        case IngestSignal.analytics:
          _analyticsDisabled = true;
      }
    } else {
      _eventsDisabled = true;
      _spansDisabled = true;
      _analyticsDisabled = true;
    }
    if (!_loggedIngestDisable) {
      _loggedIngestDisable = true;
      developer.log(
        '[Talaria] ingest disabled after permanent client error: ${error.message}',
        name: 'talaria',
      );
    }
  }

  Future<void> _captureExceptionInternal(
    Object error, {
    StackTrace? stackTrace,
    CaptureContext? context,
    required bool respectMinLevel,
  }) async {
    if (_closed) {
      return;
    }
    if (_eventsDisabled || _options.eventsPaused) {
      _recordDiscard(DiscardSignal.events, DiscardReason.signalDisabled);
      return;
    }
    if (respectMinLevel && !SeverityLevel.error.atLeast(_minLevel)) {
      return;
    }
    if (shouldDropEvent(
      message: ExceptionPayloadBuilder.messageOf(error),
      stackTrace: (stackTrace ?? StackTrace.current).toString(),
      ignoreErrors: _options.ignoreErrors,
      ignoreUrls: _options.ignoreUrls,
    )) {
      return;
    }
    if (!_options.shouldSample()) {
      _recordDiscard(DiscardSignal.events, DiscardReason.sampleRate);
      return;
    }

    final st = stackTrace ?? StackTrace.current;
    final platform = platformOverride ?? _options.platform;
    final exceptionPayload = ExceptionPayloadBuilder.fromError(
      error,
      st,
      mechanism: context?.mechanism,
      framePlatform: platform == 'flutter' ? 'flutter' : 'dart',
    );

    final extra = <String, Object?>{..._globalExtra, ...?context?.extra};

    _enqueueBuilt(
      message: ExceptionPayloadBuilder.messageOf(error).trim().isEmpty
          ? ExceptionPayloadBuilder.typeName(error)
          : ExceptionPayloadBuilder.messageOf(error),
      level: SeverityLevel.error,
      title: context?.title ?? ExceptionPayloadBuilder.shortName(error),
      stackTrace: st.toString(),
      context: CaptureContext(
        tags: context?.tags,
        extra: extra,
        userId: context?.userId,
      ),
      exception: exceptionPayload,
      platform: platform,
      originalContext: context,
    );
  }

  Future<void> _captureMessageInternal(
    String message, {
    required Object level,
    CaptureContext? context,
    required bool respectMinLevel,
  }) async {
    if (_closed) {
      return;
    }
    if (_eventsDisabled || _options.eventsPaused) {
      _recordDiscard(DiscardSignal.events, DiscardReason.signalDisabled);
      return;
    }

    final severity = SeverityLevel.tryFromMixed(level) ?? SeverityLevel.info;
    if (respectMinLevel && !severity.atLeast(_minLevel)) {
      return;
    }
    if (shouldDropEvent(
      message: message,
      ignoreErrors: _options.ignoreErrors,
      ignoreUrls: _options.ignoreUrls,
    )) {
      return;
    }
    if (!_options.shouldSample()) {
      _recordDiscard(DiscardSignal.events, DiscardReason.sampleRate);
      return;
    }

    final extra = <String, Object?>{..._globalExtra, ...?context?.extra};

    _enqueueBuilt(
      message: message,
      level: severity,
      title: context?.title,
      stackTrace: null,
      context: CaptureContext(
        tags: context?.tags,
        extra: extra,
        userId: context?.userId,
      ),
      originalContext: context,
    );
  }

  // Deliberately synchronous: it never awaits. As an `async` method with
  // eight named parameters and ~130 temporaries, minified dart2js (-O2+, as
  // used by `flutter build web --release`) renamed the `exception` parameter
  // to an undeclared identifier, so every web capture threw
  // `ReferenceError: <name> is not defined` instead of enqueueing. Guarded
  // by test/dart2js_capture_test.dart.
  void _enqueueBuilt({
    required String message,
    required SeverityLevel level,
    String? title,
    String? stackTrace,
    required CaptureContext context,
    Map<String, Object?>? exception,
    String? platform,
    CaptureContext? originalContext,
  }) {
    if (_eventsDisabled || _options.eventsPaused) {
      _recordDiscard(DiscardSignal.events, DiscardReason.signalDisabled);
      return;
    }
    final runtime = RuntimeContext.collect(
      runtime: (platformOverride ?? _options.platform) == 'flutter'
          ? 'dart'
          : 'dart',
    );
    final runtimeTags = TalariaOptions.normalizeTags(
      Map<String, Object?>.from(runtime['tags'] as Map? ?? const {}),
    );
    final runtimeExtra = Map<String, Object?>.from(
      runtime['extra'] as Map? ?? const {},
    );

    var tags = <String, String>{
      ...runtimeTags,
      ..._globalTags,
      ...flags.stampTags(),
    };
    var extra = <String, Object?>{...runtimeExtra, ...?context.extra};
    var url = runtime['url'] as String?;
    var requestId = runtime['requestId'] as String?;

    var bag = <String, Object?>{
      'tags': tags,
      'extra': extra,
      'url': url,
      'requestId': requestId,
    };
    for (final processor in _processors) {
      try {
        final result = processor(bag);
        bag = result;
        final resultTags = result['tags'];
        if (resultTags is Map) {
          tags = TalariaOptions.normalizeTags(
            Map<String, Object?>.from(resultTags),
          );
        }
        final resultExtra = result['extra'];
        if (resultExtra is Map) {
          extra = Map<String, Object?>.from(resultExtra);
        }
        final resultUrl = result['url'];
        if (resultUrl is String) {
          url = resultUrl.isEmpty ? null : resultUrl;
        }
        final resultRequestId = result['requestId'];
        if (resultRequestId is String) {
          requestId = resultRequestId.isEmpty ? null : resultRequestId;
        }
      } catch (e, st) {
        developer.log(
          '[Talaria] processor failed: $e',
          name: 'talaria',
          error: e,
          stackTrace: st,
        );
      }
    }

    tags = {...tags, ...?context.tags};

    var userId = context.userId;
    if (userId == null || userId.isEmpty) {
      userId = RuntimeContext.userId ??
          _globalUserId ??
          userIdFromSpan(_spanForCapture());
    }

    var outMessage = message;
    var outLevel = level;
    var outTitle = title;
    var outTags = tags;
    var outExtra = extra;
    var outUserId = userId;
    var outException = exception;

    final beforeSend = _beforeSend;
    if (beforeSend != null) {
      try {
        final eventBag = BeforeSendEvent(
          message: outMessage,
          level: outLevel,
          title: outTitle,
          tags: outTags,
          extra: outExtra,
          userId: outUserId,
          exception: outException,
        );
        final result = beforeSend(
          eventBag,
          BeforeSendHint(
            originalContext: originalContext,
            isException: exception != null,
          ),
        );
        if (result == null) {
          return;
        }
        outMessage = result.message;
        outLevel = result.level;
        outTitle = result.title;
        outTags = result.tags;
        outExtra = result.extra;
        outUserId = result.userId;
        outException = result.exception;
      } catch (e, st) {
        developer.log(
          '[Talaria] beforeSend failed: $e',
          name: 'talaria',
          error: e,
          stackTrace: st,
        );
        return;
      }
    }

    final isError = outException != null ||
        outLevel == SeverityLevel.error ||
        outLevel == SeverityLevel.fatal;

    String? traceId;
    String? spanId;
    List<Map<String, Object?>>? breadcrumbs;
    if (isError) {
      tracer.markErrorInScope(message: outMessage);
      final span = _spanForCapture();
      if (span != null && span.isRecording) {
        traceId = span.traceId;
        spanId = span.spanId;
      }
      final trail = _breadcrumbsForCapture();
      if (trail.isNotEmpty) {
        breadcrumbs = [for (final b in trail) b.toWire()];
      }
    }

    _identity.touch();
    final event = Event(
      message: outMessage,
      level: outLevel,
      eventType: outLevel.toEventType(),
      title: outTitle,
      stackTrace: stackTrace,
      release: _options.release,
      serviceName: _serviceName,
      serviceVersion: _serviceVersion,
      commitSha: _options.commitSha,
      releaseRefKind: _options.releaseRefKind,
      userId: outUserId,
      anonymousId: _identity.anonymousId,
      sessionId: _identity.sessionId,
      requestId: requestId,
      url: url,
      tags: outTags.isEmpty ? null : outTags,
      extraJson: RuntimeContext.encodeExtraJson(outExtra),
      timestamp: RuntimeContext.isoTimestamp(),
      exception: outException,
      platform: platform ?? platformOverride ?? _options.platform,
      traceId: traceId,
      spanId: spanId,
      breadcrumbs: breadcrumbs,
      userAgent: RuntimeContext.userAgent,
    );

    _queue.enqueue(event);
  }

  List<Breadcrumb> _breadcrumbsForCapture() {
    final scoped = BreadcrumbScope.current();
    if (scoped != null) {
      return scoped.snapshot();
    }
    // Server request Zones and session bindings must not attach crumbs
    // collected on the process-wide buffer.
    if (SpanScope.zoneStack() != null || SpanScope.currentSessionId != null) {
      return const [];
    }
    return _breadcrumbs.snapshot();
  }

  /// OTel service.name (K-1): option, TALARIA_SERVICE_NAME,
  /// OTEL_SERVICE_NAME, then the runtime. `tags.service` is a plain tag.
  String get _serviceName =>
      normalizeServiceField(_options.serviceName) ??
      normalizeServiceField(ReleaseIdentity.resolveServiceName()) ??
      (_options.platform == 'flutter' || platformOverride == 'flutter'
          ? 'flutter'
          : 'dart');

  /// OTel service.version: option, TALARIA_SERVICE_VERSION, then the release.
  String? get _serviceVersion =>
      normalizeServiceField(_options.serviceVersion) ??
      normalizeServiceField(ReleaseIdentity.resolveServiceVersion()) ??
      normalizeServiceField(_options.release);

  SpanEnrichment _spanEnrichment() {
    final service = _serviceName;
    final version = _serviceVersion;
    _identity.touch();
    return SpanEnrichment(
      release: _options.release,
      userId: _globalUserId ?? userIdFromSpan(tracer.currentSpan),
      anonymousId: _identity.anonymousId,
      sessionId: _identity.sessionId,
      requestId: currentRequestId,
      resource: {
        'service.name': service,
        if (version != null) 'service.version': version,
        ...flags.stampTags(),
      },
    );
  }
}
