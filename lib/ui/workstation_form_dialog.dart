import 'package:material_ui/material_ui.dart';

import 'design.dart';

class WorkstationFormDialog extends StatelessWidget {
  const WorkstationFormDialog({
    super.key,
    required this.title,
    required this.content,
    required this.actions,
    this.titleLeading,
    this.width = 460,
    this.canClose = true,
    this.scrollContent = true,
  });

  final String title;
  final Widget content;
  final List<Widget> actions;
  final Widget? titleLeading;
  final double width;
  final bool canClose;
  final bool scrollContent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    const buttonShape = WorkstationStyle.controlShape;
    const buttonPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 8);

    return Dialog(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: colors.shadow.withValues(alpha: 0.24),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      constraints: BoxConstraints.tightFor(width: width),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 12, 0),
            child: Row(
              children: [
                if (titleLeading case final leading?) ...[
                  leading,
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Semantics(
                    namesRoute: true,
                    header: true,
                    child: Text(
                      title,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '关闭弹窗',
                  onPressed: canClose
                      ? () => Navigator.of(context).maybePop()
                      : null,
                  icon: const WorkGlyph(WorkIcon.close),
                ),
              ],
            ),
          ),
          Flexible(
            child: scrollContent
                ? SingleChildScrollView(
                    primary: false,
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                    child: content,
                  )
                : Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                    child: content,
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: FilledButtonTheme(
              data: FilledButtonThemeData(
                style: FilledButton.styleFrom(
                  shape: buttonShape,
                  minimumSize: const Size(0, 40),
                  padding: buttonPadding,
                ),
              ),
              child: OutlinedButtonTheme(
                data: OutlinedButtonThemeData(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colors.onSurface,
                    side: BorderSide(color: colors.outlineVariant),
                    shape: buttonShape,
                    minimumSize: const Size(0, 40),
                    padding: buttonPadding,
                  ),
                ),
                child: OverflowBar(
                  alignment: MainAxisAlignment.end,
                  overflowAlignment: OverflowBarAlignment.end,
                  spacing: 8,
                  overflowSpacing: 8,
                  children: actions,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
