import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:lvpai_ftp_client/printing/native/macos_photo.dart';

void main() {
  late Directory temp;
  late File source;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('photo-color-test-');
    source = File('${temp.path}/test photo.jpg');
  });
  tearDown(() => temp.delete(recursive: true));

  for (final tagged in [true, false]) {
    for (final jpeg in [true, false]) {
      test('Mac JPEG=$jpeg ICC=$tagged 按配置转换，保留原件和方向', () async {
        final chart = image.Image(width: jpeg ? 6 : 4, height: jpeg ? 4 : 6);
        if (tagged) {
          chart.iccProfile = image.IccProfile(
            'test',
            image.IccProfileCompression.none,
            Uint8List(128),
          );
        }
        final original = jpeg ? image.encodeJpg(chart) : image.encodePng(chart);
        await source.writeAsBytes(original);
        final result = await prepareMacPrintPhoto(
          source,
          run: (tool, args) async {
            expect(tool, '/usr/bin/sips');
            expect(args.first, tagged ? '--matchTo' : '--embedProfileIfNone');
            expect(args[1], endsWith('/sRGB Profile.icc'));
            expect(
              args,
              containsAllInOrder(['format', 'png', source.path, '--out']),
            );
            await File(args.last).writeAsBytes(image.encodePng(chart));
            return ProcessResult(1, 0, '', '');
          },
        );
        expect(result.orientation, jpeg ? 4 : 3);
        expect(result.file.path, isNot(source.path));
        expect(await source.readAsBytes(), original);
      });
    }
  }

  test('转换失败或缺失输出时拒绝使用旧副本', () async {
    final bytes = image.encodePng(image.Image(width: 2, height: 2));
    await source.writeAsBytes(bytes);
    for (final code in [0, 1]) {
      await File('${source.path}.srgb.png').writeAsBytes(bytes);
      await expectLater(
        prepareMacPrintPhoto(
          source,
          run: (_, _) async => ProcessResult(1, code, '', ''),
        ),
        throwsStateError,
      );
    }
  });

  test('ColorSync 将 Display P3 样色转换为 sRGB', () async {
    final profile = File('/System/Library/ColorSync/Profiles/Display P3.icc');
    final chart = image.Image(width: 6, height: 4)
      ..clear(image.ColorRgb8(183, 135, 114))
      ..iccProfile = image.IccProfile(
        'Display P3',
        image.IccProfileCompression.none,
        // image 4.9 writes the APP2 signature, but not the sequence/count bytes.
        Uint8List.fromList([1, 1, ...await profile.readAsBytes()]),
      );
    await source.writeAsBytes(image.encodeJpg(chart, quality: 100));
    final photo = await prepareMacPrintPhoto(source);
    final pixel = image
        .decodePng(await photo.file.readAsBytes())!
        .getPixel(2, 2);
    expect(pixel.r, closeTo(192, 3));
    expect(pixel.g, closeTo(133, 3));
    expect(pixel.b, closeTo(110, 3));
  }, skip: !Platform.isMacOS);
}
