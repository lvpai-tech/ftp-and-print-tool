import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/dropdown_field.dart';
import '../../ui/workstation_form_dialog.dart';
import '../print_bridge.dart';
import 'driver_installer.dart';
import 'layout.dart';

const pickupZenpertDriver = 'zenpert 4t530';

class PickupPrinterDialog extends StatefulWidget {
  const PickupPrinterDialog({
    super.key,
    required this.bridge,
    this.printer,
    this.fileName,
    this.a4Document,
    this.paper = PickupPaper.legacy,
    this.sample = false,
    this.autoInstall = false,
    this.createInstaller,
  });

  final PrintBridge bridge;
  final String? printer;
  final String? fileName;
  final String? a4Document;
  final PickupPaper paper;
  final bool sample;
  final bool autoInstall;
  final PickupDriverInstaller Function()? createInstaller;

  @override
  State<PickupPrinterDialog> createState() => _PickupPrinterDialogState();
}

class _PickupPrinterDialogState extends State<PickupPrinterDialog>
    with WidgetsBindingObserver {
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
  bool _installing = false, _settingsOpened = false;
  double? _downloadProgress;
  String? _installStatus;
  String? _readError, _launchError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initialize());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _settingsOpened && !_installing) {
      _settingsOpened = false;
      unawaited(_refresh(selectMatching: true));
    }
  }

  Future<void> _initialize() async {
    await _refresh(selectMatching: widget.autoInstall);
    if (mounted && widget.autoInstall && _driverInstalled == false) {
      await _installDriver();
    }
  }

  Future<void> _refresh({bool selectMatching = false}) async {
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
        true,
        if (Platform.isMacOS && !widget.paper.isA4) true,
      ]) as List;
      for (final row in result.cast<Map>()) {
        final name = row['Name'] as String;
        queues.add(name);
        final driver = (row['DriverName'] as String).trim().toLowerCase();
        if (driver == pickupZenpertDriver ||
            (Platform.isMacOS && driver.startsWith('$pickupZenpertDriver '))) {
          zenpertQueues.add(name);
        }
      }
      if (Platform.isWindows && !widget.paper.isA4) {
        installed =
            zenpertQueues.isNotEmpty ||
            (await widget.bridge.call('listPrinterDrivers') as List)
                .cast<String>()
                .any((name) => name.toLowerCase() == pickupZenpertDriver);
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
      if (selectMatching &&
          !queues.contains(_choice) &&
          zenpertQueues.length == 1) {
        _choice = zenpertQueues.single;
      }
      final choice = queues.contains(_choice) ? _choice : null;
      _paperCheck = selectMatching && choice != null
          ? _readPaper(choice)
          : _checkPaper(choice);
    });
  }

  Future<void> _installDriver() async {
    if (_loading || _installing) return;
    setState(() {
      _installing = true;
      _launchError = null;
      _downloadProgress = null;
      _installStatus = '正在检查 COS 驱动包…';
    });
    PickupDriverInstaller? installer;
    var installationStarted = false;
    try {
      installer = widget.createInstaller?.call() ?? PickupDriverInstaller();
      final package = await installer.find();
      if (package == null) {
        throw StateError(
          Platform.isMacOS
              ? '当前 Mac 暂无适配驱动包。可在系统打印设置中添加可用队列。'
              : 'COS 暂未发布 Zenpert 4T530 驱动，可使用官方下载页。',
        );
      }
      await installer.install(package, (stage, [progress]) {
        if (stage == PickupDriverStage.installing) installationStarted = true;
        if (!mounted) return;
        setState(() {
          _downloadProgress = progress;
          _installStatus = switch (stage) {
            PickupDriverStage.downloading => '正在从腾讯 COS 下载打印机驱动…',
            PickupDriverStage.installing =>
              Platform.isMacOS
                  ? '正在验证驱动。请在 macOS 安装器中完成安装。'
                  : '正在验证并安装驱动。如 Windows 请求管理员权限，请确认。',
          };
        });
      });
      if (!mounted) return;
      setState(() {
        _installStatus = '正在重新检测打印机和纸型…';
        _downloadProgress = null;
      });
      await _refresh(selectMatching: true);
      if (!mounted || _readError != null) return;
      if (Platform.isWindows && _driverInstalled != true) {
        throw StateError('Windows 未登记 Zenpert 4T530 驱动，请核对安装结果后重试。');
      }
    } catch (error) {
      if (mounted && installationStarted) await _refresh(selectMatching: true);
      if (mounted) setState(() => _launchError = appErrorMessage(error));
    } finally {
      installer?.close();
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<({bool available, String? error})>? _checkPaper(String? printer) =>
      (widget.fileName != null || widget.paper.isA4) && printer != null
      ? _readPaper(printer)
      : null;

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

  Future<void> _openPrinterSettings() => _launch(() async {
    _settingsOpened = true;
    try {
      if (Platform.isMacOS) {
        await widget.bridge.call('openPrinterSettings');
      } else if (!await launchUrl(
        _printerSettings,
        mode: LaunchMode.externalApplication,
      )) {
        throw StateError('请在 Windows 设置中打开「打印机和扫描仪」。');
      }
    } catch (_) {
      _settingsOpened = false;
      rethrow;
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
    if (_loading || _installing) return null;
    if (widget.paper.isA4) {
      return _queues.isEmpty && _readError == null
          ? '请先在系统打印设置中添加 A4 打印机。'
          : null;
    }
    if (_zenpertQueues.isNotEmpty) return null;
    if (_driverInstalled == true) {
      return 'Zenpert 4T530 驱动已安装。请连接打印机，在 Windows 添加队列后刷新。';
    }
    if (_driverInstalled == false) {
      return '未检测到 Zenpert 4T530 驱动。可由工作台下载并安装。';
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
    final a4 = widget.paper.isA4;
    final choice = _queues.contains(_choice) ? _choice : null;
    final error = _launchError ?? _readError;
    final checkingPaper = paper.connectionState == ConnectionState.waiting;
    final paperResult = checkingPaper ? null : paper.data;
    final busy = _loading || _installing;
    final canConfirm =
        !busy &&
        _readError == null &&
        choice != null &&
        (file == null && !a4 || paperResult?.available == true);
    return PopScope(
      canPop: !_installing,
      child: WorkstationFormDialog(
        canClose: !_installing,
        title: a4
            ? file == null
                  ? '配置 A4 打印机'
                  : widget.sample
                  ? '确认试打 A4 样张'
                  : '确认打印 A4 ${widget.a4Document ?? '取片码'}'
            : file == null
            ? '配置取片卡打印机'
            : widget.sample
            ? '确认试打取片卡'
            : '确认打印取片卡',
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            if (file != null) Text(file),
            if (file != null && a4 && widget.a4Document != null)
              const Text('请装入 A4 纸，按纵向、单面、原尺寸打印。请关闭无边距扩印，核对纸张类型。')
            else if (file != null && a4)
              Text(
                '请装入 A4 纸，纵向、单面、原尺寸打印。每页最多 '
                '${widget.paper.grid!.columns * widget.paper.grid!.rows} 个取片码。',
              )
            else if (file != null)
              Text('请装入 $size 卡纸，每页打印一张。'),
            if (widget.sample)
              Text(a4 ? '只试打一页样张，不分配正式取片码。' : '只打印一张排版样卡，不分配正式取片码。'),
            if (busy) LinearProgressIndicator(value: _downloadProgress),
            if (_installing) Text(_installStatus!),
            if (_status case final status?) Text(status),
            if (error != null)
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (_queues.isNotEmpty)
              DropdownField<String>(
                label: a4 ? 'A4 打印机' : '取片卡打印机',
                placeholder:
                    _queues.any((name) => name.startsWith('Zenpert 4T530 USB'))
                    ? '请选择打印机'
                    : '请选择系统打印队列',
                options: _queues,
                value: choice,
                labelFor: (name) => name,
                searchHint: '搜索打印机名称',
                onChanged: busy
                    ? null
                    : (name) => setState(() {
                        _choice = name;
                        _launchError = null;
                        _paperCheck = _checkPaper(name);
                      }),
              ),
            if (!busy && _paperCheck != null && choice != null)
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
            if (!busy &&
                (Platform.isMacOS ||
                    file != null ||
                    _zenpertQueues.isEmpty ||
                    _paperCheck != null))
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (!a4 &&
                      Platform.isWindows &&
                      _driverInstalled != true &&
                      !_loading)
                    TextButton(
                      onPressed: () =>
                          _open(_driverPage, '无法打开 Zenpert 官方驱动页。'),
                      child: const Text('下载 Zenpert 驱动'),
                    ),
                  if (Platform.isMacOS ||
                      (Platform.isWindows &&
                          (_queues.isEmpty || _zenpertQueues.isEmpty)))
                    TextButton(
                      onPressed: _openPrinterSettings,
                      child: const Text('打开系统打印设置'),
                    ),
                  if (!a4 && Platform.isMacOS && _zenpertQueues.isEmpty)
                    TextButton(
                      onPressed: _installDriver,
                      child: const Text('配置打印机驱动'),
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
                    onPressed: _refresh,
                    icon: const Icon(Icons.refresh),
                    label: const Text('刷新检测'),
                  ),
                ],
              ),
          ],
        ),
        actions: [
          OutlinedButton(
            onPressed: _installing ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          if (!_installing && !_loading && _driverInstalled == false)
            FilledButton(
              onPressed: _installDriver,
              child: const Text('配置打印机驱动'),
            ),
          FilledButton(
            onPressed: canConfirm ? () => Navigator.pop(context, choice) : null,
            child: Text(
              file == null
                  ? '保存打印机'
                  : widget.sample
                  ? a4
                        ? '送打一页样张'
                        : '送打一张样卡'
                  : widget.a4Document != null
                  ? '打印一页'
                  : '送打此卷',
            ),
          ),
        ],
      ),
    );
  }
}
