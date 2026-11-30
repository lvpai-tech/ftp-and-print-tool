import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widget_previews.dart';
import 'package:material_ui/material_ui.dart';

const _ink = Color(0xff202d2b);
const _muted = Color(0xff546760);
const _line = Color(0xffdce5e0);
const _green = Color(0xff086b54);
const _mint = Color(0xffe5f3eb);
const _workspace = Color(0xfff5f7f5);

void main() => runApp(pickupCardLayoutPreview());

@Preview(name: '取片卡排版', size: Size(1360, 900))
Widget pickupCardLayoutPreview() {
  return MaterialApp(
    title: '取片卡排版原型',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: _green).copyWith(
        primary: _green,
        onPrimary: Colors.white,
        surface: Colors.white,
        onSurface: _ink,
      ),
      fontFamilyFallback: const [
        'Noto Sans SC',
        'Microsoft YaHei UI',
        'Microsoft YaHei',
        'PingFang SC',
      ],
      scaffoldBackgroundColor: _workspace,
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: Colors.white,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 11,
        ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: _line),
        ),
      ),
    ),
    home: const _Editor(),
  );
}

enum _Part {
  sun('太阳码', Icons.qr_code_2_rounded),
  barcode('条形码', Icons.barcode_reader),
  number('编号', Icons.pin_outlined);

  const _Part(this.label, this.icon);

  final String label;
  final IconData icon;
}

enum _Mode {
  canvas('A', '画布编辑', Icons.dashboard_customize_outlined),
  form('B', '参数编辑', Icons.tune_rounded),
  steps('C', '分步配置', Icons.view_day_outlined);

  const _Mode(this.id, this.label, this.icon);

  final String id;
  final String label;
  final IconData icon;
}

typedef _Placement = ({double x, double y, double width, double height});

_Placement _place(double x, double y, double width, double height) =>
    (x: x, y: y, width: width, height: height);

String _number(double value) => value == value.roundToDouble()
    ? value.toStringAsFixed(0)
    : value.toStringAsFixed(1);

double _within(double value, double min, double max) => value.clamp(min, max);

class _Editor extends StatefulWidget {
  const _Editor();

  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  static const _initial = <_Part, _Placement>{
    _Part.sun: (x: 22, y: 32, width: 36, height: 36),
    _Part.barcode: (x: 12, y: 82, width: 56, height: 12),
    _Part.number: (x: 26, y: 101, width: 12, height: 12),
  };

  late _Mode _mode = _Mode.values.firstWhere(
    (mode) => mode.id == Uri.base.queryParameters['variant']?.toUpperCase(),
    orElse: () => _Mode.canvas,
  );
  var _width = 80.0;
  var _height = 120.0;
  var _layout = Map<_Part, _Placement>.of(_initial);
  var _selected = _Part.sun;
  var _step = 0;
  var _guides = true;
  var _marksOnly = false;
  var _dirty = false;
  var _revision = 0;

  _Placement _fit(_Part part, _Placement position) {
    var width = _within(position.width, 8, _width);
    var height = _within(position.height, 5, _height);
    if (part == _Part.sun) {
      width = _within(position.width, 8, math.min(_width, _height));
      height = width;
    }
    if (part == _Part.number) {
      final font = _within(
        position.width,
        7,
        math.min(32, _width / _Card.numberWidthPerPoint),
      );
      width = font * _Card.numberWidthPerPoint;
      height = font * _Card.numberHeightPerPoint;
    }
    return _place(
      _within(position.x, 0, math.max(0, _width - width)),
      _within(position.y, 0, math.max(0, _height - height)),
      part == _Part.number ? width / _Card.numberWidthPerPoint : width,
      part == _Part.number ? width / _Card.numberWidthPerPoint : height,
    );
  }

  void _setPaper({double? width, double? height, bool refreshFields = false}) {
    setState(() {
      _width = width == null ? _width : _within(width, 30, 300);
      _height = height == null ? _height : _within(height, 30, 400);
      _layout = _layout.map(
        (part, position) => MapEntry(part, _fit(part, position)),
      );
      _dirty = true;
      if (refreshFields) _revision++;
    });
  }

