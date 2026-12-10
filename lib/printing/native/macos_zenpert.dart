import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../pickup_cards/layout.dart';
import 'macos_pdf.dart';

const _prefix = 'Zenpert 4T530 USB';

bool isMacZenpert(String name) =>
    name == _prefix || name.startsWith('$_prefix · ');

bool macZenpertSupports(PickupPaper paper) =>
    paper.width <= 105.6 && paper.height <= 400;

Future<Map<String, String>> macZenpertDevices() async {
  final lookup = await Process.run('/usr/sbin/lpinfo', [
    '--include-schemes',
    'usb',
    '--timeout',
    '4',
    '-v',
  ]);
  if (lookup.exitCode != 0) throw StateError('无法读取 Mac USB 打印机');
  final devices = <String, String>{};
  for (final line in const LineSplitter().convert(lookup.stdout as String)) {
    if (!line.startsWith('direct usb://zenpert/4T530')) continue;
    final endpoint = line.substring('direct '.length);
    final uri = Uri.tryParse(endpoint);
    if (uri == null || uri.path != '/4T530') continue;
    final serial = uri.queryParameters['serial'];
    final name = serial == null || serial.isEmpty
        ? _prefix
        : '$_prefix · $serial';
    devices[name] = endpoint;
  }
  return devices;
}

void writeMacZenpertJob(String filename, String output, PickupPaper paper) {
  if (!macZenpertSupports(paper) || !macPickupPdfMatches(filename, paper)) {
    throw StateError('无法按 ${paper.label} 渲染取片卡 PDF');
  }
  const dotsPerMm = 12;
  final width = (paper.width * dotsPerMm).round();
  final height = (paper.height * dotsPerMm).round();
  final rowBytes = (width + 7) ~/ 8;
  final outputFile = File(output).openSync(mode: FileMode.write);
  try {
    outputFile.writeStringSync(
      'SIZE ${paper.width} mm,${paper.height} mm\r\nDIRECTION 1,0\r\n',
    );
    macPickupPdfRaster(filename, width, height, paper, (pixels, stride) {
      final source = pixels.asTypedList(stride * height);
      final bitmap = Uint8List(rowBytes * height)
        ..fillRange(0, rowBytes * height, 255);
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          if (source[y * stride + x] < 128) {
            final offset = y * rowBytes + (x >> 3);
            bitmap[offset] &= ~(128 >> (x & 7));
          }
        }
      }
      outputFile.writeStringSync('CLS\r\nBITMAP 0,0,$rowBytes,$height,0,');
      outputFile.writeFromSync(bitmap);
      outputFile.writeStringSync('\r\nPRINT 1,1\r\n');
    });
  } finally {
    outputFile.closeSync();
  }
}

bool _sending = false;

Future<void> sendMacZenpert(
  String name,
  String filename,
  PickupPaper paper,
) async {
  if (_sending) throw StateError('Zenpert 正在送打，请等待当前操作结束');
  _sending = true;
  Directory? temporary;
  try {
    final endpoint = (await macZenpertDevices())[name];
    if (endpoint == null) throw StateError('未连接所选 Zenpert，请刷新后再试');
    temporary = await Directory.systemTemp.createTemp('lvpai-zenpert-');
    final output = '${temporary.path}/pickup.tspl';
    await Isolate.run(() => writeMacZenpertJob(filename, output, paper));
    final process = await Process.start(
      '/usr/libexec/cups/backend/usb',
      [
        '1',
        Platform.environment['USER'] ?? 'lvpai',
        'Pickup card',
        '1',
        '',
        output,
      ],
      environment: {'DEVICE_URI': endpoint},
    );
    try {
      await Future.wait<void>([
        process.exitCode.then((code) {
          if (code != 0) throw StateError('USB 后端未确认送打');
        }),
        process.stdout.drain<void>(),
        process.stderr.drain<void>(),
      ]).timeout(const Duration(minutes: 3));
    } catch (_) {
      process.kill();
      throw StateError('Zenpert 送打结果无法确认，请核对已出卡片后再决定是否补打');
    }
  } finally {
    _sending = false;
    await temporary?.delete(recursive: true);
  }
}
