import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/services/btr_proxy/range_planner.dart';

/// Android online-VOD loopback proxy using ordered concurrent HTTP ranges.
///
/// Live streams, local files, and the offline download service never call this
/// class. Each piece is length-checked before it is emitted, so a failed worker
/// cannot create a hole or duplicate bytes in the downstream response.
final class BtrProxyService {
  BtrProxyService._({
    this.allowLocalOrigins = false,
    this.bodyTimeout = const Duration(seconds: 15),
  });

  /// Creates an isolated proxy for loopback HTTP-server tests.
  BtrProxyService.forTesting({
    this.allowLocalOrigins = true,
    this.bodyTimeout = const Duration(seconds: 2),
  });

  static final instance = BtrProxyService._();

  final bool allowLocalOrigins;
  final Duration bodyTimeout;

  HttpServer? _server;
  Future<int>? _starting;
  Timer? _stopTimer;
  final Set<HttpClientRequest> _upstreamRequests = {};
  final Set<HttpClient> _upstreamClients = {};
  final Map<String, _BtrCapability> _capabilities = {};
  final Random _secureRandom = Random.secure();
  int _generation = 0;

  int? get port => _server?.port;

  Future<int> ensureStarted() {
    _stopTimer?.cancel();
    final current = _server;
    if (current != null) return Future.value(current.port);
    return _starting ??= _start();
  }

