abstract final class DownloadTaskLimits {
  static const min = 1;
  static const max = 3;
  static const defaultValue = 1;

  static int normalize(Object? value) {
    if (value is! num || !value.isFinite) return defaultValue;
    return value.toInt().clamp(min, max).toInt();
  }
}

/// Ordered, per-key slot scheduler for logical offline download items.
///
/// A task object is also its generation token: callbacks must pass the same
/// object to [isCurrent] or [remove], so a stale callback for a reused key
/// cannot affect the replacement task.
final class DownloadTaskScheduler<K, T extends Object> {
  DownloadTaskScheduler({required int limit}) : _limit = limit {
    if (limit < 1) throw ArgumentError.value(limit, 'limit');
  }

  final Map<K, T> _active = {};
  int _limit;

  int get limit => _limit;

  set limit(int value) {
    if (value < 1) throw ArgumentError.value(value, 'value');
    _limit = value;
  }

  int get activeCount => _active.length;

  List<T> get activeTasks => List<T>.unmodifiable(_active.values);

  T? taskFor(K key) => _active[key];

  bool isCurrent(K key, T task) => identical(_active[key], task);

  List<T> fill<E>(
    Iterable<E> entries, {
    required K Function(E entry) keyOf,
    required bool Function(E entry) canStart,
    required T Function(E entry) createTask,
  }) {
    final started = <T>[];
    if (_active.length >= _limit) return started;
    for (final entry in entries) {
      if (_active.length >= _limit) break;
      final key = keyOf(entry);
      if (_active.containsKey(key) || !canStart(entry)) continue;
      final task = createTask(entry);
      _active[key] = task;
      started.add(task);
    }
    return started;
  }

  bool remove(K key, {T? task}) {
    final current = _active[key];
    if (current == null || (task != null && !identical(current, task))) {
      return false;
    }
    _active.remove(key);
    return true;
  }

  List<T> removeAll() {
    final removed = List<T>.of(_active.values);
    _active.clear();
    return removed;
  }
}
