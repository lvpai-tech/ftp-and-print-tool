import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'workstation_selectable_text.dart';

enum NoticeTone {
  info(Icons.info_outline, WorkstationStyle.ink, WorkstationStyle.subtle),
  success(
    Icons.check_circle_outline,
    WorkstationStyle.ok,
    WorkstationStyle.okSoft,
  ),
  warning(
    Icons.warning_amber_rounded,
    WorkstationStyle.warn,
    WorkstationStyle.warnSoft,
  ),
  error(Icons.error_outline, WorkstationStyle.bad, WorkstationStyle.badSoft);

  const NoticeTone(this.icon, this.foreground, this.background);
  final IconData icon;
  final Color foreground, background;
}

class WorkstationNotice extends StatelessWidget {
  const WorkstationNotice(
    this.message, {
    super.key,
    this.tone = NoticeTone.info,
  });
  final String message;
  final NoticeTone tone;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: tone.background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Icon(tone.icon, size: 18, color: tone.foreground),
          Expanded(
            child: WorkstationSelectableText(
              message,
              style: TextStyle(
                color: tone.foreground,
                fontSize: 14,
                height: 1.45,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
