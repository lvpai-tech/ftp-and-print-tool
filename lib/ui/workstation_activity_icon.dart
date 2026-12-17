import 'package:material_ui/material_ui.dart';

import 'design.dart';

enum ModuleActivity {
  off,
  idle,
  running,
  error;

  bool get enabled => this == idle || this == running;
}

class WorkstationActivityIcon extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final side = spacious ? 64.0 : 48.0;
    final name = icon == WorkIcon.upload ? 'upload' : 'print';
    final animate =
        activity.enabled && !MediaQuery.disableAnimationsOf(context);
    final variant = animate ? 'active' : 'static';
    return Container(
      width: side,
      height: side,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: switch (activity) {
          ModuleActivity.error => WorkstationStyle.badSoft,
          ModuleActivity.off => WorkstationStyle.bg,
          _ => WorkstationStyle.accentSoft,
        },
        borderRadius: BorderRadius.circular(12),
      ),
      child: Image.asset(
        'assets/icons/home-$name-$variant.webp',
        width: side * 42 / 64,
        height: side * 42 / 64,
        color: switch (activity) {
          ModuleActivity.error => WorkstationStyle.bad,
          ModuleActivity.off => WorkstationStyle.muted,
          _ => null,
        },
        excludeFromSemantics: true,
        gaplessPlayback: true,
      ),
    );
  }
}
