import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'design.dart';

enum ModuleActivity {
  off,
  idle,
  running,
  error;

  bool get enabled => this == idle || this == running;
}

class WorkstationActivityIcon extends StatefulWidget {
  const WorkstationActivityIcon({
    super.key,
    required this.icon,
    required this.activity,
    required this.spacious,
  }) : assert(icon == WorkIcon.upload || icon == WorkIcon.printer);

  final WorkIcon icon;
  final ModuleActivity activity;
  final bool spacious;

  @override
  State<WorkstationActivityIcon> createState() => _ActivityIconState();
}

class _ActivityIconState extends State<WorkstationActivityIcon>
    with SingleTickerProviderStateMixin {
  late final _cycle = AnimationController(vsync: this);
  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(WorkstationActivityIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activity != widget.activity ||
        oldWidget.icon != widget.icon) {
      _sync();
    }
  }

  void _sync() {
    if (_reduceMotion || !widget.activity.enabled) {
      _cycle.stop();
      return;
    }
    final ms = widget.activity == ModuleActivity.idle
        ? 2000
        : widget.icon == WorkIcon.upload
        ? 1400
        : 1650;
    final duration = Duration(milliseconds: ms);
    if (_cycle.isAnimating && _cycle.duration == duration) return;
    _cycle.duration = duration;
    _cycle.repeat();
  }

  @override
  void dispose() {
    _cycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final side = widget.spacious ? 64.0 : 48.0;
    final color = switch (widget.activity) {
      ModuleActivity.error => WorkstationStyle.bad,
      ModuleActivity.off => WorkstationStyle.muted,
      _ => WorkstationStyle.accent,
    };
    if (!widget.activity.enabled || _reduceMotion) {
      return Container(
        width: side,
        height: side,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: switch (widget.activity) {
            ModuleActivity.error => WorkstationStyle.badSoft,
            ModuleActivity.off => WorkstationStyle.bg,
            _ => WorkstationStyle.accentSoft,
          },
          borderRadius: BorderRadius.circular(12),
        ),
        child: WorkGlyph(widget.icon, size: side * 42 / 64, color: color),
      );
    }
    // Include the halo in the repaint boundary without displacing the title.
    return SizedBox.square(
      dimension: side,
      child: OverflowBox(
        minWidth: side + 24,
        maxWidth: side + 24,
        minHeight: side + 24,
        maxHeight: side + 24,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _ActivityPainter(
              _cycle,
              widget.icon,
              widget.activity == ModuleActivity.running,
            ),
          ),
        ),
      ),
    );
  }
}

class _ActivityPainter extends CustomPainter {
  _ActivityPainter(this.cycle, this.icon, this.running) : super(repaint: cycle);
  final Animation<double> cycle;
  final WorkIcon icon;
  final bool running;

  @override
  void paint(Canvas canvas, Size size) {
    final t = cycle.value;
    final side = size.width - 24;
    final center = size.center(Offset.zero);
    final tile = RRect.fromRectAndRadius(
      Rect.fromCenter(center: center, width: side, height: side),
      const Radius.circular(12),
    );
    final pulse = math.pow(math.sin(math.pi * t), 2).toDouble();
    final wave = Curves.easeOut.transform(t);
    final alpha = math.min(t / .15, (1 - t) / .85) * .85;
    final halo = tile.inflate(side * .145 * wave);
    final paint = Paint()..color = const Color(0xffffead9);
    canvas.drawRRect(tile, paint);
    canvas.drawRRect(
      halo,
      paint..color = const Color(0xffffb671).withValues(alpha: alpha * .35),
    );
    paint
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = const Color(0xffed762a).withValues(alpha: alpha);
    canvas.drawRRect(halo, paint);
    canvas.save();
    final scale = side * 42 / 64 / 24;
    canvas.translate(center.dx - 12 * scale, center.dy - 12 * scale);
    canvas.scale(scale);
    paint
      ..color = WorkstationStyle.accent
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 1.8;
    if (icon == WorkIcon.upload) {
      _upload(canvas, paint, t, pulse);
    } else {
      _printer(canvas, paint, t, pulse);
    }
    canvas.restore();
  }

  // Match the 24-unit paths in tool/render-icons.mjs, split at moving parts.
  void _upload(Canvas canvas, Paint paint, double t, double pulse) {
    final cloud = Path()
      ..moveTo(7, 16)
      ..lineTo(6, 16)
      ..arcToPoint(const Offset(5.8, 7), radius: const Radius.circular(4.5))
      ..arcToPoint(const Offset(18, 7), radius: const Radius.circular(6.5))
      ..arcToPoint(const Offset(18, 16), radius: const Radius.circular(4.5))
      ..lineTo(17, 16);
    canvas.drawPath(cloud, paint);
    final rise = running ? 2 - 6 * Curves.easeInOut.transform(t) : 0.0;
    if (running) {
      paint.color = WorkstationStyle.accent.withValues(
        alpha: math.min(1.0, math.min(t, 1 - t) * 5),
      );
    }
    canvas.drawPath(
      Path()
        ..moveTo(12, 16 + rise)
        ..lineTo(12, 9 + rise)
        ..moveTo(9, 12 + rise)
        ..lineTo(12, 9 + rise)
        ..lineTo(15, 12 + rise),
      paint,
    );
    for (var i = 0; i < 2; i++) {
      final strength = i == 0
          ? pulse
          : math.pow(math.sin(math.pi * (t - .12)), 2).toDouble();
      final half = (i == 0 ? 4 : 2) * (.62 + .56 * strength);
      final y = 19.0 + 3 * i;
      paint.color = WorkstationStyle.accent.withValues(
        alpha: .3 + .7 * strength,
      );
      canvas.drawLine(Offset(12 - half, y), Offset(12 + half, y), paint);
    }
  }

  void _printer(Canvas canvas, Paint paint, double t, double pulse) {
    canvas.drawPath(
      Path()
        ..moveTo(6, 8)
        ..lineTo(6, 3)
        ..lineTo(18, 3)
        ..lineTo(18, 8)
        ..moveTo(6, 17)
        ..lineTo(3, 17)
        ..lineTo(3, 10)
        ..quadraticBezierTo(3, 8, 5, 8)
        ..lineTo(19, 8)
        ..quadraticBezierTo(21, 8, 21, 10)
        ..lineTo(21, 17)
        ..lineTo(18, 17)
        ..moveTo(6, 14)
        ..lineTo(18, 14),
      paint,
    );
    final y = running
        ? 15 + 8 * Curves.easeInOut.transform(math.min(1.0, t / .75))
        : 21.0;
    if (running) {
      paint.color = WorkstationStyle.accent.withValues(
        alpha: math.min(1.0, math.min(t, 1 - t) * 7),
      );
    }
    canvas.drawPath(
      Path()
        ..moveTo(6, 14)
        ..lineTo(6, y)
        ..lineTo(18, y)
        ..lineTo(18, 14),
      paint,
    );
    paint
      ..style = PaintingStyle.fill
      ..color = WorkstationStyle.accent.withValues(alpha: .38 + .62 * pulse);
    canvas.drawCircle(const Offset(17.25, 11), 1 + .85 * pulse, paint);
  }

  @override
  bool shouldRepaint(_ActivityPainter oldDelegate) =>
      oldDelegate.cycle != cycle ||
      oldDelegate.icon != icon ||
      oldDelegate.running != running;
}