  void _changePart(
    _Part part, {
    double? x,
    double? y,
    double? width,
    double? height,
  }) {
    final current = _layout[part]!;
    final next = _fit(
      part,
      _place(
        x ?? current.x,
        y ?? current.y,
        width ?? current.width,
        height ?? current.height,
      ),
    );
    if (next == current) return;
    setState(() {
      _layout[part] = next;
      _dirty = true;
    });
  }

  void _select(_Part part) {
    if (part == _selected &&
        (_mode != _Mode.steps || _step == part.index + 1)) {
      return;
    }
    _finishEditing();
    setState(() {
      _selected = part;
      if (_mode == _Mode.steps) _step = part.index + 1;
    });
  }

  void _setStep(int step) {
    _finishEditing();
    setState(() {
      _step = step;
      if (step > 0) _selected = _Part.values[step - 1];
    });
  }

  void _finishEditing() {
    FocusManager.instance.primaryFocus?.unfocus();
    FocusManager.instance.applyFocusChangesIfNeeded();
  }

  void _setMode(_Mode mode) {
    if (mode == _mode) return;
    _finishEditing();
    setState(() => _mode = mode);
    if (Uri.base.scheme == 'http' || Uri.base.scheme == 'https') {
      SystemNavigator.routeInformationUpdated(
        uri: Uri.base.replace(
          queryParameters: {...Uri.base.queryParameters, 'variant': mode.id},
        ),
      );
    }
  }

  void _reset() {
    _finishEditing();
    setState(() {
      _width = 80;
      _height = 120;
      _layout = Map.of(_initial);
      _revision++;
      _dirty = true;
    });
  }

