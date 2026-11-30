import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/workstation_form_dialog.dart';
import 'layout.dart';

class PickupLayoutDialog extends StatefulWidget {
  const PickupLayoutDialog({
    super.key,
    required this.initial,
    required this.codesOnly,
    required this.scenicCode,
    required this.onSave,
    required this.onTest,
  });

  final PickupLayout initial;
  final bool codesOnly;
  final String scenicCode;
  final Future<void> Function(PickupLayout) onSave;
  final Future<String?> Function(PickupLayout) onTest;

  @override
  State<PickupLayoutDialog> createState() => _PickupLayoutDialogState();
}

extension on PickupElement {
  IconData get icon => switch (this) {
    PickupElement.sun => Icons.qr_code_2_outlined,
    PickupElement.barcode => Icons.barcode_reader,
    PickupElement.number => Icons.pin_outlined,
  };
}

class _PickupLayoutDialogState extends State<PickupLayoutDialog> {
  late PickupLayout _draft = widget.initial;
  PickupElement _selection = PickupElement.sun;
  bool _busy = false;
  String? _error, _message;
  int _fieldRevision = 0;

  void _finishField() {
    FocusManager.instance.primaryFocus?.unfocus();
    FocusManager.instance.applyFocusChangesIfNeeded();
  }

  void _update(PickupLayout draft) => setState(() => _draft = draft);

  void _select(PickupElement element) {
    if (element == _selection) return;
    _finishField();
    setState(() => _selection = element);
  }

  void _drag(PickupElement element, Offset delta, {required bool resize}) {
    final position = _draft[element];
    if (!resize) {
      _update(
        _draft.adjust(
          element,
          x: position.x + delta.dx,
          y: position.y + delta.dy,
        ),
      );
      return;
    }
    final horizontal = switch (element) {
      PickupElement.sun =>
        delta.dx.abs() > delta.dy.abs() ? delta.dx : delta.dy,
      PickupElement.barcode => delta.dx,
      PickupElement.number => delta.dx / PickupLayout.numberWidthPerPoint,
    };
    _update(
      _draft.adjust(
        element,
        width: position.width + horizontal,
        height: position.height + delta.dy,
      ),
    );
  }

  Future<void> _run({required bool save}) async {
    _finishField();
    setState(() {
      _busy = true;
      _message = null;
      _error = null;
    });
    try {
      final draft = _draft;
      if (save) {
        await widget.onSave(draft);
        if (mounted) Navigator.pop(context, draft);
      } else {
        final message = await widget.onTest(draft);
        if (mounted) setState(() => _message = message);
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = switch (error) {
            StateError(:final message) ||
            FormatException(:final message) => message.toString(),
            _ => '$error',
          },
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _section(String title, List<Widget> children) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 10,
    children: [
      Text(title, style: Theme.of(context).textTheme.titleSmall),
      ...children,
    ],
  );

  Widget _field(
    String label,
    double value,
    ValueChanged<double> change, {
    String unit = 'mm',
  }) => _MeasurementField(
    key: ValueKey((label, _fieldRevision)),
    label: label,
    value: value,
    unit: unit,
    onCommit: change,
  );

  Widget _pair(Widget first, Widget second) => Row(
    spacing: 8,
    children: [
      Expanded(child: first),
      Expanded(child: second),
    ],
  );

  Widget _paperControls() => _section('纸张尺寸', [
    _pair(
      _field(
        '纸张宽度',
        _draft.paper.width,
        (value) => _update(_draft.resizePaper(width: value)),
      ),
      _field(
        '纸张长度',
        _draft.paper.height,
        (value) => _update(_draft.resizePaper(height: value)),
      ),
    ),
    const Divider(),
    for (final element in PickupElement.values)
      ListTile(
        dense: true,
        selected: element == _selection,
        selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        leading: Icon(element.icon, size: 18),
        title: Text(element.label),
        trailing: const Icon(Icons.chevron_right, size: 16),
        onTap: () => _select(element),
      ),
  ]);

  Widget _inspector() {
    final element = _selection;
    final position = _draft[element];
    return KeyedSubtree(
      key: ValueKey(element),
      child: _section(element.label, [
        const Text('位置从纸张左上角量起。'),
        _pair(
          _field(
            '左边距 X',
            position.x,
            (value) => _update(_draft.adjust(element, x: value)),
          ),
          _field(
            '上边距 Y',
            position.y,
            (value) => _update(_draft.adjust(element, y: value)),
          ),
        ),
        switch (element) {
          PickupElement.sun => _field(
            '边长',
            position.width,
            (value) => _update(_draft.adjust(element, width: value)),
          ),
          PickupElement.barcode => _pair(
            _field(
              '条形码宽度',
              position.width,
              (value) => _update(_draft.adjust(element, width: value)),
            ),
            _field(
              '条形码高度',
              position.height,
              (value) => _update(_draft.adjust(element, height: value)),
            ),
          ),
          PickupElement.number => _field(
            '字号',
            position.width,
            (value) => _update(_draft.adjust(element, width: value)),
            unit: 'pt',
          ),
        },
        if (element == PickupElement.sun) const Text('保持正方形'),
      ]),
    );
  }

  Widget _canvas(double height) => Column(
    spacing: 8,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        '卡面预览 · ${_draft.paper.label}',
        style: Theme.of(context).textTheme.titleSmall,
      ),
      SizedBox(
        height: height,
        child: _PickupCardCanvas(
          layout: _draft,
          selection: _selection,
          codesOnly: widget.codesOnly,
          sampleNumber: '${widget.scenicCode.toUpperCase()}-000000',
          onSelect: _select,
          onDrag: _drag,
        ),
      ),
      const Text('示意图。拖动元素调整位置，拖右下角调整大小。'),
      if (_elementsOverlap)
        Text(
          '卡面元素有重叠，请检查码位。',
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
    ],
  );

  bool get _elementsOverlap {
    final frames = PickupElement.values.map((element) {
      final position = _draft[element];
      final extent = PickupLayout.extent(element, position);
      return Rect.fromLTWH(position.x, position.y, extent.width, extent.height);
    }).toList();
    return frames[0].overlaps(frames[1]) ||
        frames[0].overlaps(frames[2]) ||
        frames[1].overlaps(frames[2]);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: WorkstationFormDialog(
      title: '取片卡排版',
      width: 1180,
      canClose: !_busy,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          IgnorePointer(
            ignoring: _busy,
            child: LayoutBuilder(
              builder: (context, bounds) {
                final canvasHeight = (MediaQuery.sizeOf(context).height - 205)
                    .clamp(280.0, 560.0);
                if (bounds.maxWidth < 820) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 18,
                    children: [
                      _paperControls(),
                      _canvas(math.min(canvasHeight, 420)),
                      _inspector(),
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 16,
                  children: [
                    SizedBox(width: 215, child: _paperControls()),
                    Expanded(child: _canvas(canvasHeight)),
                    SizedBox(width: 250, child: _inspector()),
                  ],
                );
              },
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_error case final error?)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (_message case final message?) Text(message),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy
              ? null
              : () {
                  _finishField();
                  setState(() {
                    _draft = PickupLayout.standard;
                    _fieldRevision++;
                  });
                },
          child: const Text('恢复默认'),
        ),
        OutlinedButton.icon(
          onPressed: _busy ? null : () => _run(save: false),
          icon: const Icon(Icons.print_outlined),
          label: const Text('试打一张'),
        ),
        FilledButton(
          onPressed: _busy ? null : () => _run(save: true),
          child: const Text('应用排版'),
        ),
      ],
    ),
  );
}

