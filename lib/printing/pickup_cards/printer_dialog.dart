import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/dropdown_field.dart';
import '../../ui/workstation_form_dialog.dart';
import '../print_bridge.dart';
import 'layout.dart';

const pickupZenpertDriver = 'zenpert 4t530';

class PickupPrinterDialog extends StatefulWidget {
  const PickupPrinterDialog({
    super.key,
    required this.bridge,
    this.printer,
    this.fileName,
    this.paper = PickupPaper.legacy,
    this.sample = false,
  });

  final PrintBridge bridge;
  final String? printer;
  final String? fileName;
  final PickupPaper paper;
  final bool sample;

  @override
  State<PickupPrinterDialog> createState() => _PickupPrinterDialogState();
}

class _PickupPrinterDialogState extends State<PickupPrinterDialog> {
  static final _driverPage = Uri.https(
    'www.bartendersoftware.com',
    '/cn/resources/printer-drivers/zenpert/zenpert-4t530',
  );
  static final _printerSettings = Uri.parse('ms-settings:printers');

  late String? _choice = widget.printer;
  List<String> _queues = const [];
  List<String> _zenpertQueues = const [];
  Future<({bool available, String? error})>? _paperCheck;
  bool? _driverInstalled;
  bool _loading = false;
  String? _readError, _launchError;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _readError = _launchError = null;
    });
    final queues = <String>{};
    final zenpertQueues = <String>{};
    bool? installed;
    String? readError;
    try {
      final result = await widget.bridge.call('listPrinters', [
        if (Platform.isWindows) true,
      ]) as List;
      if (Platform.isWindows) {
        for (final row in result.cast<Map>()) {
          final name = row['Name'] as String;
          queues.add(name);
          if ((row['DriverName'] as String).toLowerCase() ==
              pickupZenpertDriver) {
            zenpertQueues.add(name);
          }
        }
        installed =
            zenpertQueues.isNotEmpty ||
            (await widget.bridge.call('listPrinterDrivers') as List)
                .cast<String>()
                .any((name) => name.toLowerCase() == pickupZenpertDriver);
      } else {
        queues.addAll(result.cast<String>());
      }
    } catch (error) {
      readError = appErrorMessage(error);
    }
    if (!mounted) return;
    setState(() {
      _queues = queues.toList();
      _zenpertQueues = zenpertQueues.toList();
      _driverInstalled = installed;
      _readError = readError;
      _loading = false;
      _paperCheck = _checkPaper(queues.contains(_choice) ? _choice : null);
    });
  }

  Future<({bool available, String? error})>? _checkPaper(String? printer) =>
      widget.fileName != null && printer != null ? _readPaper(printer) : null;

  Future<({bool available, String? error})> _readPaper(String printer) async {
    try {
      final supported = await widget.bridge.call('checkPickupCardPaper', [
        printer,
        widget.paper.width,
        widget.paper.height,
      ]) as bool;
      return (available: supported, error: null);
    } catch (error) {
      return (available: false, error: appErrorMessage(error));
    }
  }

  Future<void> _open(Uri uri, String failure) => _launch(() async {
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw StateError(failure);
    }
  });

  Future<void> _launch(Future<void> Function() action) async {
    setState(() => _launchError = null);
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _launchError = appErrorMessage(error));
    }
  }

  String? get _status {
    if (_loading) return null;
    if (_zenpertQueues.isNotEmpty) return null;
    if (_driverInstalled == true) {
      return 'Zenpert 4T530 驱动已安装。请连接打印机，在 Windows 添加队列后刷新。';
    }
    if (_driverInstalled == false) {
      return '未检测到 Zenpert 4T530 驱动。使用该机型时，请下载并安装驱动。';
    }
    if (_queues.isEmpty && _readError == null) {
      return '请先在系统打印设置中添加取片卡打印机。';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<({bool available, String? error})>(
        future: _paperCheck,
        builder: _buildDialog,
      );

  Widget _buildDialog(
    BuildContext context,
    AsyncSnapshot<({bool available, String? error})> paper,
  ) {
    final file = widget.fileName;
    final size = widget.paper.label;
    final choice = _queues.contains(_choice) ? _choice : null;
    final error = _launchError ?? _readError;
    final checkingPaper = paper.connectionState == ConnectionState.waiting;
    final paperResult = checkingPaper ? null : paper.data;
    final canConfirm =
        !_loading &&
        _readError == null &&
        choice != null &&
        (file == null || paperResult?.available == true);
    return WorkstationFormDialog(
      title: file == null
          ? '配置取片卡打印机'
          : widget.sample
          ? '确认试打取片卡'
          : '确认打印取片卡',
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          if (file != null) Text(file),
          if (file != null) Text('请装入 $size 卡纸，每页打印一张。'),
          if (widget.sample) const Text('只打印一张排版样卡，不分配正式取片码。'),
          if (_loading) const LinearProgressIndicator(),
          if (_status case final status?) Text(status),
          if (error != null)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (_queues.isNotEmpty)
            DropdownField<String>(
              label: '取片卡打印机',
              placeholder: '请选择系统打印队列',
              options: _queues,
              value: choice,
              labelFor: (name) => name,
              searchHint: '搜索打印机名称',
              onChanged: _loading
                  ? null
                  : (name) => setState(() {
                      _choice = name;
                      _launchError = null;
                      _paperCheck = _checkPaper(name);
                    }),
            ),
          if (!_loading && file != null && choice != null)
            if (checkingPaper)
              Text('正在检查 $size 纸型…')
            else if (paperResult case final result?)
              Text(
                result.error ??
                    (result.available
                        ? '可按 $size 打印。'
                        : Platform.isMacOS
                        ? '打印机未接受 $size。请在系统打印设置中核对后刷新。'
                        : '打印机未接受 $size。请核对打印首选项后刷新。'),
              ),
          if (file != null || _zenpertQueues.isEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (Platform.isWindows && _driverInstalled != true && !_loading)
                  TextButton(
                    onPressed: () => _open(_driverPage, '无法打开 Zenpert 官方驱动页。'),
                    child: const Text('下载 Zenpert 驱动'),
                  ),
                if (Platform.isMacOS)
                  TextButton(
                    onPressed: () => _launch(() async {
                      await widget.bridge.call('openPrinterSettings');
                    }),
                    child: const Text('打开系统打印设置'),
                  )
                else if (Platform.isWindows &&
                    (_queues.isEmpty || _zenpertQueues.isEmpty))
                  TextButton(
                    onPressed: () =>
                        _open(_printerSettings, '请在 Windows 设置中打开「打印机和扫描仪」。'),
                    child: const Text('打开系统打印设置'),
                  ),
                if (Platform.isWindows &&
                    !_loading &&
                    choice != null &&
                    paperResult?.available == false)
                  TextButton(
                    onPressed: () => _launch(() async {
                      await widget.bridge.openPrinterPreferences(choice);
                    }),
                    child: const Text('打开打印首选项'),
                  ),
                TextButton.icon(
                  onPressed: _loading ? null : _refresh,
                  icon: const Icon(Icons.refresh),
                  label: const Text('刷新检测'),
                ),
              ],
            ),
        ],
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: canConfirm ? () => Navigator.pop(context, choice) : null,
          child: Text(
            file == null
                ? '保存打印机'
                : widget.sample
                ? '送打一张样卡'
                : '送打此卷',
          ),
        ),
      ],
    );
  }
}
