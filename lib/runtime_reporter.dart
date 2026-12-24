import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math';

import 'auto_upload/station_upload.dart';
import 'workstation_session.dart';

typedef RuntimeBody = Map<String, Object>;

/// 按当前景区合并拍摄点和打印档案。不持久化密钥或失败请求。
RuntimeBody? runtimeBody(
  WorkstationSession session,
  Iterable<StationUpload> stations,
) {
  final scenic = session.scenic?.id;
  final origin = session.account?.origin?.origin;
  if (scenic == null ||
      origin == null ||
      session.account?.token == null ||
      session.workspaceLocked ||
      session.uploadsOnly) {
    return null;
  }
  final print = session.printBridge.monitorReport(scenic, origin);
  final uploads = <RuntimeBody>[];
  for (final station in stations) {
    if (station.profile.scenicId != scenic ||
        station.profile.api.origin != origin) {
      continue;
    }
    final counts = station.uploader.runtimeCounts;
    uploads.add({
      'id': station.profile.stationId,
      'token': station.profile.token,
      'state': {
        'enabled': station.enabled,
        'listening': station.running && !station.manualImportOnly,
        'uploading': counts.uploading,
        'pending': counts.pending,
        'failed': counts.failed,
        'lastIngestedAt': counts.latest?.toUtc().toIso8601String(),
        'health': station.uploader.authorizationPaused
            ? 'AUTH'
            : station.folderUnavailable || station.needsFolderConfirmation
            ? 'DIRECTORY'
            : station.uploader.fatalError != null ||
                  station.message != null ||
                  station.uploader.issues.isNotEmpty
            ? 'ERROR'
            : 'OK',
      },
    });
  }
  if (print == null && uploads.isEmpty) return null;
  return {'scenicId': scenic, 'stations': uploads, 'print': ?print};
}

/// 每三秒本地采样。只传变化或心跳，飞行中的请求结束后重新采样。
class RuntimeReporter {
  RuntimeReporter(this.read, this.send, {int Function()? elapsed}) {
    final clock = Stopwatch()..start();
    _elapsed = elapsed ?? () => clock.elapsedMilliseconds;
  }
  final RuntimeBody? Function() read;
  final Future<void> Function(RuntimeBody body) send;
  final _random = Random.secure();
  late final _session = List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  late final int Function() _elapsed;
  Timer? _timer;
  bool _busy = false, _closed = false;
  int _sequence = 0, _due = 0, _retry = 0, _nextProgress = 0;
  int? _latency;
  String? _previous, _important;
  RuntimeBody? _last;

  void start() {
    _timer ??= Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(tick()),
    );
    unawaited(tick());
  }

  Future<void> tick({bool stopped = false}) async {
    if (_closed || _busy) return;
    final now = _elapsed();
    if (!stopped && now < _retry) return;
    _busy = true;
    try {
      var body = stopped ? _last : read();
      final previousPrint = _last?['print'];
      if (!stopped &&
          previousPrint is Map &&
          previousPrint['token'] != (body?['print'] as Map?)?['token']) {
        // 切换取片点时只结束旧档案，其他仍在监听的拍摄点继续在线。
        final previous = _last!;
        _last = null;
        _previous = null;
        try {
          await send({
            'scenicId': previous['scenicId']!,
            'stations': const [],
            'print': previousPrint,
            'session': _session,
            'sequence': ++_sequence,
            'stopped': true,
          });
        } catch (error) {
          developer.log('旧档案结束上报失败（${error.runtimeType}）', name: 'runtime');
        }
        if (_closed) return;
        body = read();
      }
      if (body == null) return;
      final full = jsonEncode(body);
      final important = full.replaceAll(
        RegExp(r'"(pending|completed|queued)":\d+|"lastIngestedAt":"[^"]+"'),
        '',
      );
      if (!stopped &&
          now < _due &&
          (full == _previous ||
              (important == _important && now < _nextProgress))) {
        return;
      }
      _last = body;
      final sending = _elapsed();
      await send({
        ...body,
        'session': _session,
        'sequence': ++_sequence,
        'stopped': stopped,
        'latencyMs': ?_latency,
      });
      _latency = _elapsed() - sending;
      _previous = stopped ? null : full;
      _important = important;
      _due = now + 27000 + _random.nextInt(3001);
      _nextProgress = now + 5000;
      if (stopped) _last = null;
    } catch (error) {
      _retry = _elapsed() + 12000;
      _previous = null;
      _latency = null;
      developer.log('设备状态上报失败，稍后重试（${error.runtimeType}）', name: 'runtime');
    } finally {
      _busy = false;
    }
  }

  Future<void> stop() =>
      tick(stopped: true).timeout(const Duration(seconds: 1), onTimeout: () {});

  void dispose() {
    _closed = true;
    _timer?.cancel();
    _last = null;
  }
}
