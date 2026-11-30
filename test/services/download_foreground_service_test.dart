import 'package:PiliPlus/services/download/download_foreground_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('is a no-op outside Android', () async {
    final adapter = _FakeForegroundAdapter();
    final service = DownloadForegroundService.forTesting(
      adapter: adapter,
      isAndroid: () => false,
    );

    await service.startTask('video');
    await service.updateTask('video', received: 50, total: 100);
    await service.finishTask('video');

    expect(adapter.startCalls, 0);
    expect(adapter.updates, isEmpty);
    expect(adapter.stopCalls, 0);
  });

  test('starts once for multiple active tasks and aggregates progress', () async {
    final adapter = _FakeForegroundAdapter();
    final service = DownloadForegroundService.forTesting(
      adapter: adapter,
      isAndroid: () => true,
    );

    await service.startTask('cid:1', received: 20, total: 100);
    await service.startTask('cid:2', received: 10, total: 100);

    expect(adapter.startCalls, 1);
    expect(adapter.updates, hasLength(1));
    expect(adapter.updates.single.title, contains('2'));
    expect(adapter.updates.single.text, contains('15%'));

    await service.finishTask('cid:1');
    expect(adapter.updates.last.title, isNot(contains('2')));
    expect(adapter.stopCalls, 0);
  });

  test('updates notification progress and stops after the final task', () async {
    final adapter = _FakeForegroundAdapter();
    final service = DownloadForegroundService.forTesting(
      adapter: adapter,
      isAndroid: () => true,
    );

    await service.startTask('cid:1');
    await service.startTask('cid:2');
    await service.updateTask('cid:1', received: 50, total: 100);

    expect(adapter.updates.last.text, contains('50%'));

    await service.finishTask('cid:1');
    expect(adapter.stopCalls, 0);
    await service.finishTask('cid:2');
    expect(adapter.stopCalls, 1);
  });

  test('caps over-reported and negative progress to valid bounds', () async {
    final adapter = _FakeForegroundAdapter();
    final service = DownloadForegroundService.forTesting(
      adapter: adapter,
      isAndroid: () => true,
    );

    await service.startTask('video');
    await service.updateTask('video', received: 150, total: 100);
    expect(adapter.updates.last.text, '100% · 100 B / 100 B');

    await service.updateTask('video', received: -20, total: 100);
    expect(adapter.updates.last.text, '0% · 0 B / 100 B');
  });
}

final class _FakeForegroundAdapter implements DownloadForegroundAdapter {
  int startCalls = 0;
  int stopCalls = 0;
  final updates = <({String title, String text})>[];

  @override
  Future<void> start({required String title, required String text}) async {
    startCalls++;
  }

  @override
  Future<void> update({
    required String title,
    required String text,
    bool force = false,
  }) async {
    updates.add((title: title, text: text));
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}
