import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/workstation_form_dialog.dart';
import 'layout.dart';
import 'preview_marks.dart';

class PickupLayoutDialog extends StatefulWidget {
  const PickupLayoutDialog({
    super.key,
    required this.initial,
    required this.scenicCode,
    required this.onSave,
    required this.onTest,
  });

  final PickupLayout initial;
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

  void _centerHorizontally() {
    _finishField();
    final element = _selection;
    final width = PickupLayout.extent(element, _draft[element]).width;
    _update(_draft.adjust(element, x: (_draft.paper.width - width) / 2));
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
    int stepTenths = 1,
  }) => _MeasurementField(
    key: ValueKey((label, _fieldRevision)),
    label: label,
    value: value,
    unit: unit,
    stepTenths: stepTenths,
    enabled: !_busy,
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
        stepTenths: 10,
      ),
      _field(
        '纸张长度',
        _draft.paper.height,
        (value) => _update(_draft.resizePaper(height: value)),
        stepTenths: 10,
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
            stepTenths: 10,
          ),
        },
        if (element == PickupElement.sun) const Text('保持正方形'),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: _busy ? null : _centerHorizontally,
            icon: const Icon(Icons.align_horizontal_center),
            label: const Text('左右居中'),
          ),
        ),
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
          sampleNumber: '${widget.scenicCode.toUpperCase()}-000000',
          onSelect: _select,
          onDrag: _drag,
        ),
      ),
      const Text('太阳码使用微信小程序示例码。拖动元素调整位置，拖右下角调整大小。'),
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
    required this.stepTenths,
    required this.enabled,
    required this.onCommit,
  });

  final String label, unit;
  final double value;
  final int stepTenths;
  final bool enabled;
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

  void _commit({int deltaTenths = 0}) {
    if (!_edited && deltaTenths == 0) return;
    final entered = _edited ? double.tryParse(_controller.text) : widget.value;
    _edited = false;
    if (entered != null || deltaTenths != 0) {
      final value = entered ?? widget.value;
      if (value.isFinite) {
        widget.onCommit(((value * 10).round() + deltaTenths) / 10);
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncText();
    });
  }

  void _syncText() {
    final text = pickupMeasurement(widget.value);
    if (_edited || _controller.text == text) return;
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  @override
  void didUpdateWidget(covariant _MeasurementField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != oldWidget.value) _syncText();
  }

  @override
  void dispose() {
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  Widget _stepButton(String tooltip, IconData icon, int deltaTenths) =>
      IconButton(
        tooltip: '$tooltip${widget.label}',
        icon: Icon(icon, size: 16),
        style: IconButton.styleFrom(
          minimumSize: Size.zero,
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
        ),
        onPressed: widget.enabled
            ? () => _commit(deltaTenths: deltaTenths)
            : null,
      );

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
          _commit(deltaTenths: widget.stepTenths),
      const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
          _commit(deltaTenths: -widget.stepTenths),
    },
    child: TextField(
      controller: _controller,
      focusNode: _focus,
      groupId: _focus,
      enabled: widget.enabled,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
      inputFormatters: [
        TextInputFormatter.withFunction(
          (oldValue, newValue) =>
              RegExp(r'^\d*(\.\d*)?$').hasMatch(newValue.text)
              ? newValue
              : oldValue,
        ),
        LengthLimitingTextInputFormatter(7),
      ],
      decoration: InputDecoration(
        labelText: widget.label,
        isDense: true,
        contentPadding: const EdgeInsets.fromLTRB(9, 12, 0, 12),
        border: const OutlineInputBorder(),
        suffixIconConstraints: const BoxConstraints(minHeight: 44),
        suffixIcon: TextFieldTapRegion(
          groupId: _focus,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(widget.unit, style: Theme.of(context).textTheme.labelSmall),
              SizedBox(
                width: 30,
                height: 44,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: _stepButton(
                        '增加',
                        Icons.keyboard_arrow_up_rounded,
                        widget.stepTenths,
                      ),
                    ),
                    Expanded(
                      child: _stepButton(
                        '减少',
                        Icons.keyboard_arrow_down_rounded,
                        -widget.stepTenths,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      onChanged: (_) => _edited = true,
      onSubmitted: (_) => _commit(),
      onTapOutside: (_) {
        _commit();
        _focus.unfocus();
      },
    ),
  );
}

class _PickupCardCanvas extends StatelessWidget {
  const _PickupCardCanvas({
    required this.layout,
    required this.selection,
    required this.sampleNumber,
    required this.onSelect,
    required this.onDrag,
  });

  final PickupLayout layout;
  final PickupElement selection;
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
      PickupElement.sun => const Image(
        image: pickupSunSample,
        fit: BoxFit.contain,
      ),
      PickupElement.barcode => const SizedBox.expand(
        child: CustomPaint(painter: PickupBarcodeSample()),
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