  void _apply() {
    _finishEditing();
    setState(() => _dirty = false);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('排版已应用到本次原型会话')));
  }

  void _testPreview() {
    _finishEditing();
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('试打预览'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '${_number(_width)} × ${_number(_height)} mm · 1 张样卡',
                  style: const TextStyle(color: _muted),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  height: 370,
                  child: _board(interactive: false, showGuides: false),
                ),
                const SizedBox(height: 12),
                const Text('示例码仅用于预览。', style: TextStyle(color: _muted)),
              ],
            ),
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  Widget _paperFields() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _Heading('纸张尺寸', icon: Icons.description_outlined),
        const SizedBox(height: 12),
        _FieldPair(
          left: _NumberInput(
            key: ValueKey('width-$_revision'),
            label: '宽度',
            unit: 'mm',
            value: _width,
            onCommit: (n) => _setPaper(width: n),
          ),
          right: _NumberInput(
            key: ValueKey('height-$_revision'),
            label: '长度',
            unit: 'mm',
            value: _height,
            onCommit: (n) => _setPaper(height: n),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final size in const [Size(80, 120), Size(100, 150)])
              ChoiceChip(
                label: Text('${_number(size.width)} × ${_number(size.height)}'),
                selected: _width == size.width && _height == size.height,
                showCheckmark: false,
                labelStyle: const TextStyle(fontSize: 12),
                selectedColor: _mint,
                side: const BorderSide(color: _line),
                onSelected: (_) => _setPaper(
                  width: size.width,
                  height: size.height,
                  refreshFields: true,
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _elementList() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _Heading('卡面元素', icon: Icons.layers_outlined),
        const SizedBox(height: 10),
        for (final part in _Part.values) ...[
          _ElementTile(
            part: part,
            selected: _selected == part,
            onTap: () => _select(part),
          ),
          if (part != _Part.values.last) const SizedBox(height: 6),
        ],
      ],
    );
  }

  Widget _partFields(_Part part, {bool title = true}) {
    final position = _layout[part]!;
    return KeyedSubtree(
      key: ValueKey((part, _revision)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title) ...[
            _Heading(part.label, icon: part.icon),
            const SizedBox(height: 4),
            const Text(
              '位置以纸张左上角为原点。',
              style: TextStyle(color: _muted, fontSize: 12),
            ),
            const SizedBox(height: 16),
          ],
          _FieldPair(
            left: _NumberInput(
              label: '左边距 X',
              unit: 'mm',
              value: position.x,
              onCommit: (n) => _changePart(part, x: n),
            ),
            right: _NumberInput(
              label: '上边距 Y',
              unit: 'mm',
              value: position.y,
              onCommit: (n) => _changePart(part, y: n),
            ),
          ),
          const SizedBox(height: 12),
          if (part == _Part.barcode)
            _FieldPair(
              left: _NumberInput(
                label: '宽度',
                unit: 'mm',
                value: position.width,
                onCommit: (n) => _changePart(part, width: n),
              ),
              right: _NumberInput(
                label: '高度',
                unit: 'mm',
                value: position.height,
                onCommit: (n) => _changePart(part, height: n),
              ),
            )
          else
            _NumberInput(
              label: part == _Part.sun ? '边长' : '字号',
              unit: part == _Part.sun ? 'mm' : 'pt',
              value: position.width,
              onCommit: (n) => _changePart(part, width: n),
            ),
          if (part == _Part.sun) ...[
            const SizedBox(height: 10),
            const Row(
              children: [
                Icon(Icons.lock_outline_rounded, size: 14, color: _muted),
                SizedBox(width: 5),
                Text('保持正方形', style: TextStyle(color: _muted, fontSize: 12)),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _board({bool interactive = true, bool? showGuides}) {
    return _Board(
      width: _width,
      height: _height,
      layout: _layout,
      selected: _selected,
      marksOnly: _marksOnly,
      interactive: interactive,
      guides: showGuides ?? _guides,
      onSelect: _select,
      onMove: (part, delta) {
        final current = _layout[part]!;
        _changePart(part, x: current.x + delta.dx, y: current.y + delta.dy);
      },
      onResize: (part, delta) {
        final current = _layout[part]!;
        final dx = part == _Part.sun && delta.dy.abs() > delta.dx.abs()
            ? delta.dy
            : delta.dx;
        _changePart(
          part,
          width:
              current.width +
              (part == _Part.number ? dx / _Card.numberWidthPerPoint : dx),
          height: current.height + delta.dy,
        );
      },
    );
  }

  Widget _canvas() {
    return _Panel(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 7),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              children: [
                const _Heading('卡面预览', icon: Icons.crop_free_rounded),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed: () => setState(() => _marksOnly = !_marksOnly),
                      child: Text(_marksOnly ? '仅码位' : '完整卡面'),
                    ),
                    Tooltip(
                      message: _guides ? '隐藏参考线' : '显示参考线',
                      child: IconButton(
                        isSelected: _guides,
                        icon: const Icon(Icons.grid_off_rounded, size: 20),
                        selectedIcon: const Icon(
                          Icons.grid_on_rounded,
                          size: 20,
                          color: _green,
                        ),
                        onPressed: () => setState(() => _guides = !_guides),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: _line),
          Expanded(child: _board()),
          const Divider(height: 1, color: _line),
          Padding(
            padding: const EdgeInsets.fromLTRB(15, 11, 15, 11),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(
                  '${_number(_width)} × ${_number(_height)} mm',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 12,
                  ),
                ),
                const Text(
                  '拖动元素调整位置，拖右下角调整大小',
                  style: TextStyle(color: _muted, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _form() {
    return _Panel(
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _paperFields(),
            const SizedBox(height: 18),
            const Divider(height: 1, color: _line),
            const SizedBox(height: 16),
            const _Heading('元素参数', icon: Icons.tune_rounded),
            const SizedBox(height: 4),
            const Text(
              '位置以纸张左上角为原点。',
              style: TextStyle(color: _muted, fontSize: 12),
            ),
            for (final part in _Part.values) ...[
              const SizedBox(height: 12),
              _ElementTile(
                part: part,
                selected: _selected == part,
                onTap: () => _select(part),
              ),
              const SizedBox(height: 9),
              _partFields(part, title: false),
            ],
          ],
        ),
      ),
    );
  }

  Widget _steps() {
    return _Panel(
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _Heading('配置步骤', icon: Icons.view_day_outlined),
            const SizedBox(height: 12),
            for (var step = 0; step < 4; step++)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _setStep(step),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 9,
                    ),
                    decoration: BoxDecoration(
                      color: _step == step ? _mint : null,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        CircleAvatar(
                          radius: 11,
                          backgroundColor: _step == step ? _green : _workspace,
                          foregroundColor: _step == step
                              ? Colors.white
                              : _muted,
                          child: Text(
                            '${step + 1}',
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                        const SizedBox(width: 9),
                        Text(step == 0 ? '纸张尺寸' : _Part.values[step - 1].label),
                      ],
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 12),
            const Divider(height: 1, color: _line),
            const SizedBox(height: 16),
            if (_step == 0)
              _paperFields()
            else
              _partFields(_Part.values[_step - 1]),
            const SizedBox(height: 16),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: _step > 0 ? () => _setStep(_step - 1) : null,
                  child: const Text('上一步'),
                ),
                FilledButton.tonal(
                  onPressed: _step < 3
                      ? () => _setStep(_step + 1)
                      : _testPreview,
                  child: Text(_step < 3 ? '下一步' : '试打预览'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _paperPanel() => _Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _paperFields(),
        const SizedBox(height: 17),
        const Divider(height: 1, color: _line),
        const SizedBox(height: 15),
        _elementList(),
      ],
    ),
  );

  Widget _inspector() => _Panel(child: _partFields(_selected));

  Widget _editorBody(bool wide, double height) {
    const gap = SizedBox(width: 14, height: 14);
    if (!wide) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_mode == _Mode.canvas) _paperPanel(),
          if (_mode == _Mode.canvas) gap,
          SizedBox(height: math.min(height, 630), child: _canvas()),
          gap,
          switch (_mode) {
            _Mode.canvas => _inspector(),
            _Mode.form => _form(),
            _Mode.steps => _steps(),
          },
        ],
      );
    }
    return SizedBox(
      height: height,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: switch (_mode) {
              _Mode.canvas => 235,
              _Mode.form => 400,
              _Mode.steps => 315,
            },
            child: switch (_mode) {
              _Mode.canvas => Align(
                alignment: Alignment.topCenter,
                child: _paperPanel(),
              ),
              _Mode.form => _form(),
              _Mode.steps => Align(
                alignment: Alignment.topCenter,
                child: _steps(),
              ),
            },
          ),
          gap,
          Expanded(child: _canvas()),
          if (_mode == _Mode.canvas) ...[
            gap,
            SizedBox(
              width: 258,
              child: Align(alignment: Alignment.topCenter, child: _inspector()),
            ),
          ],
        ],
      ),
    );
  }

  Widget _toolbar() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        TextButton(onPressed: _reset, child: const Text('恢复默认')),
        OutlinedButton.icon(
          onPressed: _testPreview,
          icon: const Icon(Icons.print_outlined, size: 18),
          label: const Text('试打预览'),
        ),
        FilledButton.icon(
          onPressed: _apply,
          icon: const Icon(Icons.check_rounded, size: 18),
          label: const Text('应用排版'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is! KeyDownEvent ||
            FocusManager.instance.primaryFocus?.context?.widget
                is EditableText) {
          return KeyEventResult.ignored;
        }
        final shift = switch (event.logicalKey) {
          LogicalKeyboardKey.arrowLeft => -1,
          LogicalKeyboardKey.arrowRight => 1,
          _ => 0,
        };
        if (shift == 0) return KeyEventResult.ignored;
        _setMode(_Mode.values[(_mode.index + shift) % _Mode.values.length]);
        return KeyEventResult.handled;
      },
      child: Scaffold(
        body: SafeArea(
          bottom: false,
          child: LayoutBuilder(
            builder: (context, bounds) {
              final wide = bounds.maxWidth >= 1040;
              final horizontal = bounds.maxWidth >= 620 ? 26.0 : 14.0;
              final height = math.max(530.0, bounds.maxHeight - 147);
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1580),
                  child: SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(
                      horizontal,
                      16,
                      horizontal,
                      18,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Row(
                          children: [
                            Icon(
                              Icons.photo_library_outlined,
                              color: _green,
                              size: 17,
                            ),
                            SizedBox(width: 7),
                            Text(
                              '工作台  /  打印取片码',
                              style: TextStyle(color: _muted, fontSize: 13),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 16,
                          runSpacing: 10,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  '取片卡排版',
                                  style: TextStyle(
                                    fontSize: 28,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Text(
                                      '示例卡面',
                                      style: TextStyle(
                                        color: _muted,
                                        fontSize: 13,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Icon(
                                      _dirty
                                          ? Icons.circle
                                          : Icons.check_circle_outline,
                                      size: 13,
                                      color: _dirty
                                          ? const Color(0xff9a630e)
                                          : _green,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      _dirty ? '有未应用的调整' : '当前排版已应用',
                                      style: const TextStyle(
                                        color: _muted,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            _toolbar(),
                          ],
                        ),
                        const SizedBox(height: 17),
                        _editorBody(wide, height),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Container(
            alignment: Alignment.center,
            height: 58,
            decoration: const BoxDecoration(
              color: Colors.white,
              border: Border(top: BorderSide(color: _line)),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '原型',
                    style: TextStyle(color: _muted, fontSize: 12),
                  ),
                  const SizedBox(width: 10),
                  for (final mode in _Mode.values) ...[
                    ChoiceChip(
                      avatar: Icon(
                        mode.icon,
                        size: 16,
                        color: _mode == mode ? _green : _muted,
                      ),
                      label: Text(mode.label),
                      selected: _mode == mode,
                      showCheckmark: false,
                      selectedColor: _mint,
                      side: const BorderSide(color: _line),
                      labelStyle: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                      onSelected: (_) => _setMode(mode),
                    ),
                    if (mode != _Mode.values.last) const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child, this.padding = const EdgeInsets.all(16)});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: padding,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: _line),
    ),
    child: child,
  );
}

class _Heading extends StatelessWidget {
  const _Heading(this.label, {required this.icon});

  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 17, color: _green),
      const SizedBox(width: 7),
      Text(
        label,
        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      ),
    ],
  );
}

class _ElementTile extends StatelessWidget {
  const _ElementTile({
    required this.part,
    required this.selected,
    required this.onTap,
  });

  final _Part part;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    child: Material(
      color: selected ? _mint : _workspace,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 9, 8),
          child: Row(
            children: [
              Icon(part.icon, size: 17, color: selected ? _green : _muted),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  part.label,
                  style: TextStyle(
                    color: selected ? _green : _ink,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: selected ? _green : _muted,
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _FieldPair extends StatelessWidget {
  const _FieldPair({required this.left, required this.right});

  final Widget left;
  final Widget right;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(child: left),
      const SizedBox(width: 8),
      Expanded(child: right),
    ],
  );
}

class _NumberInput extends StatefulWidget {
  const _NumberInput({
    super.key,
    required this.label,
    required this.unit,
    required this.value,
    required this.onCommit,
  });

  final String label;
  final String unit;
  final double value;
  final ValueChanged<double> onCommit;

  @override
  State<_NumberInput> createState() => _NumberInputState();
}

class _NumberInputState extends State<_NumberInput> {
  late final _controller = TextEditingController(text: _number(widget.value));
  late final _focus = FocusNode()..addListener(_handleFocus);
  bool _edited = false;

  void _handleFocus() {
    if (!_focus.hasFocus) _commit();
  }

  void _commit() {
    if (!_edited) return;
    _edited = false;
    final number = double.tryParse(_controller.text);
    if (number != null && number.isFinite && number != widget.value) {
      widget.onCommit((number * 10).roundToDouble() / 10);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_edited) _controller.text = _number(widget.value);
    });
  }

  @override
  void didUpdateWidget(covariant _NumberInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_edited && oldWidget.value != widget.value) {
      _controller.text = _number(widget.value);
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.only(bottom: 5),
        child: Text(
          widget.label,
          style: const TextStyle(fontSize: 12, color: _muted),
        ),
      ),
      Semantics(
        label: widget.label,
        child: TextField(
          controller: _controller,
          focusNode: _focus,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
            LengthLimitingTextInputFormatter(7),
          ],
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          decoration: InputDecoration(
            suffixText: widget.unit,
            suffixStyle: const TextStyle(fontSize: 11, color: _muted),
          ),
          onChanged: (_) => _edited = true,
          onSubmitted: (_) => _commit(),
          onTapOutside: (_) {
            _commit();
            _focus.unfocus();
          },
        ),
      ),
    ],
  );
}

