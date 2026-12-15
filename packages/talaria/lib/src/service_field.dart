/// OTel `service.name` / `service.version` for event and analytics ingest
/// (K-1). The server accepts `^[A-Za-z0-9][A-Za-z0-9._+@-]{0,127}$` and
/// rejects the event otherwise, so the SDK cleans the value instead: trimmed,
/// other characters become `-`, leading separators dropped, max 128. Null
/// when nothing is left (the field is not sent).
String? normalizeServiceField(String? raw) {
  if (raw == null) return null;
  var cleaned = raw
      .trim()
      .replaceAll(RegExp(r'[^A-Za-z0-9._+@-]+'), '-')
      .replaceFirst(RegExp(r'^[^A-Za-z0-9]+'), '');
  if (cleaned.length > 128) cleaned = cleaned.substring(0, 128);
  return cleaned.isEmpty ? null : cleaned;
}
