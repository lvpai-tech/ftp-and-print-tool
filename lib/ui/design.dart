import 'package:material_ui/material_ui.dart';

/// Shared visual tokens for the workstation shell.
abstract final class WorkstationStyle {
  static const bg = Color(0xfff5f6f8);
  static const ink = Color(0xff172230);
  static const muted = Color(0xff647181);
  static const line = Color(0xffe3e7ec);
  static const card = Color(0xffffffff);
  static const accent = Color(0xffc65313);
  static const accentSoft = Color(0xfffff2e8);
  static const ok = Color(0xff167d42);
  static const okSoft = Color(0xffeaf7ef);
  static const warn = Color(0xff8d6200);
  static const warnSoft = Color(0xfffff5d8);
  static const bad = Color(0xffb64032);
  static const badSoft = Color(0xfffdefea);
  static const radius = 12.0;
  static const brandText = Color(0xffad460e);
  static const subtle = Color(0xfff7f8fa);
  static const controlBorder = Color(0xffd9dfe6);
  static const panelShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(radius)),
    side: BorderSide(color: line),
  );
  static const controlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(8)),
  );

  static List<BoxShadow> get softShadow => [
    BoxShadow(
      color: ink.withValues(alpha: .035),
      blurRadius: 18,
      offset: const Offset(0, 6),
    ),
  ];

  static BoxDecoration surface({Color color = card}) => BoxDecoration(
    color: color,
    borderRadius: BorderRadius.circular(radius),
    border: Border.all(color: line),
    boxShadow: softShadow,
  );
}

class StatusTag extends StatelessWidget {
  const StatusTag({
    super.key,
    required this.label,
    required this.color,
    required this.soft,
  });

  final String label;
  final Color color;
  final Color soft;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: soft,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

enum WorkIcon {
  camera,
  refresh,
  search,
  copy,
  chevR,
  plus,
  moreH,
  pin,
  close,
  download,
  image,
  back,
  history,
  pause,
  play,
  addPhoto,
  sliders,
  upload,
  printer,
  folder,
}

class WorkGlyph extends StatelessWidget {
  const WorkGlyph(this.icon, {super.key, this.size = 20, this.color});
  final WorkIcon icon;
  final double size;
  final Color? color;
  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/icons/${icon.name}.png',
    width: size,
    height: size,
    excludeFromSemantics: true,
    color: color ?? IconTheme.of(context).color,
    filterQuality: FilterQuality.medium,
  );
}

class WorkTableRow extends StatelessWidget {
  const WorkTableRow({
    super.key,
    required this.flex,
    required this.cells,
    this.header = false,
  });
  final List<int> flex;
  final List<Widget> cells;
  final bool header;
  @override
  Widget build(BuildContext context) {
    assert(flex.length == cells.length);
    return Ink(
      decoration: BoxDecoration(
        color: header ? WorkstationStyle.subtle : null,
        border: header
            ? null
            : const Border(top: BorderSide(color: WorkstationStyle.line)),
      ),
      padding: EdgeInsets.symmetric(horizontal: 16, vertical: header ? 12 : 14),
      child: DefaultTextStyle.merge(
        style: TextStyle(
          color: header ? WorkstationStyle.muted : WorkstationStyle.ink,
          fontWeight: header ? FontWeight.w600 : FontWeight.w400,
          fontSize: header ? 14 : 15,
        ),
        child: Row(
          spacing: 12,
          children: [
            for (var i = 0; i < cells.length; i++)
              Expanded(flex: flex[i], child: cells[i]),
          ],
        ),
      ),
    );
  }
}