class _Board extends StatelessWidget {
  const _Board({
    required this.width,
    required this.height,
    required this.layout,
    required this.selected,
    required this.marksOnly,
    required this.interactive,
    required this.guides,
    required this.onSelect,
    required this.onMove,
    required this.onResize,
  });

  final double width;
  final double height;
  final Map<_Part, _Placement> layout;
  final _Part selected;
  final bool marksOnly;
  final bool interactive;
  final bool guides;
  final ValueChanged<_Part> onSelect;
  final void Function(_Part, Offset) onMove;
  final void Function(_Part, Offset) onResize;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: const Color(0xffedf2ee),
    child: CustomPaint(
      painter: const _DotGrid(),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final scale = math.min(
            (bounds.maxWidth - 60) / width,
            (bounds.maxHeight - 66) / height,
          );
          if (scale <= 0) return const SizedBox.shrink();
          return Center(
            child: SizedBox(
              width: width * scale,
              height: height * scale,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  _Card(
                    width: width,
                    height: height,
                    scale: scale,
                    marksOnly: marksOnly,
                    guides: guides,
                    selected: interactive ? selected : null,
                    layout: layout,
                    onSelect: onSelect,
                    onMove: onMove,
                    onResize: onResize,
                  ),
                  if (interactive) ...[
                    Positioned(
                      top: -25,
                      left: 0,
                      right: 0,
                      child: Center(child: _Measure('${_number(width)} mm')),
                    ),
                    Positioned(
                      top: 0,
                      bottom: 0,
                      left: -27,
                      child: Center(
                        child: RotatedBox(
                          quarterTurns: 3,
                          child: _Measure('${_number(height)} mm'),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}

class _Measure extends StatelessWidget {
  const _Measure(this.value);

  final String value;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: const Color(0xffedf2ee),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Text(
        value,
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: _muted,
        ),
      ),
    ),
  );
}

class _Card extends StatelessWidget {
  const _Card({
    required this.width,
    required this.height,
    required this.scale,
    required this.marksOnly,
    required this.guides,
    required this.selected,
    required this.layout,
    required this.onSelect,
    required this.onMove,
    required this.onResize,
  });

  static const numberWidthPerPoint = 2.35;
  static const numberHeightPerPoint = .48;

  final double width;
  final double height;
  final double scale;
  final bool marksOnly;
  final bool guides;
  final _Part? selected;
  final Map<_Part, _Placement> layout;
  final ValueChanged<_Part> onSelect;
  final void Function(_Part, Offset) onMove;
  final void Function(_Part, Offset) onResize;

  @override
  Widget build(BuildContext context) => Positioned.fill(
    child: DecoratedBox(
      decoration: const BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Color(0x2423362c),
            blurRadius: 24,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: ClipRect(
        child: Stack(
          children: [
            if (guides)
              Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(painter: _Margin(scale * 4)),
                ),
              ),
            if (!marksOnly)
              Positioned(
                left: 0,
                right: 0,
                top: height * scale * .12,
                child: IgnorePointer(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '取 片 卡',
                        style: TextStyle(
                          fontSize: scale * math.min(width * .075, 6.1),
                          fontWeight: FontWeight.w800,
                          height: 1.15,
                        ),
                      ),
                      SizedBox(height: scale * 2),
                      Text(
                        '扫码查看你的照片',
                        style: TextStyle(
                          fontSize: scale * math.min(width * .034, 2.8),
                          color: _muted,
                          height: 1.1,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            for (final part in _Part.values.where((part) => part != selected))
              _element(part),
            if (selected != null) _element(selected!),
          ],
        ),
      ),
    ),
  );

  Widget _element(_Part part) {
    final position = layout[part]!;
    final number = part == _Part.number;
    final content = number
        ? FittedBox(
            fit: BoxFit.contain,
            alignment: Alignment.centerLeft,
            child: Text(
              'HJZX-223186',
              style: TextStyle(
                color: _ink,
                letterSpacing: .4,
                fontWeight: FontWeight.w700,
                fontSize: position.width * .3528 * scale,
              ),
            ),
          )
        : CustomPaint(
            painter: _SampleMark(part),
            child: const SizedBox.expand(),
          );
    final active = selected == part;
    return Positioned(
      key: ValueKey(part),
      left: position.x * scale,
      top: position.y * scale,
      width: position.width * scale * (number ? numberWidthPerPoint : 1),
      height: position.height * scale * (number ? numberHeightPerPoint : 1),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: selected == null
                ? content
                : Semantics(
                    label: '预览${part.label}',
                    button: true,
                    selected: active,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.move,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onSelect(part),
                        onPanStart: (_) => onSelect(part),
                        onPanUpdate: (event) =>
                            onMove(part, event.delta / scale),
                        child: content,
                      ),
                    ),
                  ),
          ),
          if (active) ...[
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: _green, width: 1.5),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              ),
            ),
            Positioned(
              left: 0,
              top: -20,
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    color: _green,
                    borderRadius: BorderRadius.circular(3),
                  ),
                  padding: const EdgeInsets.symmetric(
                    vertical: 2,
                    horizontal: 5,
                  ),
                  child: Text(
                    part.label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      height: 1.2,
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              right: 0,
              bottom: 0,
              width: 23,
              height: 22,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeDownRight,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanUpdate: (event) => onResize(part, event.delta / scale),
                  child: Align(
                    alignment: Alignment.bottomRight,
                    child: Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(2),
                        border: Border.all(color: _green, width: 1.5),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DotGrid extends CustomPainter {
  const _DotGrid();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = const Color(0xffccdad1);
    for (var x = 12.0; x < size.width; x += 16) {
      for (var y = 12.0; y < size.height; y += 16) {
        canvas.drawCircle(Offset(x, y), .7, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DotGrid oldDelegate) => false;
}

class _Margin extends CustomPainter {
  const _Margin(this.edge);

  final double edge;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xffacd0be)
      ..strokeWidth = 1;
    final rect = (Offset.zero & size).deflate(edge);
    for (var x = rect.left; x < rect.right; x += 7) {
      final end = math.min(x + 3, rect.right);
      canvas.drawLine(Offset(x, rect.top), Offset(end, rect.top), paint);
      canvas.drawLine(Offset(x, rect.bottom), Offset(end, rect.bottom), paint);
    }
    for (var y = rect.top; y < rect.bottom; y += 7) {
      final end = math.min(y + 3, rect.bottom);
      canvas.drawLine(Offset(rect.left, y), Offset(rect.left, end), paint);
      canvas.drawLine(Offset(rect.right, y), Offset(rect.right, end), paint);
    }
  }

  @override
  bool shouldRepaint(_Margin oldDelegate) => edge != oldDelegate.edge;
}

class _SampleMark extends CustomPainter {
  const _SampleMark(this.part);

  final _Part part;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = const Color(0xff192623);
    if (part == _Part.barcode) {
      final inset = size.width * .07;
      final unit = (size.width - inset * 2) / 102;
      var offset = 0;
      final random = math.Random(204);
      while (offset < 100) {
        final width = random.nextInt(3) + 1;
        canvas.drawRect(
          Rect.fromLTWH(
            inset + offset * unit,
            size.height * .09,
            width * unit,
            size.height * .82,
          ),
          paint,
        );
        offset += width + random.nextInt(2) + 1;
      }
      return;
    }
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final random = math.Random(17);
    for (var ring = 0; ring < 8; ring++) {
      final steps = 26 + ring * 4;
      for (var index = 0; index < steps; index++) {
        if (random.nextDouble() < .37) continue;
        final angle = (index + ring * .7) * 2 * math.pi / steps;
        final distance = radius * (.40 + ring * .071);
        final dot =
            center + Offset(math.cos(angle), math.sin(angle)) * distance;
        final thick = radius * (.019 + random.nextDouble() * .012);
        paint.strokeCap = StrokeCap.round;
        paint.strokeWidth = thick * 2;
        if (random.nextBool()) {
          canvas.drawCircle(dot, thick, paint);
        } else {
          canvas.drawLine(
            dot,
            dot + Offset(math.cos(angle), math.sin(angle)) * thick,
            paint,
          );
        }
      }
    }
    canvas.drawCircle(center, radius * .33, paint);
    final white = Paint()..color = Colors.white;
    canvas.drawRRect(
      RRect.fromLTRBR(
        center.dx - radius * .145,
        center.dy - radius * .095,
        center.dx + radius * .145,
        center.dy + radius * .105,
        Radius.circular(radius * .042),
      ),
      white,
    );
    canvas.drawCircle(center + Offset(0, radius * .006), radius * .059, paint);
    canvas.drawCircle(center + Offset(0, radius * .006), radius * .032, white);
  }

  @override
  bool shouldRepaint(_SampleMark oldDelegate) => part != oldDelegate.part;
}
