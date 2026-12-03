import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/services/cdn_score_service.dart';
import 'package:PiliPlus/services/cdn_relay_server.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CdnRelayServer', () {
    late CdnRelayServer relay;
    final upstreams = <HttpServer>[];

    setUp(() {
      CdnScoreService.resetMemoryForTest();
      relay = CdnRelayServer(connectivityProbe: () async => true);
    });

    tearDown(() async {
      CdnScoreService.resetMemoryForTest();
      await relay.close();
      for (final server in upstreams) {
        await server.close(force: true);
      }
      upstreams.clear();
    });

    test('keeps local URL and exact Range identity across a switch', () async {
      final payload = List<int>.generate(32, (index) => index);
      final first = await _startRangeServer(payload);
      final second = await _startRangeServer(payload);
      upstreams.addAll([first, second]);
      final firstUrl = 'http://127.0.0.1:${first.port}/video.m4s';
      final session = await relay.createSession(
        videoCandidates: [
          firstUrl,
          'http://localhost:${second.port}/video.m4s',
        ],
        videoIndex: 0,
        cooldown: Duration.zero,
        maxSwitches: 1,
      );
      final stableUrl = session.videoUrl;
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final firstResponse = await _range(client, stableUrl, 'bytes=10-19');
      expect(firstResponse.statusCode, HttpStatus.partialContent);
      expect(firstResponse.contentLength, 10);
      expect(
        firstResponse.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 10-19/32',
      );
      expect(await _bytes(firstResponse), payload.sublist(10, 20));

      expect(await session.switchVideo(expectedUrl: firstUrl), isTrue);
      expect(session.videoUrl, stableUrl);
      final secondResponse = await _range(client, stableUrl, 'bytes=20-29');
      expect(secondResponse.contentLength, 10);
      expect(await _bytes(secondResponse), payload.sublist(20, 30));
    });

    test('rejects a switched source with a different total length', () async {
      final first = await _startRangeServer(List<int>.generate(32, (i) => i));
      final second = await _startRangeServer(List<int>.generate(40, (i) => i));
      upstreams.addAll([first, second]);
      final firstUrl = 'http://127.0.0.1:${first.port}/video.m4s';
      final session = await relay.createSession(
        videoCandidates: [
          firstUrl,
          'http://localhost:${second.port}/video.m4s',
        ],
        videoIndex: 0,
        cooldown: Duration.zero,
        maxSwitches: 1,
      );
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      expect(
        await _range(client, session.videoUrl, 'bytes=0-9').then(_bytes),
        List<int>.generate(10, (i) => i),
      );
      expect(await session.switchVideo(expectedUrl: firstUrl), isTrue);
      final response = await _range(client, session.videoUrl, 'bytes=10-19');
      expect(response.statusCode, isNot(HttpStatus.partialContent));
      expect(await _bytes(response), isEmpty);
    });

    test(
      'requests recovery when an interrupted response is exhausted',
      () async {
        final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        upstreams.add(upstream);
        upstream.listen((request) async {
          final response = request.response
            ..statusCode = HttpStatus.partialContent
            ..contentLength = 32
            ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-31/32');
          response.add(List<int>.generate(8, (index) => index));
          await response.flush();
          final socket = await response.detachSocket();
          socket.destroy();
        });
        final recovery = Completer<(CdnRelayTrack, int, String)>();
        final session = await relay.createSession(
          videoCandidates: ['http://127.0.0.1:${upstream.port}/video.m4s'],
          videoIndex: 0,
          cooldown: Duration.zero,
          maxSwitches: 0,
          onRecoveryRequired: (track, offset, reason) {
            if (!recovery.isCompleted) {
              recovery.complete((track, offset, reason));
            }
          },
        );
        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        final response = await _range(client, session.videoUrl, 'bytes=0-31');
        try {
          await _bytes(response);
        } catch (_) {}
        final result = await recovery.future.timeout(
          const Duration(seconds: 2),
        );

        expect(result.$1, CdnRelayTrack.video);
        expect(result.$2, 8);
        expect(result.$3, 'http-error');
      },
    );
  });
}

Future<HttpClientResponse> _range(
  HttpClient client,
  String url,
  String range,
) async {
  final request = await client.getUrl(Uri.parse(url));
  request.headers.set(HttpHeaders.rangeHeader, range);
  return request.close();
}

Future<List<int>> _bytes(HttpClientResponse response) =>
    response.fold(<int>[], (buffer, chunk) => buffer..addAll(chunk));

Future<HttpServer> _startRangeServer(List<int> payload) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final value = request.headers.value(HttpHeaders.rangeHeader);
    final match = value == null
        ? null
        : RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(value);
    final start = match == null ? 0 : int.parse(match.group(1)!);
    final requestedEnd = match == null || match.group(2)!.isEmpty
        ? payload.length - 1
        : int.parse(match.group(2)!);
    final end = requestedEnd.clamp(start, payload.length - 1);
    final response = request.response
      ..statusCode = match == null ? HttpStatus.ok : HttpStatus.partialContent
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..contentLength = end - start + 1;
    if (match != null) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${payload.length}',
      );
    }
    response.add(payload.sublist(start, end + 1));
    await response.close();
  });
  return server;
}