class _MeasurementField extends StatefulWidget {
  const _MeasurementField({
    super.key,
    required this.label,
    required this.value,
    required this.unit,
    required this.onCommit,
  });

  final String label, unit;
  final double value;
  final ValueChanged<double> onCommit;

  @override
  State<_MeasurementField> createState() => _MeasurementFieldState();
}

class _MeasurementFieldState extends State<_MeasurementField> {
  late final _controller = TextEditingController(
    text: pickupMeasurement(widget.value),
  );
  late final _focus = FocusNode()..addListener(_onFocus);
  bool _edited = false;

  void _onFocus() {
    if (!_focus.hasFocus) _commit();
  }

  void _commit() {
    if (!_edited) return;
    _edited = false;
    final number = double.tryParse(_controller.text);
    if (number != null && number.isFinite) {
      widget.onCommit((number * 10).roundToDouble() / 10);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_edited) {
        _controller.text = pickupMeasurement(widget.value);
      }
    });
  }

  @override
  void didUpdateWidget(covariant _MeasurementField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_edited && widget.value != oldWidget.value) {
      _controller.text = pickupMeasurement(widget.value);
    }
  }

  @override
  void dispose() {
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
    controller: _controller,
    focusNode: _focus,
    keyboardType: const TextInputType.numberWithOptions(decimal: true),
    inputFormatters: [
      TextInputFormatter.withFunction(
        (oldValue, newValue) => RegExp(r'^\d*(\.\d*)?$').hasMatch(newValue.text)
            ? newValue
            : oldValue,
      ),
      LengthLimitingTextInputFormatter(7),
    ],
    decoration: InputDecoration(
      labelText: widget.label,
      suffixText: widget.unit,
      isDense: true,
      border: const OutlineInputBorder(),
    ),
    onChanged: (_) => _edited = true,
    onSubmitted: (_) => _commit(),
    onTapOutside: (_) {
      _commit();
      _focus.unfocus();
    },
  );
}

class _PickupCardCanvas extends StatelessWidget {
  const _PickupCardCanvas({
    required this.layout,
    required this.selection,
    required this.codesOnly,
    required this.sampleNumber,
    required this.onSelect,
    required this.onDrag,
  });

