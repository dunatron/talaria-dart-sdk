import 'dart:convert';

/// Default key-name scrubber (C30). Values under credential-like keys in
/// tags, extra and breadcrumb data become `[Filtered]` before an event is
/// sent. Always on; add key names with the `scrubFields` option, or change
/// events further with `beforeSend`.
abstract final class Scrubber {
  static const filtered = '[Filtered]';

  static const _sensitiveSuffixes = [
    'password',
    'passwd',
    'pwd',
    'secret',
    'token',
    'apikey',
    'authorization',
    'auth',
    'cookie',
    'creditcard',
    'cardnumber',
    'cvv',
    'cvc',
    'ssn',
    'privatekey',
  ];

  static final _separators = RegExp('[^a-z0-9]');

  /// True when [key] names a credential or card field (case and separators
  /// ignored).
  static bool isSensitiveKey(String key) {
    final normalized = key.toLowerCase().replaceAll(_separators, '');
    if (normalized.isEmpty) return false;
    return _sensitiveSuffixes.any(normalized.endsWith) ||
        _extraSuffixes.any(normalized.endsWith);
  }

  static List<String> _extraSuffixes = const [];

  /// Extra key names (the `scrubFields` option), matched like the defaults:
  /// case and separators ignored, suffix match. Replaces the previous list.
  static void setExtraFields(Iterable<Object?> fields) {
    _extraSuffixes = List.unmodifiable([
      for (final field in fields)
        if (field is String)
          if (field.toLowerCase().replaceAll(_separators, '') case final n
              when n.isNotEmpty)
            n,
    ]);
  }

  /// A copy of [value] with sensitive keys filtered (maps and lists, 8 deep).
  static Object? scrub(Object? value, [int depth = 0]) {
    if (depth > 8) return value;
    if (value is Map) {
      return {
        for (final entry in value.entries)
          entry.key: entry.key is String &&
                  isSensitiveKey(entry.key as String) &&
                  entry.value != null &&
                  entry.value != ''
              ? filtered
              : scrub(entry.value, depth + 1),
      };
    }
    if (value is List) {
      return [for (final item in value) scrub(item, depth + 1)];
    }
    return value;
  }

  /// [scrub] for a map of string tags.
  static Map<String, String> scrubTags(Map<String, String> tags) => {
        for (final entry in tags.entries)
          entry.key: isSensitiveKey(entry.key) && entry.value.isNotEmpty
              ? filtered
              : entry.value,
      };

  /// Scrubs a JSON object string; returns [json] when it is not JSON or
  /// nothing matched.
  static String scrubJson(String json) {
    Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      return json;
    }
    final scrubbed = scrub(decoded);
    final encoded = jsonEncode(scrubbed);
    return encoded == jsonEncode(decoded) ? json : encoded;
  }
}
