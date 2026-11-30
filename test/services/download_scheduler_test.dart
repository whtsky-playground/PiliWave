import 'package:PiliPlus/services/download/download_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('normalizes imported task limits to the supported 1 to 3 range', () {
    expect(DownloadTaskLimits.normalize(null), 1);
    expect(DownloadTaskLimits.normalize('3'), 1);
    expect(DownloadTaskLimits.normalize(double.nan), 1);
    expect(DownloadTaskLimits.normalize(double.infinity), 1);
    expect(DownloadTaskLimits.normalize(0), 1);
    expect(DownloadTaskLimits.normalize(2), 2);
    expect(DownloadTaskLimits.normalize(9), 3);
  });

  for (final limit in [1, 2, 3]) {
    test('fills exactly $limit concurrent item slots', () {
      final scheduler = DownloadTaskScheduler<int, _Task>(limit: limit);
      final entries = [_Entry(1), _Entry(2), _Entry(3), _Entry(4)];

      scheduler.fill(
        entries,
        keyOf: (entry) => entry.cid,
        canStart: (entry) => entry.runnable,
        createTask: _Task.new,
      );

      expect(scheduler.activeCount, limit);
      expect(
        scheduler.activeTasks.map((task) => task.entry.cid),
        entries.take(limit).map((entry) => entry.cid),
      );
    });
  }

  test('fills FIFO slots and refills one slot after completion', () {
    final scheduler = DownloadTaskScheduler<int, _Task>(limit: 2);
    final entries = [_Entry(1), _Entry(2), _Entry(3)];

    scheduler.fill(
      entries,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );
    final completed = scheduler.taskFor(1)!;
    completed.entry.runnable = false;
    expect(scheduler.remove(1, task: completed), isTrue);

    final refilled = scheduler.fill(
      entries,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );

    expect(refilled.single.entry.cid, 3);
    expect(
      scheduler.activeTasks.map((task) => task.entry.cid),
      [2, 3],
    );
  });

  test('lowering the limit keeps active items and blocks new starts', () {
    final scheduler = DownloadTaskScheduler<int, _Task>(limit: 3);
    final entries = [_Entry(1), _Entry(2), _Entry(3), _Entry(4)];
    scheduler.fill(
      entries,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );

    scheduler.limit = 1;
    expect(scheduler.activeCount, 3);
    expect(
      scheduler.fill(
        entries,
        keyOf: (entry) => entry.cid,
        canStart: (entry) => entry.runnable,
        createTask: _Task.new,
      ),
      isEmpty,
    );

    for (final cid in [1, 2]) {
      final task = scheduler.taskFor(cid)!;
      task.entry.runnable = false;
      scheduler.remove(cid, task: task);
    }
    expect(scheduler.activeCount, 1);
    expect(
      scheduler.fill(
        entries,
        keyOf: (entry) => entry.cid,
        canStart: (entry) => entry.runnable,
        createTask: _Task.new,
      ),
      isEmpty,
    );

    final lastActive = scheduler.taskFor(3)!;
    lastActive.entry.runnable = false;
    scheduler.remove(3, task: lastActive);
    final started = scheduler.fill(
      entries,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );
    expect(started.single.entry.cid, 4);
  });

  test('duplicate queue entries never duplicate a CID', () {
    final scheduler = DownloadTaskScheduler<int, _Task>(limit: 3);
    final first = _Entry(1);

    scheduler.fill(
      [first, first, _Entry(1)],
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );

    expect(scheduler.activeCount, 1);
    expect(scheduler.activeTasks.single.entry, same(first));
  });

  test('pausing or deleting a non-primary task preserves other tasks', () {
    final scheduler = DownloadTaskScheduler<int, _Task>(limit: 3);
    final entries = [_Entry(1), _Entry(2), _Entry(3)];
    scheduler.fill(
      entries,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );
    final primary = scheduler.taskFor(1)!;
    final third = scheduler.taskFor(3)!;

    expect(scheduler.remove(2, task: scheduler.taskFor(2)), isTrue);
    expect(scheduler.taskFor(1), same(primary));
    expect(scheduler.taskFor(3), same(third));
    expect(scheduler.activeTasks.map((task) => task.entry.cid), [1, 3]);
  });

  test('network pause retains partial bytes and resume fills slots', () {
    final scheduler = DownloadTaskScheduler<int, _Task>(limit: 2);
    final entries = [
      _Entry(1, downloadedBytes: 40),
      _Entry(2, downloadedBytes: 70),
      _Entry(3),
    ];
    scheduler.fill(
      entries,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );

    final paused = scheduler.removeAll();
    for (final task in paused) {
      task.entry.waitingForNetwork = true;
    }
    expect(scheduler.activeCount, 0);
    expect(entries.map((entry) => entry.downloadedBytes), [40, 70, 0]);

    final resumed = scheduler.fill(
      entries,
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.waitingForNetwork,
      createTask: _Task.new,
    );
    expect(resumed.map((task) => task.entry.cid), [1, 2]);
    expect(resumed.map((task) => task.entry.downloadedBytes), [40, 70]);
  });

  test('video and audio streams consume one logical item slot', () {
    final scheduler = DownloadTaskScheduler<int, _Task>(limit: 1);
    final entry = _Entry(1, streamCount: 2);

    scheduler.fill(
      [entry],
      keyOf: (entry) => entry.cid,
      canStart: (entry) => entry.runnable,
      createTask: _Task.new,
    );

    expect(scheduler.activeCount, 1);
    expect(scheduler.activeTasks.single.entry.streamCount, 2);
  });

  test('a stale per-entry callback cannot mutate a replacement task', () {
    final scheduler = DownloadTaskScheduler<int, _Task>(limit: 1);
    final first = _Entry(1);
    final oldTask = scheduler
        .fill(
          [first],
          keyOf: (entry) => entry.cid,
          canStart: (entry) => entry.runnable,
          createTask: _Task.new,
        )
        .single;
    scheduler.remove(1, task: oldTask);
    first.runnable = false;

    final replacement = _Entry(1);
    final newTask = scheduler
        .fill(
          [replacement],
          keyOf: (entry) => entry.cid,
          canStart: (entry) => entry.runnable,
          createTask: _Task.new,
        )
        .single;

    if (scheduler.isCurrent(1, oldTask)) oldTask.entry.downloadedBytes = 99;
    if (scheduler.isCurrent(1, newTask)) newTask.entry.downloadedBytes = 50;

    expect(first.downloadedBytes, 0);
    expect(replacement.downloadedBytes, 50);
  });
}

final class _Entry {
  _Entry(
    this.cid, {
    this.downloadedBytes = 0,
    this.streamCount = 1,
  });

  final int cid;
  int downloadedBytes;
  final int streamCount;
  bool runnable = true;
  bool waitingForNetwork = false;
}

final class _Task {
  _Task(this.entry);

  final _Entry entry;
}