  Future<int> _start() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      server.listen(_handle, onError: (_) {});
      return server.port;
    } finally {
      _starting = null;
    }
  }

  String proxyUrl(String origin, {int concurrency = 8}) {
    final activePort = port;
    if (activePort == null) throw StateError('BTR proxy is not running');
    final uri = Uri.parse(origin);
    if (!_isAllowedOrigin(uri)) {
      throw const FormatException('BTR origin must be a public HTTP(S) host');
    }
    final threads = concurrency.clamp(2, 16).toInt();
    final token = base64Url
        .encode(List<int>.generate(32, (_) => _secureRandom.nextInt(256)))
        .replaceAll('=', '');
    if (_capabilities.length >= 32) _capabilities.remove(_capabilities.keys.first);
    _capabilities[token] = _BtrCapability(uri, threads);
    return 'http://127.0.0.1:$activePort/media?token=$token';
  }

  bool _isAllowedOrigin(Uri uri) {
    if ((uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    if (allowLocalOrigins) return true;
    final host = uri.host.toLowerCase();
    if (InternetAddress.tryParse(host) != null ||
        host == 'localhost' ||
        host.endsWith('.localhost') ||
        host == 'local' ||
        host.endsWith('.local')) {
      return false;
    }
    return true;
  }

  void cancelActive() {
    _generation++;
    for (final request in List<HttpClientRequest>.of(_upstreamRequests)) {
      request.abort(const BtrCancelledException());
    }
    _upstreamRequests.clear();
    for (final client in List<HttpClient>.of(_upstreamClients)) {
      client.close(force: true);
    }
    _upstreamClients.clear();
  }

  void scheduleStop() {
    _stopTimer?.cancel();
    _stopTimer = Timer(const Duration(seconds: 5), stop);
  }

  Future<void> stop() async {
    _stopTimer?.cancel();
    _stopTimer = null;
    cancelActive();
    _capabilities.clear();
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.uri.path != '/media' ||
        (request.method != 'GET' && request.method != 'HEAD')) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final token = request.uri.queryParameters['token'];
    final capability = token == null ? null : _capabilities[token];
    if (capability == null) {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
      return;
    }
    try {
      await _serve(request, capability.origin, capability.concurrency);
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.badGateway;
      } catch (_) {}
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _serve(HttpRequest downstream, Uri origin, int concurrency) async {
    final probe = await _probe(origin);
    if (probe == null || !probe.acceptsRanges) {
      await _passthrough(downstream, origin);
      return;
    }
    final rangeHeader = downstream.headers.value(HttpHeaders.rangeHeader);
    final range = BtrRangePlanner.parse(rangeHeader, probe.totalLength);
    if (range == null) {
      downstream.response
        ..statusCode = HttpStatus.requestedRangeNotSatisfiable
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */${probe.totalLength}');
      await downstream.response.close();
      return;
    }

    final partial = rangeHeader != null;
    void prepareResponse() {
      downstream.response
        ..statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok
        ..headers.contentLength = range.length
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (partial) {
        downstream.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${range.start}-${range.end}/${probe.totalLength}',
        );
      }
      if (probe.contentType != null) {
        downstream.response.headers.set(
          HttpHeaders.contentTypeHeader,
          probe.contentType!,
        );
      }
    }
    if (downstream.method == 'HEAD') {
      prepareResponse();
      await downstream.response.close();
      return;
    }

    final generation = _generation;
    final pieces = BtrRangePlanner.split(range);
    var responsePrepared = false;
    for (var offset = 0; offset < pieces.length; offset += concurrency) {
      if (generation != _generation) throw const BtrCancelledException();
      final end = (offset + concurrency).clamp(offset, pieces.length).toInt();
      final batch = pieces.sublist(offset, end);
      final List<Uint8List> bytes;
      try {
        bytes = await _fetchBatch(
          origin,
          batch,
          generation,
          probe.totalLength,
        );
      } on BtrCancelledException {
        rethrow;
      } catch (_) {
        if (!responsePrepared) {
          await _passthrough(downstream, origin);
          return;
        }
        rethrow;
      }
      if (!responsePrepared) {
        prepareResponse();
        responsePrepared = true;
      }
      for (final chunk in bytes) {
        if (generation != _generation) throw const BtrCancelledException();
        downstream.response.add(chunk);
      }
      await downstream.response.flush();
    }
    await downstream.response.close();
  }

  Future<_BtrProbe?> _probe(Uri uri) async {
    _TrackedResponse? result;
    try {
      result = await _request(uri, const BtrByteRange(0, 0));
      final response = result.response;
      if (response.statusCode == HttpStatus.partialContent) {
        final contentRange = _parseContentRange(
          response.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (contentRange == null ||
            contentRange.start != 0 ||
            contentRange.end != 0 ||
            contentRange.total <= 0) {
          throw const HttpException('Invalid probe Content-Range');
        }
        final bytes = await _readExact(
          response,
          expectedLength: 1,
          generation: _generation,
        );
        if (bytes.length != 1) throw const HttpException('Invalid probe length');
        return _BtrProbe(
          contentRange.total,
          true,
          response.headers.value(HttpHeaders.contentTypeHeader),
        );
      }
      final total = response.contentLength;
      return total > 0
          ? _BtrProbe(
              total,
              response.statusCode == HttpStatus.partialContent,
              response.headers.value(HttpHeaders.contentTypeHeader),
            )
          : null;
    } finally {
      if (result != null) {
        _upstreamClients.remove(result.client);
        result.client.close(force: true);
      }
    }
  }

  Future<List<Uint8List>> _fetchBatch(
    Uri uri,
    List<BtrByteRange> pieces,
    int generation,
    int totalLength,
  ) async {
    try {
      return await Future.wait(
        pieces.map(
          (piece) => _fetchPiece(uri, piece, generation, totalLength),
        ),
      );
    } catch (_) {
      if (generation != _generation) rethrow;
      // Fail open to one ordinary Range connection at a time. The batch has
      // not been emitted yet, so re-fetching it cannot duplicate bytes.
      final sequential = <Uint8List>[];
      for (final piece in pieces) {
        sequential.add(
          await _fetchPiece(uri, piece, generation, totalLength),
        );
      }
      return sequential;
    }
  }

  Future<Uint8List> _fetchPiece(
    Uri uri,
    BtrByteRange piece,
    int generation,
    int totalLength,
  ) async {
    final result = await _request(uri, piece);
    final response = result.response;
    try {
      if (response.statusCode != HttpStatus.partialContent) {
        throw HttpException('Upstream rejected Range with ${response.statusCode}');
      }
      final contentRange = _parseContentRange(
        response.headers.value(HttpHeaders.contentRangeHeader),
      );
      if (contentRange == null ||
          contentRange.start != piece.start ||
          contentRange.end != piece.end ||
          contentRange.total != totalLength) {
        throw const HttpException('Upstream returned the wrong Content-Range');
      }
      final bytes = await _readExact(
        response,
        expectedLength: piece.length,
        generation: generation,
      );
      return bytes;
    } finally {
      _upstreamClients.remove(result.client);
      result.client.close(force: true);
    }
  }

  Future<_TrackedResponse> _request(Uri uri, BtrByteRange range) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    _upstreamClients.add(client);
    HttpClientRequest? request;
    try {
      request = await client.getUrl(uri);
      _upstreamRequests.add(request);
      request.headers
        ..set(HttpHeaders.userAgentHeader, BrowserUa.pc)
        ..set(HttpHeaders.refererHeader, HttpString.baseUrl)
        ..set(HttpHeaders.rangeHeader, 'bytes=${range.start}-${range.end}');
      final response = await request.close().timeout(const Duration(seconds: 12));
      _upstreamRequests.remove(request);
      return _TrackedResponse(response, client);
    } catch (_) {
      if (request != null) _upstreamRequests.remove(request);
      _upstreamClients.remove(client);
      client.close(force: true);
      rethrow;
    }
  }

  Future<void> _passthrough(HttpRequest downstream, Uri origin) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    _upstreamClients.add(client);
    HttpClientRequest? upstream;
    try {
      upstream = await client.openUrl(downstream.method, origin);
      _upstreamRequests.add(upstream);
      upstream.headers
        ..set(HttpHeaders.userAgentHeader, BrowserUa.pc)
        ..set(HttpHeaders.refererHeader, HttpString.baseUrl);
      final range = downstream.headers.value(HttpHeaders.rangeHeader);
      if (range != null) upstream.headers.set(HttpHeaders.rangeHeader, range);
      final response = await upstream.close().timeout(const Duration(seconds: 12));
      _upstreamRequests.remove(upstream);
      downstream.response.statusCode = response.statusCode;
      for (final name in [
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.contentTypeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final value = response.headers.value(name);
        if (value != null) downstream.response.headers.set(name, value);
      }
      if (downstream.method != 'HEAD') {
        await downstream.response.addStream(response.timeout(bodyTimeout));
      }
      await downstream.response.close();
    } finally {
      if (upstream != null) _upstreamRequests.remove(upstream);
      _upstreamClients.remove(client);
      client.close(force: true);
    }
  }

  Future<Uint8List> _readExact(
    HttpClientResponse response, {
    required int expectedLength,
    required int generation,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(bodyTimeout)) {
      if (generation != _generation) throw const BtrCancelledException();
      builder.add(chunk);
      if (builder.length > expectedLength) {
        throw const HttpException('Upstream returned too many bytes');
      }
    }
    final bytes = builder.takeBytes();
    if (bytes.length != expectedLength) {
      throw HttpException('Short Range response: ${bytes.length}/$expectedLength');
    }
    return bytes;
  }

  static _BtrContentRange? _parseContentRange(String? value) {
    if (value == null) return null;
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(value);
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final total = int.tryParse(match.group(3)!);
    if (start == null || end == null || total == null || end < start) return null;
    return _BtrContentRange(start, end, total);
  }
}

final class _BtrCapability {
  const _BtrCapability(this.origin, this.concurrency);
  final Uri origin;
  final int concurrency;
}

final class _BtrContentRange {
  const _BtrContentRange(this.start, this.end, this.total);
  final int start;
  final int end;
  final int total;
}

final class _BtrProbe {
  const _BtrProbe(this.totalLength, this.acceptsRanges, this.contentType);
  final int totalLength;
  final bool acceptsRanges;
  final String? contentType;
}

final class _TrackedResponse {
  const _TrackedResponse(this.response, this.client);
  final HttpClientResponse response;
  final HttpClient client;
}

final class BtrCancelledException implements Exception {
  const BtrCancelledException();
}
