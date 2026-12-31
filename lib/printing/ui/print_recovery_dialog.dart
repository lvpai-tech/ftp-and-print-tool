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
    this.active,
    required this.perform,
  });

  final PrintBridge bridge;
  final String jobId;
  final Map? active;
  final Perform perform;

  @override
  State<PrintRecoveryDialog> createState() => _PrintRecoveryDialogState();
}

class _PrintRecoveryDialogState extends State<PrintRecoveryDialog> {
  late final _details = widget.bridge.call('recoveryDetails', [widget.jobId]);
  final _choices = <int, bool>{};
  bool _printed(Map sheet) =>
      _choices[sheet['index']] ?? (sheet['state'] == 'DONE');

  bool _verified = false;
  bool _sending = false;
  String? _target;

  Future<void> _submit(
    List<int> indexes,
    String? printer, [
    Map? conflict,
    String? revision,
  ]) async {
    setState(() => _sending = true);
    final done = revision != null
        ? await widget.perform('savePrintProgress', [
            widget.jobId,
            indexes,
            printer,
            revision,
          ])
        : await widget.perform('recoverPrintJob', [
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
          if (!_printed(sheet)) sheet['index'] as int,
      ];
      final conflict = details?['resultConflict'] as Map?;
      final awaitingResult = details?['resultPending'] == true;
      final active = widget.active;
      final revision = details?['progressRevision'] as String?;
      final uncertain = details?['markPending'] == true || sheets.any((s) => s['state'] == 'UNCERTAIN');
      final showSelection = sheets.isNotEmpty && !awaitingResult;
      final original = details?['originalPrinter'];
      final occupied =
          widget.bridge.state['occupiedPrinters'] as List? ?? const [];
      final devices = (details?['printers'] as List?)?.cast<Map>();
      final options = <String, String>{
        for (final device in devices ?? const [])
          device['printer'] as String:
              '${device['printer'] == original ? '原机' : '换机'} · ${device['printer']}'
              '${device['location'] == '' ? '' : ' · ${device['location']}'}'
              '${occupied.contains(device['printer']) ? '（忙碌）' : ''}',
      };
      final printer = _target != null
          ? (options.containsKey(_target) ? _target : null)
          : (options.containsKey(original) ? original as String : null);
      return PopScope(
        canPop: !_sending,
        child: WorkstationFormDialog(
          width: 840,
          canClose: !_sending,
          title:
              '打印进度 · #${widget.jobId}${details?['cardTail'] == null ? '' : '　取片卡 ${details!['cardTail']}'}',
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
                Text(
                  active != null
                      ? '暂停本单会同时暂停这台打印机自动接单。已送印的照片可能继续出纸。'
                      : '对照纸面和系统队列，勾选已打印的照片。保存后点「继续打印」，只打印未勾选的照片。',
                ),
                const SizedBox(height: 8),
                Text(
                  '已打印 ${sheets.length - indexes.length}/${sheets.length} 张　剩余 ${indexes.length} 张',
                  style: WorkText.action,
                ),
                const SizedBox(height: 8),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final scale =
                        MediaQuery.textScalerOf(context).scale(14) / 14;
                    final columns = (constraints.maxWidth / (188 * scale))
                        .floor()
                        .clamp(1, 4);
                    return ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: (MediaQuery.sizeOf(context).height - 286)
                            .clamp(170.0, 490.0),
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
                if (active == null &&
                    devices != null &&
                    indexes.isNotEmpty) ...[
                  DropdownField<String>(
                    label: '续打打印机',
                    icon: Icons.print_outlined,
                    placeholder: options.isEmpty ? '暂无可选打印机' : '选择原机或其他打印机',
                    options: options.keys.toList(),
                    labelFor: (name) => options[name]!,
                    value: printer,
                    onChanged: _sending
                        ? null
                        : (name) => setState(() => _target = name),
                  ),
                  const SizedBox(height: 8),
                ],
                if (active == null && uncertain)
                  CheckboxListTile(
                    value: _verified,
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('已核对纸面和系统打印队列'),
                    onChanged: _sending
                        ? null
                        : (value) => setState(() => _verified = value == true),
                  ),
                if (active == null &&
                    !awaitingResult &&
                    (revision == null || sheets.isEmpty))
                  const Text('缺少逐张打印记录，请刷新后重试'),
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
            else if (awaitingResult)
              FilledButton(
                onPressed: _sending ? null : () => _submit([], null),
                child: const Text('重试回写'),
              )
            else if (active != null)
              FilledButton(
                onPressed:
                    active['canPause'] != true || active['pausing'] == true
                    ? null
                    : () => widget.perform('pausePrintJob', [
                        widget.jobId,
                        active['attempt'],
                      ]),
                child: Text(active['pausing'] == true ? '正在暂停…' : '暂停并矫正'),
              )
            else if (showSelection)
              FilledButton(
                onPressed:
                    !_sending &&
                        revision != null &&
                        (!uncertain || _verified) &&
                        (indexes.isEmpty || devices == null || printer != null)
                    ? () => _submit(
                        indexes,
                        indexes.isEmpty ? null : printer,
                        null,
                        revision,
                      )
                    : null,
                child: Text(
                  _sending
                      ? '保存中…'
                      : indexes.isEmpty
                      ? '确认已出齐'
                      : '保存矫正',
                ),
              ),
          ],
        ),
      );
    },
  );

  Widget _sheetTile(Map sheet) {
    final index = sheet['index'] as int;
    final printed = _printed(sheet);
    final uncertain = sheet['state'] == 'UNCERTAIN';
    final enabled = !_sending && widget.active == null;
    void toggle() => setState(() {
      _choices[index] = !printed;
      _verified = false;
    });
    return Material(
      color: printed ? WorkstationStyle.okSoft : WorkstationStyle.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(
          color: printed ? WorkstationStyle.ok : WorkstationStyle.line,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? toggle : null,
        child: Column(
          children: [
            _RecoveryThumbnail(
              key: ValueKey(sheet['fileUrl']),
              bridge: widget.bridge,
              url: '${sheet['fileUrl']}',
            ),
            Padding(
              padding: const EdgeInsets.only(left: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '第 ${index + 1} 张 · ${sheet['label']}',
                          style: WorkText.action,
                        ),
                        Text(
                          printed ? '已打印' : '未打印',
                          style: WorkText.detail.copyWith(
                            color: printed
                                ? WorkstationStyle.ok
                                : WorkstationStyle.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Checkbox(
                    value: printed,
                    activeColor: WorkstationStyle.ok,
                    onChanged: enabled ? (_) => toggle() : null,
                  ),
                ],
              ),
            ),
            if (uncertain)
              Padding(
                padding: const EdgeInsets.all(6),
                child: Text(
                  '出纸未确认 ${sheet['printer'] ?? ''}${sheet['spoolId'] == null ? '' : ' · #${sheet['spoolId']}'}',
                  style: WorkText.caption.copyWith(
                    color: WorkstationStyle.warn,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RecoveryThumbnail extends StatefulWidget {
  const _RecoveryThumbnail({
    super.key,
    required this.bridge,
    required this.url,
  });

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
    width: double.infinity,
    height: (MediaQuery.sizeOf(context).height / 2 - 200).clamp(106.0, 165.0),
    child: FutureBuilder<String>(
      future: _image,
      builder: (context, snapshot) => snapshot.hasData
          ? Image.network(
              snapshot.data!,
              fit: BoxFit.contain,
              cacheWidth: 380,
              errorBuilder: (_, _, _) => const Icon(
                Icons.photo_outlined,
                color: WorkstationStyle.muted,
              ),
            )
          : const Icon(Icons.photo_outlined, color: WorkstationStyle.muted),
    ),
  );
}
