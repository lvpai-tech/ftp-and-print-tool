import 'dart:async';
import 'dart:collection';

/// 预扫与后续处理轮流使用整机名额，各自按申请顺序执行。
class UploadSlots {
  UploadSlots(this._available) : assert(_available > 0);

  int _available;
  final _waiting = Queue<Completer<void>>();
  final _prechecks = Queue<Completer<void>>();
  bool _precheckNext = false;

  Future<T> runPrecheck<T>(Future<T> Function() operation) =>
      _run(operation, _prechecks);

  Future<T> run<T>(Future<T> Function() operation) => _run(operation, _waiting);

  Future<T> _run<T>(
    Future<T> Function() operation,
    Queue<Completer<void>> queue,
  ) async {
    if (_available > 0) {
      _available--;
    } else {
      final ready = Completer<void>();
      queue.addLast(ready);
      await ready.future;
    }
    try {
      return await operation();
    } finally {
      if (_waiting.isNotEmpty && (!_precheckNext || _prechecks.isEmpty)) {
        _precheckNext = true;
        _waiting.removeFirst().complete();
      } else if (_prechecks.isNotEmpty) {
        _precheckNext = false;
        _prechecks.removeFirst().complete();
      } else {
        _available++;
      }
    }
  }
}
