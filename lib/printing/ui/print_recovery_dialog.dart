import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../../ui/workstation_form_dialog.dart';
import '../../ui/dropdown_field.dart';
import '../print_bridge.dart';
import 'design.dart';

class PrintRecoveryDialog extends StatefulWidget {
  const PrintRecoveryDialog({
    super.key,
    required this.bridge,
    required this.jobId,
    required this.perform,
  });

  final PrintBridge bridge;
  final String jobId;
  final Perform perform;

  @override
  State<PrintRecoveryDialog> createState() => _PrintRecoveryDialogState();
}

class _PrintRecoveryDialogState extends State<PrintRecoveryDialog> {
  late final _details = widget.bridge.call('recoveryDetails', [widget.jobId]);
  final _choices = <int, bool>{};
  bool _selected(Map sheet) =>
      _choices[sheet['index']] ?? (sheet['state'] == 'READY');

  bool _verified = false;
  bool _sending = false;
  String? _target;

  Future<void> _submit(
    List<int> indexes,
    String? printer, [
    Map? conflict,
  ]) async {
    setState(() => _sending = true);
    final done = await widget.perform('recoverPrintJob', [
      widget.jobId,
      indexes,
      if (conflict != null || printer != null) printer,
      ?conflict,
    ]);
    if (!mounted) return;
    setState(() => _sending = false);
    if (done) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<dynamic>(
    future: _details,
    builder: (context, snapshot) {
      final details = snapshot.data as Map?;
      final sheets = (details?['sheets'] as List? ?? const []).cast<Map>();
      final indexes = [
        for (final sheet in sheets)
          if (_selected(sheet)) sheet['index'] as int,
      ];
      final conflict = details?['resultConflict'] as Map?;
      final awaitingResult = details?['resultPending'] == true;
      final showSelection = sheets.isNotEmpty && !awaitingResult;
      final original = details?['originalPrinter'];
      final occupied =
          widget.bridge.state['occupiedPrinters'] as List? ?? const [];
      final devices = (details?['printers'] as List?)?.cast<Map>();
      final options = <String, String>{
        for (final device in devices ?? const [])
          if (!occupied.contains(device['printer']))
            device['printer'] as String:
                '${device['printer'] == original ? '原机' : '换机'} · ${device['printer']}'
                '${device['location'] == '' ? '' : ' · ${device['location']}'}',
      };
      final printer = _target != null
          ? (options.containsKey(_target) ? _target : null)
          : (options.containsKey(original) ? original as String : null);
      return PopScope(
        canPop: !_sending,
        child: WorkstationFormDialog(
          width: 744,
          canClose: !_sending,
          title: '核对打印 · #${widget.jobId}',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (snapshot.hasError)
                Text(appErrorMessage(snapshot.error!))
              else if (details == null)
                const LinearProgressIndicator()
              else if (conflict != null) ...[
                Text(
                  '本机已完成 ${details['completedSheets']} 张，'
                  '服务端记录为${conflict['status'] == 'PRINTED' ? '已打印' : '打印失败'}'
                  '（${conflict['completedSheets']} 张）。',
                ),
                const Text('归档只保留本机记录，不更改服务端进度或出纸。请回到工单列表按实物处理，避免重复打印。'),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('已核对纸面和系统打印队列'),
                  value: _verified,
                  onChanged: _sending
                      ? null
                      : (value) => setState(() => _verified = value == true),
                ),
              ] else if (awaitingResult)
                const Text('打印结果已记录，可重试回写。')
              else ...[
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    Text(
                      '选择需要补印的照片（共 ${sheets.length} 张）',
                      style: WorkText.action,
                    ),
                    Text(
                      '已选 ${indexes.length} 张补印',
                      style: WorkText.action.copyWith(
                        color: WorkstationStyle.brandText,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final columns =
                        constraints.maxWidth >= 600 &&
                            MediaQuery.textScalerOf(context).scale(14) <= 18
                        ? 2
                        : 1;
                    return ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: (MediaQuery.sizeOf(context).height - 334)
                            .clamp(178.0, 340.0),
                      ),
                      child: ListView.separated(
                        primary: false,
                        shrinkWrap: true,
                        itemCount: (sheets.length + columns - 1) ~/ columns,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, row) => Row(
                          children: [
                            for (var col = 0; col < columns; col++) ...[
                              if (col > 0) const SizedBox(width: 10),
                              Expanded(
                                child: row * columns + col < sheets.length
                                    ? _sheetTile(sheets[row * columns + col])
                                    : const SizedBox.shrink(),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 16),
                if (devices != null && indexes.isNotEmpty) ...[
                  DropdownField<String>(
                    label: '续打打印机',
                    icon: Icons.print_outlined,
                    placeholder: options.isEmpty ? '暂无空闲打印机' : '选择原机或其他打印机',
                    options: options.keys.toList(),
                    labelFor: (name) => options[name]!,
                    value: printer,
                    onChanged: _sending
                        ? null
                        : (name) => setState(() => _target = name),
                  ),
                  const SizedBox(height: 8),
                ],
                CheckboxListTile(
                  value: _verified,
                  controlAffinity: ListTileControlAffinity.leading,
                  activeColor: WorkstationStyle.accent,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('已核对纸面和系统打印队列'),
                  subtitle: Text(
                    '未选照片将记为已出纸。请确认所选照片已不在队列中。',
                    style: WorkText.detail.copyWith(
                      color: WorkstationStyle.muted,
                    ),
                  ),
                  onChanged: _sending
                      ? null
                      : (value) => setState(() => _verified = value == true),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: _sending ? null : () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
            if (conflict != null)
              FilledButton(
                onPressed: _verified && !_sending
                    ? () => _submit([], null, conflict)
                    : null,
                child: const Text('归档本机记录'),
              )
            else if (showSelection || awaitingResult)
              FilledButton(
                onPressed:
                    (_verified || awaitingResult) &&
                        !_sending &&
                        (indexes.isEmpty ||
                            devices == null ||
                            printer != null ||
                            awaitingResult)
                    ? () => _submit(
                        awaitingResult ? [] : indexes,
                        awaitingResult || indexes.isEmpty ? null : printer,
                      )
                    : null,
                child: Text(
                  _sending
                      ? '处理中…'
                      : awaitingResult
                      ? '重试回写'
                      : indexes.isEmpty
                      ? '确认已出齐'
                      : '补印 ${indexes.length} 张',
                ),
              ),
          ],
        ),
      );
    },
  );

  Widget _sheetTile(Map sheet) {
    final index = sheet['index'] as int;
    final state = sheet['state'];
    final status = switch (state) {
      'DONE' => '已确认完成',
      'READY' => '尚未送打',
      _ => '需核对出纸情况',
    };
    final printer = sheet['printer'];
    final spoolId = sheet['spoolId'];
    final selected = _selected(sheet);
    final enabled = !_sending && const {'READY', 'UNCERTAIN'}.contains(state);
    void toggle() => setState(() {
      _choices[index] = !selected;
      _verified = false;
    });
    return Material(
      key: ValueKey(index),
      color: WorkstationStyle.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: selected
              ? WorkstationStyle.accent.withValues(alpha: .55)
              : WorkstationStyle.line,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: MergeSemantics(
        child: InkWell(
          onTap: enabled ? toggle : null,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(9, 9, 3, 9),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: ColoredBox(
                    color: WorkstationStyle.bg,
                    child: _RecoveryThumbnail(
                      bridge: widget.bridge,
                      url: '${sheet['fileUrl']}',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '第 ${index + 1} 张 · ${sheet['label']}',
                        style: WorkText.action,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        status,
                        style: WorkText.detail.copyWith(
                          color: state == 'UNCERTAIN'
                              ? WorkstationStyle.warn
                              : WorkstationStyle.muted,
                        ),
                      ),
                      if (state == 'UNCERTAIN' && printer is String)
                        Text(
                          '$printer${spoolId == null ? '' : ' · #$spoolId'}',
                          style: WorkText.caption.copyWith(
                            color: WorkstationStyle.muted,
                          ),
                        ),
                    ],
                  ),
                ),
                Checkbox(
                  value: selected,
                  activeColor: WorkstationStyle.accent,
                  onChanged: enabled ? (_) => toggle() : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RecoveryThumbnail extends StatefulWidget {
  const _RecoveryThumbnail({required this.bridge, required this.url});

  final PrintBridge bridge;
  final String url;

  @override
  State<_RecoveryThumbnail> createState() => _RecoveryThumbnailState();
}

class _RecoveryThumbnailState extends State<_RecoveryThumbnail> {
  late final _image = _load();

  Future<String> _load() async {
    final url = '${widget.url}?thumbnail=true';
    final response = await widget.bridge.call('previewJobImage', [url]);
    return response['url'] as String;
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 76,
    height: 88,
    child: FutureBuilder<String>(
      future: _image,
      builder: (context, snapshot) => snapshot.hasData
          ? Image.network(
              snapshot.data!,
              fit: BoxFit.contain,
              cacheWidth: 180,
              errorBuilder: (_, _, _) => const Icon(
                Icons.photo_outlined,
                color: WorkstationStyle.muted,
              ),
            )
          : const Icon(Icons.photo_outlined, color: WorkstationStyle.muted),
    ),
  );
}
