import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

const pickupSunSample = AssetImage(
  'assets/printing/wechat-mini-program-demo-code.png',
);

class PickupBarcodeSample extends CustomPainter {
  const PickupBarcodeSample();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.black;
    final unit = size.width / 122;
    final bars = math.Random(204);
    for (var i = 10; i < 110;) {
      final width = bars.nextInt(3) + 1;
      canvas.drawRect(
        Rect.fromLTWH(i * unit, 0, width * unit, size.height),
        paint,
      );
      i += width + bars.nextInt(2) + 1;
    }
  }

  @override
  bool shouldRepaint(PickupBarcodeSample oldDelegate) => false;
}
