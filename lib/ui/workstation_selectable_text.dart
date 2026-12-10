import 'package:material_ui/material_ui.dart';

/// Copyable display text without creating an editable accessibility node.
class WorkstationSelectableText extends StatelessWidget {
  const WorkstationSelectableText(
    this.data, {
    super.key,
    this.style,
    this.textAlign,
    this.semanticsLabel,
  });

  final String data;
  final TextStyle? style;
  final TextAlign? textAlign;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    // Flutter 3.50 can send startEditing to a read-only macOS accessibility
    // node when its value changes. https://github.com/flutter/flutter/issues/196761
    final child = Text(
      data,
      style: style,
      textAlign: textAlign,
      semanticsLabel: semanticsLabel,
    );
    return SelectionArea(child: child);
  }
}
