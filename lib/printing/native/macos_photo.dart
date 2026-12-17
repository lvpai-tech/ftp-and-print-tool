import 'dart:io';
import 'dart:isolate';

import 'package:image/image.dart' as image;

typedef MacPrintPhoto = ({File file, int orientation});

const _srgb = '/System/Library/ColorSync/Profiles/sRGB Profile.icc';

({bool tagged, int orientation}) _inspect(String path) {
  final bytes = File(path).readAsBytesSync();
  final decoder = image.findDecoderForData(bytes);
  if (decoder is! image.JpegDecoder && decoder is! image.PngDecoder) {
    throw StateError('系统照片送打仅支持 JPEG 或 PNG');
  }
  final decoded = decoder!.decode(bytes);
  if (decoded == null) throw StateError('无法读取待打印照片');
  final exif = decoded.exif.imageIfd.orientation ?? 1;
  final landscape = exif >= 5 && exif <= 8
      ? decoded.height > decoded.width
      : decoded.width > decoded.height;
  return (tagged: decoded.iccProfile != null, orientation: landscape ? 4 : 3);
}

// The caller owns the per-job temporary directory, including this lossless copy.
Future<MacPrintPhoto> prepareMacPrintPhoto(
  File source, {
  Future<ProcessResult> Function(String, List<String>) run = Process.run,
}) async {
  final path = source.absolute.path;
  final info = await Isolate.run(() => _inspect(path));
  final output = File('$path.srgb.png');
  if (await output.exists()) await output.delete();
  final result = await run('/usr/bin/sips', [
    info.tagged ? '--matchTo' : '--embedProfileIfNone',
    _srgb,
    '--setProperty',
    'format',
    'png',
    path,
    '--out',
    output.path,
  ]);
  if (result.exitCode != 0 || !await output.exists()) {
    throw StateError('照片转换为 sRGB 失败，请检查系统 ColorSync 配置（${result.exitCode}）');
  }
  final png = image.PngDecoder().startDecode(await output.readAsBytes());
  if (png == null || png.width < 1 || png.height < 1) {
    throw StateError('无法读取转换后的 sRGB 照片');
  }
  return (file: output, orientation: info.orientation);
}
