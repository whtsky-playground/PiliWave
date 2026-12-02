import 'package:PiliPlus/utils/request_failure_formatter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('formats HTTP status with request host and path', () {
    final result = formatSanitizedRequestFailure(
      statusCode: 403,
      uri: Uri.parse(
        'https://api.bilibili.com/x/player/wbi/playurl?bvid=secret#token',
      ),
    );

    expect(result, 'HTTP 403 · api.bilibili.com/x/player/wbi/playurl');
  });

  test('never exposes query, fragment, or URL credentials', () {
    final result = formatSanitizedRequestFailure(
      statusCode: 502,
      uri: Uri.parse(
        'https://user:password@cdn.example.com/video/file.m4s'
        '?token=highly-sensitive&cookie=session-secret#private-fragment',
      ),
    );

    expect(result, 'HTTP 502 · cdn.example.com/video/file.m4s');
    expect(result, isNot(contains('highly-sensitive')));
    expect(result, isNot(contains('session-secret')));
    expect(result, isNot(contains('private-fragment')));
    expect(result, isNot(contains('password')));
  });

  test('omits unavailable synthetic status codes', () {
    final result = formatSanitizedRequestFailure(
      statusCode: -1,
      uri: Uri.parse('https://cdn.example.com'),
    );

    expect(result, '请求失败 · cdn.example.com/');
  });
}
