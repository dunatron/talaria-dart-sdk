import 'dart:convert';

import '../event.dart';
import '../identity/storage.dart';

/// Bounded store for events that could not be sent because the device was
/// offline (C28). Kept in [TalariaStorage] (shared preferences on Flutter),
/// so a crash report captured offline is sent on the next launch. Holds at
/// most [maxEvents] (newest win) and drops entries older than [maxAge].
class OfflineEventStore {
  OfflineEventStore(
    this._storage, {
    this.maxEvents = 100,
    this.maxAge = const Duration(hours: 24),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  static const storageKey = 'talaria.offline_events.v1';

  final TalariaStorage _storage;
  final int maxEvents;
  final Duration maxAge;
  final DateTime Function() _clock;

  /// Adds [events]; never throws.
  Future<void> save(List<Event> events) async {
    if (events.isEmpty || maxEvents <= 0) return;
    try {
      final now = _clock().toUtc().toIso8601String();
      final entries = [
        ..._read(),
        for (final event in events) {'savedAt': now, 'event': event.toWire()},
      ];
      final kept = entries.length > maxEvents
          ? entries.sublist(entries.length - maxEvents)
          : entries;
      await _storage.write(storageKey, jsonEncode(kept));
    } catch (_) {
      // Storage is best effort.
    }
  }

  /// Removes and returns the stored events that are still fresh; never throws.
  Future<List<Event>> take() async {
    try {
      final entries = _read();
      if (entries.isEmpty) return const [];
      await _storage.delete(storageKey);
      final cutoff = _clock().toUtc().subtract(maxAge);
      final out = <Event>[];
      for (final entry in entries) {
        final savedAt = DateTime.tryParse('${entry['savedAt']}');
        final wire = entry['event'];
        if (savedAt == null || savedAt.isBefore(cutoff) || wire is! Map) {
          continue;
        }
        final event = Event.tryFromWire(Map<String, Object?>.from(wire));
        if (event != null) out.add(event);
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  List<Map<String, Object?>> _read() {
    final raw = _storage.read(storageKey);
    if (raw == null || raw.isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return [
      for (final item in decoded)
        if (item is Map) Map<String, Object?>.from(item),
    ];
  }
}
