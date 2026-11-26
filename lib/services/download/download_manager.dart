import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_policy.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:dio/dio.dart';

typedef DownloadUrlRefresher = Future<String?> Function();
typedef DownloadRequest = Future<Response<ResponseBody>> Function(
  String url,
  Options options,
  CancelToken cancelToken,
);

/// Resumable, bounded-retry file transfer used only by offline downloads.
class DownloadManager {
  DownloadManager({
    required String url,
    required this.path,
    required this.onReceiveProgress,
    required this.onDone,
    this.refreshUrl,
    this.maxRetries = 3,
    DownloadRequest? request,
  }) : _url = url,
       _request = request ?? _defaultRequest {
    task = _run();
  }

  String _url;
  final String path;
  final void Function(int, int)? onReceiveProgress;
  final void Function([Object? error]) onDone;
  final DownloadUrlRefresher? refreshUrl;
  final int maxRetries;
  final DownloadRequest _request;

  DownloadStatus _status = DownloadStatus.downloading;
  DownloadStatus get status => _status;
  final CancelToken _cancelToken = CancelToken();
  final Completer<void> _cancelled = Completer<void>();
  late final Future<void> task;

  Future<void> _run() async {
    Object? lastError;
    var retry = 0;
    var refreshedExpiredUrl = false;
    while (!_cancelToken.isCancelled) {
      try {
        await _attempt();
        _status = DownloadStatus.completed;
        onDone();
        return;
      } catch (error) {
        lastError = error;
        final kind = _classify(error);
        if (kind == DownloadFailureKind.cancelled) break;
        if (kind == DownloadFailureKind.expiredUrl &&
            !refreshedExpiredUrl &&
            refreshUrl != null) {
          refreshedExpiredUrl = true;
          final replacement = await refreshUrl!();
          if (replacement != null && replacement.isNotEmpty) {
            _url = replacement;
            continue;
          }
        }
        if (kind == DownloadFailureKind.expiredUrl) break;
        if (!DownloadPolicy.shouldRetry(kind, retry, maxRetries)) break;
        final delay = DownloadPolicy.backoff(retry++);
        await Future.any([Future<void>.delayed(delay), _cancelled.future]);
      }
    }
    if (!_cancelToken.isCancelled) _status = DownloadStatus.failDownload;
    onDone(lastError ?? const DownloadCancelledException());
  }

  Future<void> _attempt() async {
    final file = File(path);
    await file.parent.create(recursive: true);
    var received = DownloadPolicy.resumeOffset(
      await file.exists() ? await file.length() : 0,
    );
    final response = await _request(
      _url,
      Options(
        headers: {'range': 'bytes=$received-'},
        responseType: ResponseType.stream,
        validateStatus: (status) => status != null,
      ),
      _cancelToken,
    );
    final status = response.statusCode ?? 0;
    if (status == HttpStatus.requestedRangeNotSatisfiable && received > 0) {
      final total = _totalFromContentRange(response.headers.value('content-range'));
      if (total == received) return;
    }
    if (status == HttpStatus.unauthorized || status == HttpStatus.forbidden) {
      throw DownloadHttpException(status, expiredUrl: true);
    }
    if (status == HttpStatus.requestTimeout ||
        status == HttpStatus.tooManyRequests ||
        status >= 500) {
      throw DownloadHttpException(status, transient: true);
    }
    if (status < 200 || status >= 300) throw DownloadHttpException(status);

    final body = response.data!;
    if (received > 0 && status == HttpStatus.ok) {
      received = 0;
      await file.writeAsBytes(const []);
    }
    final total = body.contentLength >= 0 ? received + body.contentLength : 0;
    onReceiveProgress?.call(received, total);
    final sink = file.openWrite(
      mode: received == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend,
    );
    var lastProgressSecond = -1;
    try {
      await for (final chunk in body.stream) {
        if (_cancelToken.isCancelled) throw const DownloadCancelledException();
        sink.add(chunk);
        received += chunk.length;
        final second = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (second != lastProgressSecond) {
          lastProgressSecond = second;
          onReceiveProgress?.call(received, total);
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (total > 0 && received != total) {
      throw const DownloadStreamException();
    }
    onReceiveProgress?.call(received, total);
  }

  static int? _totalFromContentRange(String? value) {
    if (value == null || !value.contains('/')) return null;
    return int.tryParse(value.split('/').last);
  }

  static Future<Response<ResponseBody>> _defaultRequest(
    String url,
    Options options,
    CancelToken cancelToken,
  ) => Request.http11Dio.get<ResponseBody>(
    url.http2https,
    options: options,
    cancelToken: cancelToken,
  );

  DownloadFailureKind _classify(Object error) {
    if (_cancelToken.isCancelled || error is DownloadCancelledException) {
      return DownloadFailureKind.cancelled;
    }
    if (error is FileSystemException) return DownloadFailureKind.disk;
    if (error is DownloadHttpException) {
      if (error.expiredUrl) return DownloadFailureKind.expiredUrl;
      return error.transient
          ? DownloadFailureKind.transient
          : DownloadFailureKind.permanent;
    }
    if (error is DioException) {
      if (error.type == DioExceptionType.cancel) return DownloadFailureKind.cancelled;
      return DownloadFailureKind.transient;
    }
    if (error is SocketException ||
        error is TimeoutException ||
        error is DownloadStreamException) {
      return DownloadFailureKind.transient;
    }
    return DownloadFailureKind.permanent;
  }

  Future<void> cancel({required bool isDelete}) async {
    if (!isDelete && _status == DownloadStatus.downloading) {
      _status = DownloadStatus.pause;
    }
    if (!_cancelToken.isCancelled) {
      _cancelToken.cancel(const DownloadCancelledException());
      if (!_cancelled.isCompleted) _cancelled.complete();
    }
    await task;
    if (isDelete) {
      final file = File(path);
      if (await file.exists()) await file.delete();
    }
  }
}

final class DownloadHttpException implements Exception {
  const DownloadHttpException(
    this.statusCode, {
    this.transient = false,
    this.expiredUrl = false,
  });
  final int statusCode;
  final bool transient;
  final bool expiredUrl;
}

final class DownloadStreamException implements Exception {
  const DownloadStreamException();
}

final class DownloadCancelledException implements Exception {
  const DownloadCancelledException();
}
