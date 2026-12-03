import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/services/btr_proxy/btr_proxy_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer origin;
  late BtrProxyService proxy;
  late Uint8List source;
  late List<String> requestedRanges;
  var ignoreRanges = false;
  var delayedRangeChunks = false;
  var wrongContentRange = false;
  var wrongLength = false;
  var slowPassthrough = false;

  setUp(() async {
    ignoreRanges = false;
    delayedRangeChunks = false;
    wrongContentRange = false;
    wrongLength = false;
    slowPassthrough = false;
    source = Uint8List.fromList(List<int>.generate(2 * 1024 * 1024, (i) => i % 251));
    requestedRanges = <String>[];
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) requestedRanges.add(range);
      if (ignoreRanges || range == null) {
        request.response
          ..statusCode = HttpStatus.ok
          ..contentLength = source.length;
        if (slowPassthrough && range == null) {
          for (var offset = 0; offset < source.length; offset += 16384) {
            request.response.add(
              source.sublist(
                offset,
                (offset + 16384).clamp(0, source.length).toInt(),
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        } else {
          request.response.add(source);
        }
      } else {
        final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!).clamp(start, source.length - 1).toInt();
        final isOriginalFallbackRange = start == 0 && end == 1500000;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        request.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            wrongContentRange && end > start && !isOriginalFallbackRange
                ? 'bytes ${start + 1}-$end/${source.length}'
                : 'bytes $start-$end/${source.length}',
          )
          ..contentLength = wrongLength && end > start && !isOriginalFallbackRange
              ? end - start
              : end - start + 1;
        final bytes = wrongLength && end > start && !isOriginalFallbackRange
            ? source.sublist(start, end)
            : source.sublist(start, end + 1);
        if (delayedRangeChunks && end > start) {
          await request.response.flush();
          for (var offset = 0; offset < bytes.length; offset += 64 * 1024) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            request.response.add(
              bytes.sublist(
                offset,
                (offset + 64 * 1024).clamp(0, bytes.length).toInt(),
              ),
            );
          }
        } else {
          request.response.add(bytes);
        }
      }
      await request.response.close();
    });
    proxy = BtrProxyService.forTesting();
    await proxy.ensureStarted();
  });

  tearDown(() async {
    await proxy.stop();
    await origin.close(force: true);
  });

  test('returns exact bytes for a seek range assembled from concurrent pieces', () async {
    final url = proxy.proxyUrl(
      'http://127.0.0.1:${origin.port}/media',
      concurrency: 4,
    );
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=123-1500123');
    final response = await request.close();
    final bytes = await response.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
    expect(response.statusCode, HttpStatus.partialContent);
    expect(bytes, source.sublist(123, 1500124));
    client.close(force: true);
  });

  test('keeps ranged clients alive while delayed bodies are consumed', () async {
    delayedRangeChunks = true;
    final url = proxy.proxyUrl(
      'http://127.0.0.1:${origin.port}/media',
      concurrency: 4,
    );
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1500000');
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    expect(response.statusCode, HttpStatus.partialContent);
    expect(bytes, source.sublist(0, 1500001));
    expect(
      requestedRanges,
      unorderedEquals(<String>[
        'bytes=0-0',
        'bytes=0-524287',
        'bytes=524288-1048575',
        'bytes=1048576-1500000',
      ]),
    );
    client.close(force: true);
  });

  test('fails open to ordinary upstream behavior when Range is unsupported', () async {
    ignoreRanges = true;
    final url = proxy.proxyUrl(
      'http://127.0.0.1:${origin.port}/media',
    );
    final client = HttpClient();
    final response = await (await client.getUrl(Uri.parse(url))).close();
    final bytes = await response.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
    expect(response.statusCode, HttpStatus.ok);
    expect(bytes, source);
    client.close(force: true);
  });

  test('cancelling active ranges prevents a complete stale response', () async {
    final url = proxy.proxyUrl(
      'http://127.0.0.1:${origin.port}/media',
      concurrency: 2,
    );
    final client = HttpClient();
    final pending = (await client.getUrl(Uri.parse(url))).close();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    proxy.cancelActive();
    try {
      final response = await pending;
      final bytes = await response.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk));
      expect(bytes.length, lessThan(source.length));
    } on Exception catch (_) {
      // A reset connection is also the intended cancellation result.
    }
    client.close(force: true);
  });

  test('rejects a missing or invalid capability token', () async {
    final client = HttpClient();
    final response = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:${proxy.port}/media?token=invalid'),
    )).close();
    expect(response.statusCode, HttpStatus.forbidden);
    client.close(force: true);
  });

  test('production origin policy rejects loopback and IP literals', () async {
    final guarded = BtrProxyService.forTesting(allowLocalOrigins: false);
    await guarded.ensureStarted();
    expect(
      () => guarded.proxyUrl('http://127.0.0.1:${origin.port}/media'),
      throwsFormatException,
    );
    expect(
      () => guarded.proxyUrl('http://localhost:${origin.port}/media'),
      throwsFormatException,
    );
    expect(
      () => guarded.proxyUrl('http://[::1]:${origin.port}/media'),
      throwsFormatException,
    );
    expect(
      () => guarded.proxyUrl('file:///tmp/media'),
      throwsFormatException,
    );
    expect(
      guarded.proxyUrl('https://upos-sz-mirrorali.bilivideo.com/media'),
      startsWith('http://127.0.0.1:'),
    );
    await guarded.stop();
  });

  test('falls back to an exact single Range after wrong Content-Range', () async {
    wrongContentRange = true;
    final url = proxy.proxyUrl('http://127.0.0.1:${origin.port}/media');
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1500000');
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    expect(response.statusCode, HttpStatus.partialContent);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 0-1500000/${source.length}',
    );
    expect(bytes, source.sublist(0, 1500001));
    client.close(force: true);
  });

  test('falls back to an exact single Range after wrong byte length', () async {
    wrongLength = true;
    final url = proxy.proxyUrl('http://127.0.0.1:${origin.port}/media');
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1500000');
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    expect(response.statusCode, HttpStatus.partialContent);
    expect(
      response.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 0-1500000/${source.length}',
    );
    expect(bytes, source.sublist(0, 1500001));
    client.close(force: true);
  });

  test('cancelling also terminates an active passthrough', () async {
    ignoreRanges = true;
    slowPassthrough = true;
    final url = proxy.proxyUrl('http://127.0.0.1:${origin.port}/media');
    final client = HttpClient();
    final response = await (await client.getUrl(Uri.parse(url))).close();
    final pending = response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    proxy.cancelActive();
    try {
      final bytes = await pending;
      expect(bytes.length, lessThan(source.length));
    } on Exception catch (_) {
      // A reset connection is the expected cancellation outcome.
    }
    client.close(force: true);
  });
}
