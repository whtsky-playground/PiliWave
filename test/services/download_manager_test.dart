import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tempDir;
  late String outputPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('piliwave-download-test-');
    outputPath = '${tempDir.path}/media.bin';
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('interrupted stream retries with Range and produces identical bytes', () async {
    final source = Uint8List.fromList(List<int>.generate(32768, (i) => i % 251));
    const split = 7000;
    final ranges = <String?>[];
    var attempts = 0;
    final done = Completer<Object?>();

    Future<Response<ResponseBody>> request(
      String url,
      Options options,
      CancelToken cancelToken,
    ) async {
      ranges.add(options.headers?['range'] as String?);
      attempts++;
      if (attempts == 1) {
        return _response(
          Stream<Uint8List>.multi((controller) {
            controller.add(source.sublist(0, split));
            controller.addError(const SocketException('interrupted'));
          }),
          contentLength: source.length,
        );
      }
      return _response(
        Stream<Uint8List>.value(source.sublist(split)),
        statusCode: HttpStatus.partialContent,
        contentLength: source.length - split,
      );
    }

    final manager = DownloadManager(
      url: 'https://example.invalid/media',
      path: outputPath,
      onReceiveProgress: null,
      onDone: ([error]) => done.complete(error),
      maxRetries: 1,
      request: request,
    );
    await manager.task;

    expect(await done.future, isNull);
    expect(manager.status, DownloadStatus.completed);
    expect(attempts, 2);
    expect(ranges, ['bytes=0-', 'bytes=$split-']);
    expect(await File(outputPath).readAsBytes(), source);
  });

  test('permanent HTTP error is not retried', () async {
    var attempts = 0;
    Object? completionError;
    final manager = DownloadManager(
      url: 'https://example.invalid/missing',
      path: outputPath,
      onReceiveProgress: null,
      onDone: ([error]) => completionError = error,
      request: (url, options, cancelToken) async {
        attempts++;
        return _response(const Stream<Uint8List>.empty(), statusCode: 404);
      },
    );
    await manager.task;

    expect(attempts, 1);
    expect(manager.status, DownloadStatus.failDownload);
    expect(completionError, isA<DownloadHttpException>());
  });

  test('user cancellation stops an active transfer without retrying', () async {
    var attempts = 0;
    final firstChunk = Completer<void>();
    final controller = StreamController<Uint8List>();
    final manager = DownloadManager(
      url: 'https://example.invalid/slow',
      path: outputPath,
      onReceiveProgress: (received, total) {
        if (received > 0 && !firstChunk.isCompleted) firstChunk.complete();
      },
      onDone: ([error]) {},
      request: (url, options, cancelToken) async {
        attempts++;
        return _response(controller.stream, contentLength: 100);
      },
    );
    controller.add(Uint8List.fromList(List<int>.filled(10, 1)));
    await firstChunk.future;
    final cancelling = manager.cancel(isDelete: false);
    controller.add(Uint8List.fromList(List<int>.filled(10, 2)));
    await controller.close();
    await cancelling;

    expect(attempts, 1);
    expect(manager.status, DownloadStatus.pause);
    expect(await File(outputPath).length(), 10);
  });
}

Response<ResponseBody> _response(
  Stream<Uint8List> stream, {
  int statusCode = HttpStatus.ok,
  int contentLength = 0,
}) => Response<ResponseBody>(
  requestOptions: RequestOptions(path: '/media'),
  statusCode: statusCode,
  data: ResponseBody(
    stream,
    statusCode,
    headers: {
      Headers.contentLengthHeader: [contentLength.toString()],
    },
  ),
);
