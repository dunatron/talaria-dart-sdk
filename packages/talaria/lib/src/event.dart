import 'scrub.dart';
import 'sdk_info.dart';
import 'service_field.dart';
import 'severity.dart';

/// In-memory event (log or exception) ready to serialize as plain JSON.
class Event {
  Event({
    required this.message,
    required this.level,
    this.eventType,
    this.title,
    this.stackTrace,
    this.release,
    this.commitSha,
    this.releaseRefKind,
    this.userId,
    this.anonymousId,
    this.sessionId,
    this.requestId,
    this.url,
    this.tags,
    this.extraJson,
    this.timestamp,
    this.exception,
    this.platform,
    this.traceId,
    this.spanId,
    this.breadcrumbs,
    this.userAgent,
    this.serviceName,
    this.serviceVersion,
  }) {
    if (message.trim().isEmpty) {
      throw ArgumentError('Event message must not be empty.');
    }
  }

  final String message;
  final SeverityLevel level;
  final String? eventType;
  final String? title;
  final String? stackTrace;
  final String? release;
  final String? commitSha;
  final String? releaseRefKind;
  final String? userId;
  final String? anonymousId;
  final String? sessionId;
  final String? requestId;
  final String? url;
  final Map<String, String>? tags;
  final String? extraJson;
  final String? timestamp;
  final Map<String, Object?>? exception;
  final String? platform;
  final String? traceId;
  final String? spanId;
  final List<Map<String, Object?>>? breadcrumbs;
  final String? userAgent;

  /// OTel `service.name`, sent top-level as `serviceName` (K-1).
  final String? serviceName;

  /// OTel `service.version`, sent top-level as `serviceVersion`.
  final String? serviceVersion;

  /// Rebuilds an event from [toWire] output (the offline store). Null when
  /// the map is not a valid event.
  static Event? tryFromWire(Map<String, Object?> wire) {
    try {
      String? str(String key) {
        final value = wire[key];
        return value is String && value.isNotEmpty ? value : null;
      }

      final level = SeverityLevel.tryFromMixed(wire['level'] ?? 'error') ??
          SeverityLevel.error;
      final tags = wire['tags'];
      final exception = wire['exception'];
      final crumbs = wire['breadcrumbs'];
      return Event(
        message: '${wire['message']}',
        level: level,
        eventType: str('eventType'),
        title: str('title'),
        stackTrace: str('stackTrace'),
        release: str('release'),
        commitSha: str('commitSha'),
        releaseRefKind: str('releaseRefKind'),
        userId: str('userId'),
        anonymousId: str('anonymousId'),
        sessionId: str('sessionId'),
        requestId: str('requestId'),
        url: str('url'),
        tags: tags is Map
            ? {for (final e in tags.entries) '${e.key}': '${e.value}'}
            : null,
        extraJson: str('extraJson'),
        timestamp: str('timestamp'),
        exception:
            exception is Map ? Map<String, Object?>.from(exception) : null,
        platform: str('platform'),
        traceId: str('traceId'),
        spanId: str('spanId'),
        breadcrumbs: crumbs is List
            ? [
                for (final c in crumbs)
                  if (c is Map) Map<String, Object?>.from(c),
              ]
            : null,
        userAgent: str('userAgent'),
        serviceName: str('serviceName'),
        serviceVersion: str('serviceVersion'),
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, Object?> toWire() {
    final wire = <String, Object?>{
      'message': message,
      'level': level.wireValue,
      'eventType': eventType ?? level.toEventType(),
    };

    void put(String key, Object? value) {
      if (value == null) {
        return;
      }
      if (value is String && value.isEmpty) {
        return;
      }
      if (value is Map && value.isEmpty) {
        return;
      }
      wire[key] = value;
    }

    put('title', title);
    put('stackTrace', stackTrace);
    put('exception', exception);
    put('platform', platform);
    put('sdkVersion', talariaSdkVersion);
    put('release', release);
    put('serviceName', normalizeServiceField(serviceName));
    put('serviceVersion', normalizeServiceField(serviceVersion));
    put('commitSha', commitSha);
    put('releaseRefKind', releaseRefKind);
    put('userId', userId);
    put('anonymousId', anonymousId);
    put('sessionId', sessionId);
    put('requestId', requestId);
    put('url', url);
    put('tags', tags == null ? null : Scrubber.scrubTags(tags!));
    put('extraJson', extraJson == null ? null : Scrubber.scrubJson(extraJson!));
    put('timestamp', timestamp);
    put('traceId', traceId);
    put('spanId', spanId);
    put('breadcrumbs',
        breadcrumbs == null ? null : Scrubber.scrub(breadcrumbs));
    put('userAgent', userAgent);

    return wire;
  }
}
