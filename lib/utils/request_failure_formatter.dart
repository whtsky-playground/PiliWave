/// Formats request failures without exposing URL credentials or request data.
///
/// Only the HTTP status (when available), host, and path are included. Query
/// parameters, fragments, headers, cookies, and response bodies are omitted.
String formatSanitizedRequestFailure({
  required int? statusCode,
  required Uri uri,
}) {
  final status = statusCode != null && statusCode > 0
      ? 'HTTP $statusCode'
      : '请求失败';
  final path = uri.path.isEmpty ? '/' : uri.path;
  final endpoint = uri.host.isEmpty ? path : '${uri.host}$path';
  return '$status · $endpoint';
}