  final PickupLayout layout;
  final PickupElement selection;
  final bool codesOnly;
  final String sampleNumber;
  final ValueChanged<PickupElement> onSelect;
  final void Function(PickupElement, Offset, {required bool resize}) onDrag;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(10),
    ),
    child: LayoutBuilder(
      builder: (context, bounds) {
        final paper = layout.paper;
        final scale = math.min(
          (bounds.maxWidth - 44) / paper.width,
          (bounds.maxHeight - 42) / paper.height,
        );
        if (scale <= 0) return const SizedBox.shrink();
        final elements = [
          ...PickupElement.values.where((element) => element != selection),
          selection,
        ];
        return Center(
          child: Container(
            width: paper.width * scale,
            height: paper.height * scale,
            clipBehavior: Clip.hardEdge,
            decoration: const BoxDecoration(
              color: Colors.white,
              boxShadow: [
                BoxShadow(
                  color: Color(0x2423362c),
                  blurRadius: 14,
                  offset: Offset(0, 4),
                ),
              ],
            ),
            child: Stack(
              children: [
                if (!codesOnly)
                  Positioned(
                    top: 4 * scale,
                    left: 4 * scale,
                    right: 4 * scale,
                    height: 11 * scale,
                    child: IgnorePointer(
                      child: Row(
                        children: [
                          Image.asset(
                            'assets/branding/zhenji-brand.png',
                            width: math.min(25, paper.width * .4) * scale,
                          ),
                          const Spacer(),
                          Text(
                            '取片卡',
                            style: TextStyle(
                              color: Colors.black,
                              fontSize: 3.5 * scale,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                Positioned.fill(
                  child: IgnorePointer(
                    child: Padding(
                      padding: EdgeInsets.all(4 * scale),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          border: Border.all(color: const Color(0xffc6dbce)),
                        ),
                      ),
                    ),
                  ),
                ),
                for (final element in elements)
                  _element(context, element, scale),
              ],
            ),
          ),
        );
      },
    ),
  );

  Widget _element(BuildContext context, PickupElement element, double scale) {
    final position = layout[element];
    final bounds = PickupLayout.extent(element, position);
    final color = Theme.of(context).colorScheme.primary;
    final selected = element == selection;
    final mark = switch (element) {
      PickupElement.sun => const SizedBox.expand(
        child: CustomPaint(painter: _SunSample()),
      ),
      PickupElement.barcode => const SizedBox.expand(
        child: CustomPaint(painter: _BarcodeSample()),
      ),
      PickupElement.number => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.topLeft,
        child: Text(
          sampleNumber,
          style: TextStyle(
            color: Colors.black,
            fontSize: position.width * .3528 * scale,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    };
    return Positioned(
      key: ValueKey(element),
      left: position.x * scale,
      top: position.y * scale,
      width: bounds.width * scale,
      height: bounds.height * scale,
      child: Stack(
        children: [
          Positioned.fill(
            child: Semantics(
              label: '预览${element.label}',
              selected: selected,
              child: MouseRegion(
                cursor: SystemMouseCursors.move,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onSelect(element),
                  onPanStart: (_) => onSelect(element),
                  onPanUpdate: (e) =>
                      onDrag(element, e.delta / scale, resize: false),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      border: selected
                          ? Border.all(color: color, width: 1.5)
                          : null,
                    ),
                    child: mark,
                  ),
                ),
              ),
            ),
          ),
          if (selected)
            Positioned(
              right: 0,
              bottom: 0,
              width: math.min(22, bounds.width * scale),
              height: math.min(20, bounds.height * scale),
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeDownRight,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanUpdate: (e) =>
                      onDrag(element, e.delta / scale, resize: true),
                  child: Align(
                    alignment: Alignment.bottomRight,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        border: Border.all(color: color, width: 1.5),
                      ),
                      child: const SizedBox.square(dimension: 9),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SunSample extends CustomPainter {
  const _SunSample();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = const Color(0xff202d2b);
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final pattern = math.Random(17);
    for (var ring = 0; ring < 8; ring++) {
      final count = 26 + ring * 4;
      for (var dot = 0; dot < count; dot++) {
        if (pattern.nextDouble() < .35) continue;
        final angle = (dot + ring * .7) * 2 * math.pi / count;
        final distance = radius * (.4 + ring * .075);
        canvas.drawCircle(
          center + Offset(math.cos(angle), math.sin(angle)) * distance,
          radius * (.02 + pattern.nextDouble() * .01),
          paint,
        );
      }
    }
    canvas.drawCircle(center, radius * .3, paint);
    canvas.drawCircle(center, radius * .115, Paint()..color = Colors.white);
    canvas.drawCircle(center, radius * .067, paint);
  }

  @override
  bool shouldRepaint(_SunSample oldDelegate) => false;
}

class _BarcodeSample extends CustomPainter {
  const _BarcodeSample();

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
  bool shouldRepaint(_BarcodeSample oldDelegate) => false;
}
