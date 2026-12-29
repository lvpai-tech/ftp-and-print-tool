import 'dart:io';

import 'layout.dart';

abstract interface class CutterPort {
  void send(String data);
  String query(String data, {int timeout = 3000});
}

typedef BladeSettings = ({int depth, int force, int speed, int passes});
const BladeSettings stickerKissCut = (depth: 2, force: 6, speed: 3, passes: 1);
typedef CutJob = ({StickerPaths paths, BladeSettings settings});

const _status = '\x1b\x05';
const _end = '\x03';
int _units(double mm) => (mm * 20).round();

// Portrait 4 uses 0.05 mm units in Y,X order relative to the registration origin.
List<String> _paths(CutJob job) {
  final s = job.settings;
  if (job.paths.isEmpty ||
      s.depth < 1 ||
      s.depth > 10 ||
      s.force < 1 ||
      s.force > 33 ||
      s.speed < 1 ||
      s.speed > 10 ||
      s.passes < 1 ||
      s.passes > 3) {
    throw StateError('请检查刀具参数和排版');
  }
  final commands = <String>[];
  for (final path in job.paths) {
    final points = <String>[];
    for (final p in path) {
      final x = p.x, y = p.y;
      if (!x.isFinite ||
          !y.isFinite ||
          x < cutMargin - .1 ||
          x > 210 - cutMargin + .1 ||
          y < cutMargin - .1 ||
          y > 297 - cutMargin + .1) {
        throw StateError('刀线超出定位区域');
      }
      final point = '${_units(y - markInset)},${_units(x - markInset)}';
      if (points.isEmpty || point != points.last) points.add(point);
    }
    if (points.toSet().length < 3) throw StateError('刀线无效');
    if (points.last != points.first) points.add(points.first);
    for (int pass = 0; pass < s.passes; pass++) {
      commands.add('M${points.first}');
      commands.addAll(points.skip(1).map((p) => 'D$p'));
    }
  }
  return commands;
}

void _waitReady(CutterPort port) {
  final watch = Stopwatch()..start();
  while (watch.elapsed.inSeconds < 120) {
    final state = port.query(_status);
    if (state == '0') return;
    if (state != '1') throw StateError('切割机未就绪，请检查进纸和设备状态');
    sleep(const Duration(milliseconds: 150));
  }
  throw StateError('等待切割机超时');
}

String runPortrait(CutterPort port, CutJob? job) {
  final model = port.query('FG\x03').trim();
  if (!RegExp(r'^Portrait 4 V[0-9]+\.[0-9]+$').hasMatch(model)) {
    throw StateError('设备型号不符');
  }
  final state = port.query(_status);
  if (state != '0') {
    final reason = switch (state) {
      '1' => '设备忙碌',
      '2' => '未装载材料',
      _ => throw StateError('无法识别切割机状态'),
    };
    if (job != null) throw StateError(reason);
    return '$model · $reason';
  }
  final tool = port.query('\x1b\x15').trim();
  final auto = RegExp(r'^2,\s*0$').hasMatch(tool);
  if (job == null) return '$model · 就绪 · ${auto ? 'AutoBlade' : '未识别到自动刀'}';
  if (!auto) throw StateError('请安装并锁紧 Portrait 4 自动刀');
  final commands = _paths(job);
  final s = job.settings;
  // Portrait 8 x 12 inch mat, portrait feed, three optical marks.
  void batch(List<String> items) => port.send(items.join(_end) + _end);
  port.send('\x1b\x04');
  _waitReady(port);
  batch([
    'TG3',
    'FN0',
    'TB50,0',
    r'\0,0',
    'Z6096,4064',
    'FX${s.force},1',
    'TJ0',
    '!${s.speed},1',
    'FC0,1,1',
    'FE0,1',
    'FF0,0,1',
    'FX${s.force},1',
    'TJ3',
    'FC18,1,1',
    'TF${s.depth},1',
  ]);
  _waitReady(port);
  batch([
    'TB50,0',
    'TB99',
    'TB52,2',
    'TB51,${_units(markLength)}',
    'TB53,${_units(markThickness)}',
    'TB55,1',
  ]);
  // Start looking 10 mm before the mark. This only positions the scan window.
  final searchStart = _units(markInset - 10);
  final scan = port.query(
    'TB123,${_units(markHeight)},${_units(markWidth)},$searchStart,$searchStart\x03',
    timeout: 45000,
  );
  // A normal status "0" is not a successful registration response.
  if (scan != '    0') throw StateError('未识别定位标记，未发送刀线');
  _waitReady(port);
  var packet = '';
  for (final cmd in [
    ...commands,
    'L0',
    r'\0,0',
    'M0,0',
    'J0',
    'FN0',
    'TB50,0',
  ]) {
    if (packet.length + cmd.length + 1 > 1024) {
      port.send(packet);
      _waitReady(port);
      packet = '';
    }
    packet += cmd + _end;
  }
  port.send(packet);
  _waitReady(port);
  return '刀线已发送，设备已回到就绪状态。请核对实际切割效果。';
}
