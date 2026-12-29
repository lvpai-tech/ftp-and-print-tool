import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'design.dart';
import 'workstation_activity_icon.dart';

export 'workstation_activity_icon.dart' show ModuleActivity;

typedef ModuleStatus = (String, ModuleActivity);

const workstationBackground = WorkstationStyle.bg;
const workstationInk = WorkstationStyle.ink;
const workstationWideWidth = 800.0;

enum WorkModule {
  upload('上传照片', '指定文件夹中的新照片会自动上传', '查看上传', WorkIcon.upload),
  print('打印照片', '查看待打印照片，核对后打印', '进入打印', WorkIcon.printer),
  pickupCards('打印取片码', '', '', null),
  stickers('贴纸排版', '', '', WorkIcon.image);

  const WorkModule(this.label, this.description, this.action, this.icon);

  final String label, description, action;
  final WorkIcon? icon;
}

class WorkstationHome extends StatelessWidget {
  const WorkstationHome({
    super.key,
    required this.uploadStatus,
    required this.printStatus,
    required this.onOpen,
  });

  final ModuleStatus uploadStatus, printStatus;
  final ValueChanged<WorkModule> onOpen;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final wide = bounds.maxWidth >= workstationWideWidth;
      final spacious = bounds.maxWidth >= 1050;
      final cards = [
        _ModuleCard(
          module: WorkModule.upload,
          status: uploadStatus,

          spacious: spacious,
          onTap: () => onOpen(WorkModule.upload),
        ),
        _ModuleCard(
          module: WorkModule.print,
          status: printStatus,

          spacious: spacious,
          onTap: () => onOpen(WorkModule.print),
        ),
      ];
      return SingleChildScrollView(
        padding: EdgeInsets.symmetric(
          horizontal: wide ? 40 : 16,
          vertical: spacious ? 48 : 28,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1120),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: spacious ? 32 : 24,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 16,
                  runSpacing: 8,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        '照片工作台',
                        style: WorkText.page.copyWith(
                          color: WorkstationStyle.ink,
                        ),
                      ),
                    ),
                    if (Platform.isWindows || Platform.isMacOS)
                      OutlinedButton.icon(
                        key: const ValueKey('open-stickers'),
                        onPressed: () => onOpen(WorkModule.stickers),
                        icon: const WorkGlyph(WorkIcon.image),
                        label: const Text('贴纸排版与打印'),
                      ),
                  ],
                ),
                if (wide)
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 24,
                      children: [
                        for (final card in cards) Expanded(child: card),
                      ],
                    ),
                  )
                else
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 16,
                    children: cards,
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _ModuleCard extends StatelessWidget {
  const _ModuleCard({
    required this.module,
    required this.status,
    required this.spacious,
    required this.onTap,
  });

  final WorkModule module;
  final ModuleStatus status;
  final bool spacious;
  bool get active => status.$2.enabled;
  bool get error => status.$2 == ModuleActivity.error;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(12)),
      side: BorderSide(color: WorkstationStyle.line),
    ),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      canRequestFocus: false,
      excludeFromSemantics: true,
      child: Padding(
        padding: spacious
            ? const EdgeInsets.symmetric(horizontal: 28, vertical: 24)
            : const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 20),
              child: Row(
                spacing: 16,
                children: [
                  WorkstationActivityIcon(
                    icon: module.icon!,
                    activity: status.$2,
                    spacious: spacious,
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 6,
                      children: [
                        Text(
                          module.label,
                          style: WorkText.section.copyWith(
                            color: WorkstationStyle.ink,
                          ),
                        ),
                        Text(
                          module.description,
                          style: WorkText.body.copyWith(
                            color: WorkstationStyle.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Divider(height: 1, color: WorkstationStyle.line),
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: error
                          ? WorkstationStyle.badSoft
                          : active
                          ? WorkstationStyle.okSoft
                          : WorkstationStyle.bg,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8,
                      children: [
                        Icon(
                          Icons.circle,
                          size: 10,
                          color: error
                              ? WorkstationStyle.bad
                              : active
                              ? WorkstationStyle.ok
                              : WorkstationStyle.muted,
                        ),
                        Flexible(
                          child: Text(
                            status.$1,
                            key: ValueKey('status-${module.name}'),
                            style: WorkText.body.copyWith(
                              color: error
                                  ? WorkstationStyle.bad
                                  : active
                                  ? WorkstationStyle.ok
                                  : WorkstationStyle.ink,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                FilledButton(
                  key: ValueKey('open-${module.name}'),
                  onPressed: onTap,
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
                  child: Text(module.action),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
