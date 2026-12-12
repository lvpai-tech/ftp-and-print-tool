import 'dart:io';

import 'package:image/image.dart' as img;
import 'package:zxing_lib/zxing.dart';
import 'package:zxing_lib/oned.dart';

Future<File> photo(
  Directory root,
  String name, {
  String? secret,
  int color = 130,
}) async {
  final image = img.Image(width: 800, height: 300);
  img.fill(image, color: img.ColorRgb8(color, color, color));
  if (secret != null) {
    final matrix = Code128Writer().encode(
      secret,
      BarcodeFormat.code128,
      760,
      160,
    );
    img.fill(image, color: img.ColorRgb8(255, 255, 255));
    for (var y = 0; y < matrix.height; y++) {
      for (var x = 0; x < matrix.width; x++) {
        if (matrix.get(x, y)) image.setPixelRgb(x + 20, y + 110, 0, 0, 0);
      }
    }
  }
  return File('${root.path}/$name.png').writeAsBytes(img.encodePng(image));
}
