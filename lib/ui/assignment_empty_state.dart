import 'package:material_ui/material_ui.dart';

import 'design.dart';

class AssignmentEmptyState extends StatelessWidget {
  const AssignmentEmptyState({
    super.key,
    required this.printing,
    required this.onRefresh,
  });

  final bool printing;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final resource = printing ? '打印点' : '上传机位';
    return Container(
      width: double.infinity,
      decoration: WorkstationStyle.surface(),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 52),
      child: Column(
        children: [
          _AssignmentIllustration(printing: printing),
          const SizedBox(height: 20),
          Text(
            '暂未分配$resource',
            textAlign: TextAlign.center,
            style: WorkText.section.copyWith(color: WorkstationStyle.ink),
          ),
          const SizedBox(height: 8),
          Text.rich(
            TextSpan(
              children: [
                const TextSpan(text: '请联系商户管理员，在商户端的'),
                TextSpan(
                  text: '「设备管理 → 机位调配」',
                  style: WorkText.action.copyWith(color: WorkstationStyle.ink),
                ),
                TextSpan(
                  text:
                      '中为当前账号分配$resource。\n分配完成后，${printing ? '刷新即可查看打印点。' : '刷新即可连接。'}',
                ),
              ],
            ),
            textAlign: TextAlign.center,
            style: WorkText.body.copyWith(color: WorkstationStyle.muted),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: onRefresh,
            icon: const WorkGlyph(WorkIcon.refresh, size: 18),
            label: Text(
              onRefresh == null
                  ? '正在刷新…'
                  : printing
                  ? '刷新打印点'
                  : '刷新机位',
            ),
          ),
        ],
      ),
    );
  }
}

class _AssignmentIllustration extends StatelessWidget {
  const _AssignmentIllustration({required this.printing});
  final bool printing;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 124,
    height: 96,
    child: Stack(
      alignment: Alignment.center,
      children: [
        const CircleAvatar(
          radius: 43,
          backgroundColor: WorkstationStyle.accentSoft,
        ),
        WorkGlyph(
          printing ? WorkIcon.printer : WorkIcon.camera,
          size: 64,
          color: WorkstationStyle.accent,
        ),
        const Positioned(
          top: 6,
          right: 8,
          child: WorkGlyph(
            WorkIcon.plus,
            size: 16,
            color: WorkstationStyle.accent,
          ),
        ),
        const Positioned(
          left: 4,
          bottom: 32,
          child: WorkGlyph(
            WorkIcon.plus,
            size: 10,
            color: WorkstationStyle.accent,
          ),
        ),
        Positioned(
          bottom: 4,
          right: 12,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: WorkstationStyle.accent,
              border: Border.all(color: WorkstationStyle.card, width: 3),
            ),
            child: Padding(
              padding: const EdgeInsets.all(9),
              child: Icon(
                printing ? Icons.link_rounded : Icons.arrow_upward_rounded,
                size: 20,
                color: WorkstationStyle.card,
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
