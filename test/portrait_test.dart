import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/stickers/layout.dart';
import 'package:lvpai_ftp_client/stickers/portrait.dart';
import 'package:lvpai_ftp_client/stickers/portrait_macos.dart';

class _Port implements CutterPort {
  final writes = <String>[];
  final queries = <String>[];
  String model = 'Portrait 4 V1.05   ',
      status = '0',
      tool = ' 2, 0',
      scan = '    0';
  @override
  void send(String data) => writes.add(data);
  @override
  String query(String data, {int timeout = 3000}) {
    queries.add(data);
    return switch (data) {
      'FG\x03' => model,
      '\x1b\x05' => status,
      '\x1b\x15' => tool,
      'TB123,5305,3565,118,118\x03' => scan,
      _ => throw StateError('unexpected request'),
    };
  }
}

void main() {
  test('macOS USB 分片保留定位应答前导空格，限时读取同一帧', () {
    final chunks = ['  ', '  0', '\x03'];
    var budget = 45000;
    final scan = readPortraitReply(budget, (remaining) {
      expect(remaining, inInclusiveRange(1, budget));
      budget = remaining;
      return chunks.removeAt(0).codeUnits;
    });
    expect(scan, '    0');
    expect(chunks, isEmpty);
    expect(readPortraitReply(3000, (_) => '0\x03'.codeUnits), '0');
  });

  test('macOS USB 空回复、混帧、截断或超时不视为定位成功', () {
    for (final data in ['', '0\x03    0\x03', '    0\x03x', 'x' * 512]) {
      expect(
        () => readPortraitReply(3000, (_) => data.codeUnits),
        throwsStateError,
      );
    }
    expect(
      () => readPortraitReply(0, (_) => fail('不可零超时读取')),
      throwsStateError,
    );
    expect(
      () => readPortraitReply(3000, (_) => [255, 3]),
      throwsFormatException,
    );
  });

  final art = (
    png: Uint8List(0),
    width: 10.0,
    height: 10.0,
    outline: const [
      Point<double>(0, 0),
      Point<double>(10, 0),
      Point<double>(0, 10),
    ],
  );
  final cell = (art: art, x: 40.0, y: 50.0);
  const settings = (depth: 1, force: 3, speed: 3, passes: 2);
  final job = (paths: StickerSnapshot([cell]).paths, settings: settings);
  test('Studio A4 三点定位使用描边中心，扫描起点不参与刀线换算', () {
    expect(markInset.toStringAsFixed(2), '15.88');
    expect(registrationRects, [
      (15.625, 15.625, 5.5, 5.5),
      (173.875, 15.625, 20.5, .5),
      (193.875, 15.625, .5, 20.5),
      (15.625, 260.875, .5, 20.5),
      (15.625, 280.875, 20.5, .5),
    ]);
    final port = _Port();
    final snapshot = StickerSnapshot([(art: art, x: 40.875, y: 50.875)]);
    runPortrait(port, (paths: snapshot.paths, settings: stickerKissCut));
    expect(port.queries, contains('TB123,5305,3565,118,118\x03'));
    expect(port.writes.join(), contains('TB51,400\x03TB53,10\x03'));
    // Paper position (40.875, 50.875) is exactly (25, 35) mm from the mark.
    expect(
      port.writes.join(),
      contains('M700,500\x03D700,700\x03D900,500\x03D700,500\x03'),
    );
  });

  test('手动拖动和复制后，打印红线与切割共用冻结的纸面坐标', () {
    final outline = [...art.outline];
    final moved = (
      art: (
        png: art.png,
        width: art.width,
        height: art.height,
        outline: outline,
      ),
      x: 91.25,
      y: 63.5,
    );
    final cells = [moved, cell];
    final snapshot = StickerSnapshot(cells);
    cells.clear();
    outline.clear();
    expect(
      snapshot.svg,
      contains('M91.250,63.500 L101.250,63.500 L91.250,73.500 Z'),
    );
    expect(snapshot.paths, hasLength(2));
    expect(() => snapshot.paths.clear(), throwsUnsupportedError);
    expect(() => snapshot.paths.first.clear(), throwsUnsupportedError);
    final port = _Port();
    runPortrait(port, (paths: snapshot.paths, settings: stickerKissCut));
    final moves = port.writes
        .join()
        .split('\x03')
        .where((s) => RegExp(r'^[MD]\d+,\d+$').hasMatch(s));
    expect(moves, [
      'M953,1508',
      'D953,1708',
      'D1153,1508',
      'D953,1508',
      'M683,483',
      'D683,683',
      'D883,483',
      'D683,483',
      'M0,0', // Return to origin after both outlines.
    ]);
  });
  test('普通不干胶默认刀深 2、刀压 6、速度 3，只走一遍轮廓', () {
    final port = _Port();
    runPortrait(port, (
      paths: StickerSnapshot([cell]).paths,
      settings: stickerKissCut,
    ));
    final commands = port.writes.join().split('\x03');
    expect(commands.where((c) => c.startsWith('TF')), ['TF2,1']);
    expect(commands, containsAll(['FX6,1', '!3,1']));
    expect(port.writes, contains(startsWith('TG3\x03')));
    expect(commands, contains('Z6096,4064'));
    expect(commands.where((c) => c.startsWith('D')), hasLength(3));
  });
  test('检测只读型号、状态、刀具', () {
    final port = _Port();
    expect(runPortrait(port, null), 'Portrait 4 V1.05 · 就绪 · AutoBlade');
    expect(port.writes, isEmpty);
    expect(port.queries, ['FG\x03', '\x1b\x05', '\x1b\x15']);
  });
  test('型号、装载、刀具、越界或参数异常均不启动', () {
    for (final port in [
      _Port()..model = 'Portrait 3 V1.05',
      _Port()..status = '1',
      _Port()..status = '2',
      _Port()..tool = ' 0, 0',
    ]) {
      expect(() => runPortrait(port, job), throwsStateError);
      expect(port.writes, isEmpty);
    }
    final port = _Port();
    expect(
      () => runPortrait(port, (
        paths: StickerSnapshot([(art: art, x: 1.0, y: 20.0)]).paths,
        settings: settings,
      )),
      throwsStateError,
    );
    expect(
      () => runPortrait(port, (
        paths: StickerSnapshot([cell]).paths,
        settings: (depth: 0, force: 4, speed: 3, passes: 1),
      )),
      throwsStateError,
    );
    expect(port.writes, isEmpty);
  });
  test('普通就绪或定位失败不允许发送刀线', () {
    for (final result in ['0', '    1', '']) {
      final port = _Port()..scan = result;
      expect(() => runPortrait(port, job), throwsStateError);
      expect(port.writes.join(), isNot(contains('D')));
    }
  });
  test('按定位原点转换毫米，闭合两遍并在命令边界分包', () {
    final port = _Port();
    runPortrait(port, (
      paths: StickerSnapshot(List.filled(30, cell)).paths,
      settings: settings,
    ));
    expect(port.writes.where((p) => p.contains('D')).length, greaterThan(1));
    expect(port.writes.every((p) => p.length <= 1024), isTrue);
    final all = port.writes.join();
    expect(
      'M683,483\x03D683,683\x03D883,483\x03D683,483\x03'.allMatches(all),
      hasLength(60),
    );
  });
}
