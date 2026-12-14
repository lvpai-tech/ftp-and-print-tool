import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../branding.dart';
import '../ui/app_dialogs.dart';
import '../ui/design.dart';
import '../ui/update_button.dart';
import '../ui/workstation_form_dialog.dart';
import '../ui/workstation_selectable_text.dart';
import '../workstation_session.dart';
import '../workstation_result_error.dart';
import '../workstation_time.dart';
import 'native/print_store.dart';
import 'print_bridge.dart';
import 'ui/date_time_range_field.dart';
import 'ui/design.dart';
import 'ui/job_thumbnails.dart';
import 'ui/photo_batch_page.dart';
import 'ui/preview_dialog.dart';
import 'ui/print_locations_page.dart';
import 'ui/print_log_dialog.dart';
import 'ui/print_recovery_dialog.dart';
import 'ui/print_selection_dialog.dart';
import 'ui/printer_status.dart';
import 'ui/settings_panel.dart';

const _generatingFilter = 'GENERATING';

String _formatQueueTime(DateTime time) =>
    formatWallClock(shanghaiWallClock(time)).substring(0, 16);

class _GenerationCheckFeedback {
  _GenerationCheckFeedback(this.label, this.cardTail);

  final String label;
  final String cardTail;
  final requestId = printUuid();
  final submittedAt = DateTime.now();
  bool submitting = true;
  bool watching = true;
  String? message;
  Json? result;
}

class Workstation extends StatefulWidget {
  const Workstation({
    super.key,
    required this.bridge,
    this.embedded = false,
    this.selectedPage,
    this.onBack,
    this.locationHeaderAction,
    this.session,
    this.visible = true,
  });
  final PrintBridge bridge;
  final bool embedded;
  final int? selectedPage;
  final VoidCallback? onBack;
  final Widget? locationHeaderAction;
  final WorkstationSession? session;
  final bool visible;
  @override
  State<Workstation> createState() => _WorkstationState();
}

class _WorkstationState extends State<Workstation> with WidgetsBindingObserver {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  PrintBridge get bridge => widget.bridge;
  int _page = 0;
  int get page => widget.selectedPage ?? _page;
  String filter = 'UNPRINTED';
  bool _viewingBatches = false;
  bool _showQueue = false;
  String? _queueProfile;
  Object? _openingLocation;
  final selected = <String>{};
  bool _monitoringPrinters = false;
  DateTimeRange? dates;
  final _generationChecks = <(String, String), _GenerationCheckFeedback>{};
  Timer? _generationCheckTimer;
  Timer? _printReconnectTimer;
  int _printReconnectAttempts = 0;
  int _queuePage = 1;
  bool _readingGenerationChecks = false;
  (String, bool)? _generationNotice;
  bool _wasConnected = false;
  @override
  void initState() {
    super.initState();
    _wasConnected = bridge.connected;
    final previous = bridge.state['jobQuery']?['printStatus'];
    if (previous == _generatingFilter || previous == 'PRINTED') {
      filter = previous as String;
    }
    bridge.addListener(changed);
    WidgetsBinding.instance.addObserver(this);
    _syncPrinterMonitoring();
    _syncPrintReconnect();
  }

  @override
  void didUpdateWidget(Workstation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bridge != bridge) {
      oldWidget.bridge.removeListener(changed);
      if (_monitoringPrinters) {
        unawaited(oldWidget.bridge.setPrinterMonitoring(false));
      }
      _monitoringPrinters = false;
      _clearGenerationFeedback();
      bridge.addListener(changed);
    }
    _syncPrinterMonitoring();
    _syncPrintReconnect();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _syncPrinterMonitoring();
  }

  @override
  void dispose() {
    bridge.removeListener(changed);
    WidgetsBinding.instance.removeObserver(this);
    _generationCheckTimer?.cancel();
    _printReconnectTimer?.cancel();
    if (_monitoringPrinters) unawaited(bridge.setPrinterMonitoring(false));
    super.dispose();
  }

  void changed() {
    final connected = bridge.connected;
    if (connected && !_wasConnected && _showQueue && bridge.configured) {
      if (_queueProfile == bridge.config['activeScenicProfileId']) {
        final number = _queuePage;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.visible && bridge.connected && _showQueue) {
            unawaited(query(number: number));
          }
        });
      } else {
        _showQueue = false;
        _queueProfile = null;
      }
    }
    _wasConnected = connected;
    if (!bridge.canSend) _viewingBatches = false;
    _syncPrinterMonitoring();
    _syncPrintReconnect();
    if (mounted) setState(() {});
  }

  void _syncPrintReconnect() {
    if (bridge.connected) _printReconnectAttempts = 0;
    if (!widget.visible ||
        bridge.connected ||
        !bridge.occupied ||
        bridge.stoppedByUser ||
        bridge.stopping) {
      _printReconnectTimer?.cancel();
      _printReconnectTimer = null;
      return;
    }
    if (bridge.starting || _printReconnectAttempts >= 10) return;
    _printReconnectTimer ??= Timer(const Duration(seconds: 3), () {
      _printReconnectTimer = null;
      _printReconnectAttempts++;
      unawaited(_connectPrinting());
    });
  }

  Future<void> _connectPrinting({bool resume = false}) =>
      widget.session?.startPrinting(resume: resume) ??
      bridge.start(resume: resume);

  Widget _reconnectButton() => TextButton(
    onPressed: bridge.starting || bridge.stopping
        ? null
        : () {
            _printReconnectAttempts = 0;
            unawaited(_connectPrinting(resume: true));
          },
    child: Text(bridge.storageUnavailable ? '重新检查打印存储' : '恢复打印'),
  );

  Future<void> _stopPrinting() async {
    if (!await confirm(
          '停止打印服务',
          '本机将停止接新单，当前工单处理和回写完成后释放打印服务。你仍可查看工单和照片。',
          '停止打印服务',
        ) ||
        !mounted) {
      return;
    }
    try {
      await bridge.stopPrinting();
    } catch (error) {
      if (!mounted) return;
      await showAppMessage(
        context,
        title: '停止打印服务失败',
        message: appErrorMessage(error),
      );
    }
  }

  Future<void> _openSystemPrinters() async {
    try {
      if (await launchUrl(Uri.parse('ms-settings:printers'))) return;
    } catch (_) {
      // Windows settings can also be opened from the Start menu.
    }
    if (mounted) {
      await showAppMessage(
        context,
        title: '无法打开 Windows 打印设置',
        message: '请打开 Windows「设置 → 打印机和扫描仪」，选择打印机并查看队列。',
      );
    }
  }

  Future<void> _openOtherWorkstation() async {
    if (await bridge.openOtherWorkstation() || !mounted) return;
    await showAppMessage(
      context,
      title: '无法打开原工作台',
      message: '请检查 Windows 系统托盘，或稍后点「恢复打印」。',
    );
  }

  Widget _serviceStatus() {
    if (bridge.canSend) return const SizedBox.shrink();
    final detail = bridge.snapshot['state']?['activePrintJob'];
    final active = detail is Map ? detail['id'] : null;
    final message = bridge.stopping
        ? active == null
              ? '正在停止接单，等待在途操作完成'
              : '正在等待工单 #$active 处理和回写完成'
        : bridge.stoppedByUser
        ? '本机打印服务已停止'
        : bridge.starting
        ? '正在连接本机打印服务'
        : bridge.error ?? '本机打印服务暂不可用';
    return MaterialBanner(
      content: Text(
        '$message${bridge.readOnly && bridge.configured ? '。仍可查看工单和照片。' : '。'}',
      ),
      actions: [
        if (bridge.otherWorkstationAvailable)
          TextButton(
            onPressed: _openOtherWorkstation,
            child: const Text('打开正在运行的工作台'),
          ),
        if (!bridge.stopping) _reconnectButton(),
        if (Platform.isWindows)
          TextButton(
            onPressed: _openSystemPrinters,
            child: const Text('打开 Windows 打印设置'),
          ),
        if (bridge.stopping && !Platform.isWindows) const Text('请稍候'),
      ],
    );
  }

  Widget _settingsContent({required bool embedded}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (bridge.canSend)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: _stopPrinting,
            child: const Text('停止打印服务'),
          ),
        )
      else
        _serviceStatus(),
      if (bridge.canSend)
        Expanded(
          child: SettingsPanel(
            bridge: bridge,
            perform: perform,
            embedded: embedded,
            session: widget.session,
          ),
        ),
    ],
  );

  void _syncPrinterMonitoring() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final visible =
        widget.visible &&
        lifecycle != AppLifecycleState.hidden &&
        lifecycle != AppLifecycleState.paused &&
        lifecycle != AppLifecycleState.detached &&
        bridge.canSend &&
        bridge.configured &&
        bridge.config['printerStatusAvailable'] == true;
    if (visible == _monitoringPrinters) return;
    _monitoringPrinters = visible;
    unawaited(bridge.setPrinterMonitoring(visible));
  }

  void _clearGenerationFeedback() {
    _generationChecks.clear();
    _generationNotice = null;
    _generationCheckTimer?.cancel();
    _generationCheckTimer = null;
  }

  Future<void> _checkGenerationImage(
    String receiptId,
    String taskId,
    String label,
    String cardTail,
  ) async {
    final key = (receiptId, taskId);
    if (_generationChecks[key]?.submitting == true) return;
    final feedback = _GenerationCheckFeedback(label, cardTail);
    setState(() => _generationChecks[key] = feedback);
    try {
      await bridge.call('checkGenerationImage', [
        receiptId,
        taskId,
        feedback.requestId,
      ]);
      feedback.message = '已提交核对 · 等待查询';
    } on WorkstationResultError catch (error) {
      feedback.message = error.resultCode < 50000
          ? '核对未提交 · ${appErrorMessage(error)}'
          : '提交结果待确认 · 正在查询';
      feedback.watching = error.resultCode >= 50000;
    } catch (_) {
      feedback.message = '提交结果待确认 · 正在查询';
    } finally {
      feedback.submitting = false;
    }
    if (!mounted || _generationChecks[key] != feedback) return;
    setState(() {});
    if (feedback.watching) {
      _generationCheckTimer ??= Timer.periodic(
        const Duration(seconds: 3),
        (_) => unawaited(_refreshGenerationChecks()),
      );
      await _refreshGenerationChecks();
    }
  }

  Future<void> _refreshGenerationChecks() async {
    if (_readingGenerationChecks || !widget.visible || !bridge.connected) {
      return;
    }
    _readingGenerationChecks = true;
    final pending = _generationChecks.entries
        .where((entry) => entry.value.watching && !entry.value.submitting)
        .toList();
    try {
      await Future.wait(
        pending.map((entry) async {
          final (receiptId, taskId) = entry.key;
          final feedback = entry.value;
          Json? result;
          try {
            final response = await bridge.call('latestGenerationCheck', [
              receiptId,
              taskId,
            ]);
            if (response is Json &&
                response['requestId'] == feedback.requestId) {
              result = response;
            }
          } catch (_) {
            // 读失败时保留最后一次已确认反馈，等下一轮自动刷新。
          }
          if (!mounted || _generationChecks[entry.key] != feedback) return;
          setState(() {
            if (result != null) {
              feedback.result = result;
              feedback.message = null;
              if (result['outcome'] == 'ARCHIVED') {
                final ready = result['readyForPrint'] == true;
                final title = feedback.cardTail.isEmpty
                    ? '小票 #$receiptId'
                    : '取片卡 ${feedback.cardTail}';
                if (_generationNotice?.$2 != true || ready) {
                  _generationNotice = (
                    ready ? '$title 已转入待打印' : '$title · ${feedback.label}已归档',
                    ready,
                  );
                }
                if (ready) feedback.watching = false;
              } else if (result['outcome'] != null &&
                  result['outcome'] != 'IN_PROGRESS') {
                feedback.watching = false;
              }
            }
            final waited = DateTime.now().difference(feedback.submittedAt);
            if (feedback.result == null &&
                waited >= const Duration(seconds: 30)) {
              feedback.message = '暂未读回核对状态，请刷新后再核对';
              feedback.watching = false;
            } else if (waited >= const Duration(minutes: 5)) {
              feedback.watching = false;
            }
          });
        }),
      );
    } finally {
      _readingGenerationChecks = false;
      if (!_generationChecks.values.any((feedback) => feedback.watching)) {
        _generationCheckTimer?.cancel();
        _generationCheckTimer = null;
      }
    }
  }

  Future<bool> perform(String method, [List<dynamic> args = const []]) async {
    try {
      final result = await bridge.run(method, args);
      if (!mounted) return false;
      if (result is Map && result['unreadyPrinter'] is String) {
        await showPrinterNotReady(
          context,
          bridge: bridge,
          printer: result['unreadyPrinter'] as String,
          message: result['message'] as String,
        );
        return false;
      }
      if (result is Map && result['needConfirm'] == true) {
        final agreed = await confirm(
          '驱动报告缺纸',
          '${result['message']}\n请核实纸匣已有纸，确认是误报后才忽略缺纸继续。',
          '已核实，继续打印',
        );
        if (agreed) {
          return await perform(method, [
            args.first,
            {
              if (args.elementAtOrNull(1) case final Map options) ...options,
              'ignorePaperOut': true,
            },
          ]);
        }
        return false;
      }
      if (method == 'trialPrintItem') {
        await showAppMessage(context, message: '试打印命令已受理，请核对实物；工单状态未修改。');
      }
      return true;
    } catch (e) {
      if (mounted) {
        await showAppMessage(
          context,
          title: '操作未完成',
          message: appErrorMessage(e),
        );
      }
      return false;
    }
  }

  Future<bool> confirm(String title, String message, String action) =>
      showAppConfirm(context, title: title, message: message, action: action);

  Future<void> query({int number = 1, int issuePage = 1}) async {
    selected.clear();
    await perform('queryJobs', [
      {
        'printStatus': filter,
        'pageNum': number,
        'pageSize': 20,
        'issuePage': issuePage,
        'createdFrom': dates == null ? '' : shanghaiDateTime(dates!.start),
        'createdTo': dates == null ? '' : shanghaiDateTime(dates!.end),
      },
    ]);
  }

  void openConfig() => _scaffoldKey.currentState?.openEndDrawer();

  Future<void> _openLocation(String id) async {
    if (_openingLocation != null) return;
    final switched = bridge.config['activeScenicProfileId'] != id;
    if (switched) {
      if (printLocationSwitchLocked(bridge)) return;
      final opening = _openingLocation = Object();
      final activated = await perform(
        bridge.readOnly ? 'browseScenicProfile' : 'activateScenicProfile',
        [
          {'id': id},
        ],
      );
      if (!mounted || _openingLocation != opening) return;
      _openingLocation = null;
      if (!activated || bridge.config['activeScenicProfileId'] != id) return;
    }
    setState(() {
      if (switched) {
        _clearGenerationFeedback();
        selected.clear();
        _viewingBatches = false;
      }
      _queueProfile = id;
      _showQueue = true;
    });
  }

  void _showLocations() {
    _openingLocation = null;
    setState(() {
      _queueProfile = null;
      _showQueue = false;
    });
  }

  String get scenicLabel {
    final name = '${bridge.config['scenicName'] ?? ''}'.trim();
    return name.isEmpty ? '（未返回名称）' : name;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded) return _embeddedShell();
    return Scaffold(
      body: SafeArea(
        child: Row(
          children: [
            NavigationRail(
              extended: MediaQuery.sizeOf(context).width >= 1080,
              backgroundColor: Colors.white,
              selectedIndex: page.clamp(0, 2),
              leading: const Padding(
                padding: EdgeInsets.fromLTRB(12, 24, 12, 32),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.camera_outlined, color: accent, size: 28),
                    SizedBox(width: 10),
                    Text(
                      appBrandName,
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              onDestinationSelected: (index) => setState(() => _page = index),
              destinations: const [
                NavigationRailDestination(
                  icon: Icon(Icons.print_outlined),
                  label: Text('打印工单'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.tune_outlined),
                  label: Text('打印设置'),
                ),
                NavigationRailDestination(
                  icon: Icon(Icons.receipt_long_outlined),
                  label: Text('运行日志'),
                ),
              ],
            ),
            const VerticalDivider(width: 1),
            Expanded(child: _standaloneBody()),
          ],
        ),
      ),
    );
  }

  Widget _standaloneBody() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if ((page == 0 && bridge.configured) || page != 0) header(),
      if (page == 0 && bridge.canSend) PrinterStatusStrip(bridge: bridge),
      if (page == 0 && !bridge.canSend) _serviceStatus(),
      if (bridge.busy && !bridge.backgroundPrinting)
        const LinearProgressIndicator(minHeight: 2),
      if (bridge.error != null && bridge.canSend)
        Container(
          color: const Color(0xfffff0e8),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
          child: WorkstationSelectableText(
            appErrorMessage(bridge.error!),
            style: const TextStyle(color: Color(0xff923f20)),
          ),
        ),
      if (bridge.systemPrinterIssue case final issue?)
        MaterialBanner(
          content: Text(issue),
          actions: [
            TextButton(
              onPressed: bridge.checkSystemPrinters,
              child: const Text('重新检查打印机'),
            ),
          ],
        ),
      if (bridge.configured && bridge.config['printerStatusAvailable'] != true)
        const Padding(
          padding: EdgeInsets.all(12),
          child: Text(
            '当前平台未配置打印状态观察：送打受理无法证明实际出纸，请核对实物。',
            style: TextStyle(color: Color(0xff923f20)),
          ),
        ),
      Expanded(
        child: IndexedStack(
          sizing: StackFit.expand,
          index: (!bridge.configured && bridge.canSend) || page == 1
              ? 0
              : page == 0
              ? 1
              : 2,
          children: [
            _settingsContent(embedded: false),
            bridge.configured
                ? jobsView()
                : const Center(child: Text('请先在「打印设置」申请景区打印权限。')),
            if (bridge.canSend) logsView() else _serviceStatus(),
          ],
        ),
      ),
    ],
  );

  Widget _embeddedShell() {
    final showQueue = _showQueue && bridge.configured;
    return PopScope(
      canPop: !showQueue,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || !showQueue) return;
        final scaffold = _scaffoldKey.currentState;
        if (scaffold?.isEndDrawerOpen ?? false) {
          scaffold!.closeEndDrawer();
        } else {
          _showLocations();
        }
      },
      child: _embeddedScaffold(showQueue),
    );
  }

  Widget _embeddedScaffold(bool showQueue) {
    final putControlsInHeader =
        showQueue &&
        widget.onBack != null &&
        MediaQuery.sizeOf(context).width >= 960 &&
        MediaQuery.textScalerOf(context).scale(14) <= 17;
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: widget.onBack == null
          ? null
          : AppBar(
              backgroundColor: WorkstationStyle.card,
              surfaceTintColor: Colors.transparent,
              toolbarHeight: 64,
              titleSpacing: 8,
              shape: const Border(
                bottom: BorderSide(color: WorkstationStyle.line),
              ),
              leading: IconButton(
                tooltip: showQueue ? '返回打印点列表' : '返回工作台',
                icon: const Icon(Icons.arrow_back),
                onPressed: () {
                  _scaffoldKey.currentState?.closeEndDrawer();
                  if (showQueue) {
                    _showLocations();
                  } else {
                    _openingLocation = null;
                    widget.onBack!();
                  }
                },
              ),
              title: const Text(
                '打印照片',
                style: TextStyle(
                  color: WorkstationStyle.ink,
                  fontWeight: FontWeight.w700,
                ),
              ),
              actions: [
                if (putControlsInHeader && bridge.canSend && bridge.configured)
                  _autoPrintControl(),
                if (putControlsInHeader) _printSettingsButton(),
                if (!showQueue) ...[
                  UpdateButton(
                    session: widget.session,
                    builder:
                        MediaQuery.sizeOf(context).width < 520 &&
                            widget.locationHeaderAction != null
                        ? (check) => IconButton(
                            tooltip: check == null ? '正在检查…' : '检查更新',
                            onPressed: check,
                            icon: const Icon(Icons.system_update_alt),
                          )
                        : null,
                  ),
                  ?widget.locationHeaderAction,
                ],
                const SizedBox(width: 8),
              ],
            ),
      body: Scaffold(
        key: _scaffoldKey,
        backgroundColor: Colors.transparent,
        endDrawer: Drawer(
          width: MediaQuery.sizeOf(context).width.clamp(280, 560),
          backgroundColor: WorkstationStyle.card,
          child: SafeArea(
            child: Column(
              children: [
                ListTile(
                  title: const Text(
                    '打印设置',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
                  ),
                  trailing: IconButton(
                    tooltip: '关闭打印设置',
                    onPressed: () =>
                        _scaffoldKey.currentState?.closeEndDrawer(),
                    icon: const Icon(Icons.close),
                  ),
                ),
                const Divider(height: 1, color: WorkstationStyle.line),
                Expanded(child: _settingsContent(embedded: true)),
              ],
            ),
          ),
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              _serviceStatus(),
              Expanded(
                child: IndexedStack(
                  sizing: StackFit.expand,
                  index: showQueue ? 1 : 0,
                  children: [
                    Column(
                      children: [
                        if (bridge.canSend) _recoveryBanner(),
                        Expanded(
                          child: PrintLocationsPage(
                            bridge: bridge,
                            settingsButton: _printSettingsButton(),
                            onOpen: _openLocation,
                            perform: perform,
                            session: widget.session,
                          ),
                        ),
                      ],
                    ),
                    if (showQueue) _embeddedWorkspace(putControlsInHeader),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _recoveryBanner() {
    final jobs = (bridge.state['recoveryJobs'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    if (jobs.isEmpty) return const SizedBox.shrink();
    return MaterialBanner(
      content: Text('${jobs.length} 单打印待核对。请先对照已出纸照片和系统打印队列。'),
      actions: [
        TextButton(
          onPressed: bridge.working || bridge.state['manualPrintBusy'] == true
              ? null
              : () => _openRecovery('${jobs.first['id']}'),
          child: Text('核对工单 ${jobs.first['id']}'),
        ),
      ],
    );
  }

  Future<void> _openRecovery(String id) => showDialog<void>(
    context: context,
    builder: (_) =>
        PrintRecoveryDialog(bridge: bridge, jobId: id, perform: perform),
  );

  Widget _embeddedWorkspace(bool putControlsInHeader) {
    final pad = MediaQuery.sizeOf(context).width >= 960 ? 20.0 : 12.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(pad, 12, pad, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!putControlsInHeader)
            Wrap(
              spacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (bridge.canSend && bridge.configured) _autoPrintControl(),
                _printSettingsButton(),
              ],
            ),
          if (bridge.canSend && bridge.printing)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 6),
              child: Text(
                '正在打印，请勿关闭设备',
                style: TextStyle(color: WorkstationStyle.muted),
              ),
            ),
          if (bridge.busy && !bridge.backgroundPrinting)
            const LinearProgressIndicator(minHeight: 2),
          if (bridge.error case final error? when bridge.canSend)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: WorkstationSelectableText(
                appErrorMessage(error),
                style: const TextStyle(color: WorkstationStyle.bad),
              ),
            ),
          if (bridge.canSend &&
              bridge.configured &&
              bridge.config['printerStatusAvailable'] != true)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 6),
              child: Text(
                '未配置打印状态监测，请核对实物是否出纸。',
                style: TextStyle(color: WorkstationStyle.warn),
              ),
            ),
          if (!putControlsInHeader) const SizedBox(height: 8),
          if (bridge.canSend) PrinterStatusStrip(bridge: bridge),
          Expanded(child: jobsView(compact: true)),
        ],
      ),
    );
  }

  Widget _printSettingsButton() => TextButton.icon(
    key: const ValueKey('print-settings-button'),
    onPressed: openConfig,
    style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
    icon: const Icon(Icons.tune_outlined, size: 18),
    label: const Text('打印设置'),
  );

  Widget _autoPrintControl() {
    final enabled = bridge.state['autoPrint'] == true;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '自动打印 ${enabled ? '开启' : '关闭'}',
          style: const TextStyle(color: WorkstationStyle.ink, fontSize: 13),
        ),
        if (bridge.printing && !enabled && !bridge.backgroundPrinting)
          TextButton(
            onPressed: () => perform('autoPrint', [false]),
            child: const Text('当前单结束后停止'),
          ),
        const SizedBox(width: 4),
        Semantics(
          label: '自动打印',
          child: Switch(
            value: enabled,
            activeTrackColor: WorkstationStyle.accent,
            onChanged: bridge.configured &&
                    (!bridge.busy || enabled || bridge.backgroundPrinting)
                ? (value) async {
                    if (!value ||
                        await confirm(
                          '开启自动打印',
                          '有新任务时会自动打印。请确认打印机和相纸已准备好。',
                          '开启自动打印',
                        )) {
                      if (mounted) await perform('autoPrint', [value]);
                    }
                  }
                : null,
          ),
        ),
      ],
    );
  }

  Widget header() => Container(
    color: Colors.white,
    padding: const EdgeInsets.all(24),
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 16,
      runSpacing: 12,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.embedded ? '打印任务' : ['打印工作台', '打印设置', '运行日志'][page],
              style: const TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w700,
                color: ink,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              bridge.configured
                  ? '${bridge.config['scenicName']}${bridge.printing ? ' · 正在打印，请勿关闭设备' : ''}'
                  : '连接景区，配置打印机后开始工作',
              style: const TextStyle(color: muted),
            ),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              bridge.connected ? Icons.check_circle_outline : Icons.sync,
              size: 18,
              color: bridge.connected ? accent : muted,
            ),
            const SizedBox(width: 6),
            Text(
              bridge.printing
                  ? '打印中'
                  : bridge.connected
                  ? '打印服务已连接'
                  : '连接中',
            ),
            const SizedBox(width: 20),
            if (bridge.canSend) _autoPrintControl(),
          ],
        ),
      ],
    ),
  );

  Widget jobsView({bool compact = false}) {
    final state = bridge.state;
    final generating = filter == _generatingFilter;
    final loadedFilter = state['jobQuery']?['printStatus'];
    final matchesFilter =
        loadedFilter == filter || (loadedFilter == null && !generating);
    final pending = filter == 'UNPRINTED';
    final jobs = !matchesFilter
        ? <Json>[]
        : pending
        ? _pendingRows(state)
        : bridge.jobs;
    final ids = generating || !bridge.canSend
        ? <String>{}
        : {
            for (final job in jobs)
              if (_JobAction.values.any((action) => action.supports(job)))
                '${job['id']}',
          };
    selected.retainAll(ids);
    final jobPage = matchesFilter ? state['jobPage'] : null;
    final listError = matchesFilter ? state['listError'] as String? : null;
    final recoveryError = state['recoveryError'] as String? ?? '';
    final loading = state['listBusy'] == true || bridge.working;
    final total = (jobPage?['total'] as num?)?.toInt() ?? 0;
    final number = (jobPage?['pageNum'] as num?)?.toInt() ?? 1;
    if (jobPage != null) _queuePage = number;
    final pageSize = (jobPage?['pageSize'] as num?)?.toInt() ?? 20;
    return Padding(
      padding: EdgeInsets.all(compact ? 0 : 16),
      child: Material(
        color: WorkstationStyle.card,
        shape: const RoundedRectangleBorder(
          side: BorderSide(color: WorkstationStyle.line),
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final table =
                bounds.maxWidth >= 740 &&
                MediaQuery.textScalerOf(context).scale(14) <= 17;
            final header = table && jobs.isNotEmpty
                ? ColoredBox(
                    color: WorkstationStyle.bg,
                    child: DefaultTextStyle.merge(
                      style: const TextStyle(
                        color: WorkstationStyle.muted,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                      child: _queueColumns(
                        checkbox: generating || !bridge.canSend
                            ? null
                            : _selectAll(ids),
                        identity: Text(
                          generating ? '取片卡尾号 / 小票' : '取片卡尾号 / 任务',
                        ),
                        photos: const Text('照片预览'),
                        details: const Text('打印内容'),
                        status: const Text('状态'),
                        time: Text(generating ? '提交时间' : '创建时间'),
                        action: generating || !bridge.canSend
                            ? null
                            : const Text('操作'),
                      ),
                    ),
                  )
                : null;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 60),
                  child: _viewingBatches || selected.isEmpty
                      ? _queueToolbar(number)
                      : _batchToolbar(
                          jobs
                              .where((job) => selected.contains('${job['id']}'))
                              .toList(),
                          selectAll: table ? null : _selectAll(ids),
                        ),
                ),
                const Divider(height: 1, color: WorkstationStyle.line),
                if (_viewingBatches)
                  Expanded(
                    child: PhotoBatchTimeline(
                      key: ValueKey(bridge.config['activeScenicProfileId']),
                      call: bridge.call,
                      scenicName: scenicLabel,
                    ),
                  )
                else ...[
                  if (state['printerErrors'] case final Map errors
                      when pending && errors.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Tooltip(
                        message: errors.entries
                            .map((entry) => '${entry.key} · ${entry.value}')
                            .join('\n'),
                        child: Text(
                          errors.entries
                              .map((entry) => '${entry.key} · ${entry.value}')
                              .join('　'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: WorkstationStyle.warn),
                        ),
                      ),
                    ),
                  if (pending && recoveryError.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Text(
                        recoveryError,
                        style: const TextStyle(color: WorkstationStyle.warn),
                      ),
                    ),
                  if (pending && matchesFilter)
                    _printIssueControls(state, number),
                  if (jobs.isNotEmpty &&
                      listError != null &&
                      listError.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Text(appErrorMessage(listError)),
                    ),
                  ?header,
                  Expanded(
                    child: jobs.isEmpty
                        ? Center(
                            child: Text(
                              _emptyQueueMessage(
                                generating,
                                loading,
                                listError,
                              ),
                              style: const TextStyle(
                                color: WorkstationStyle.muted,
                              ),
                            ),
                          )
                        : ListView.separated(
                            key: PageStorageKey((
                              filter,
                              dates,
                              number,
                              bridge.config['activeScenicProfileId'],
                            )),
                            padding: EdgeInsets.zero,
                            itemCount: jobs.length,
                            separatorBuilder: (_, _) => const Divider(
                              height: 1,
                              color: WorkstationStyle.line,
                            ),
                            itemBuilder: (context, index) => generating
                                ? _generatingRow(jobs[index], table: table)
                                : _jobRow(jobs[index], table: table),
                          ),
                  ),
                  const Divider(height: 1, color: WorkstationStyle.line),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '${pending ? '排队' : '共'} $total 单 · 第 $number 页',
                          style: const TextStyle(color: WorkstationStyle.muted),
                        ),
                        IconButton(
                          tooltip: '上一页',
                          onPressed: number > 1 && !bridge.queryBusy
                              ? () => query(number: number - 1)
                              : null,
                          icon: const Icon(Icons.chevron_left),
                        ),
                        IconButton(
                          tooltip: '下一页',
                          onPressed:
                              number * pageSize < total && !bridge.queryBusy
                              ? () => query(number: number + 1)
                              : null,
                          icon: const Icon(Icons.chevron_right),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  String _emptyQueueMessage(bool generating, bool loading, String? listError) {
    if (loading) return generating ? '正在查询生成中的任务…' : '正在查询打印工单…';
    if (listError != null && listError.isNotEmpty) {
      return appErrorMessage(listError);
    }
    return generating ? '暂无正在生成的任务' : '暂无符合条件的打印任务';
  }

  Widget _queueToolbar(int pageNumber) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Wrap(
          spacing: 2,
          children: [
            for (final entry in const {
              'UNPRINTED': '待打印',
              _generatingFilter: '生成中',
              'PRINTED': '已打印',
            }.entries)
              _queueTab(
                entry.value,
                !_viewingBatches && filter == entry.key,
                () {
                  final changed = filter != entry.key;
                  setState(() {
                    _viewingBatches = false;
                    filter = entry.key;
                  });
                  if (changed) query();
                },
              ),
            _queueTab(
              '查看批次',
              _viewingBatches,
              bridge.canSend
                  ? () {
                      setState(() => _viewingBatches = true);
                    }
                  : null,
            ),
          ],
        ),
        Wrap(
          spacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (!_viewingBatches && filter == _generatingFilter)
              if (_generationNotice case (final message, final ready))
                if (ready)
                  TextButton(
                    onPressed: () {
                      setState(() {
                        _generationNotice = null;
                        filter = 'UNPRINTED';
                      });
                      query();
                    },
                    child: Text('$message · 查看待打印'),
                  )
                else
                  Semantics(
                    liveRegion: true,
                    child: Text(message, style: _jobMeta),
                  ),
            if (!_viewingBatches) ...[
              JobCreatedRangeField(
                value: dates,
                enabled: !bridge.queryBusy,
                onChanged: (range) {
                  setState(() => dates = range);
                  query();
                },
              ),
              IconButton(
                tooltip: filter == _generatingFilter ? '刷新生成中的任务' : '刷新打印任务',
                onPressed: bridge.queryBusy
                    ? null
                    : () => query(number: pageNumber),
                icon: const Icon(Icons.refresh, size: 20),
              ),
            ],
            if (widget.embedded && bridge.canSend)
              TextButton.icon(
                style: _queueButtonStyle(),
                onPressed: _openLogs,
                icon: const Icon(Icons.history, size: 18),
                label: const Text('打印记录'),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _queueTab(String label, bool active, VoidCallback? onPressed) =>
      Semantics(
        selected: active,
        child: TextButton(
          style: _queueButtonStyle(
            foreground: active
                ? WorkstationStyle.accent
                : WorkstationStyle.muted,
            background: active ? WorkstationStyle.accentSoft : null,
          ),
          onPressed: bridge.queryBusy ? null : onPressed,
          child: Text(label),
        ),
      );

  List<Json> _pendingRows(Json state) {
    final issues = state['printIssues']?['list'] as List? ?? const [];
    final local = state['localPrintIssues'] as List? ?? const [];
    final recovery = state['recoveryJobs'] as List? ?? const [];
    final active =
        state['activePrintJobs'] as List? ?? [?state['activePrintJob']];
    final byId = <String, Json>{
      for (final row in [
        ...bridge.jobs,
        ...issues,
        ...local,
        ...recovery,
        ...active,
      ])
        '${row['id']}': Map<String, dynamic>.from(row as Map),
    };
    // 工单 ID 是十进制字符串，按位数和字典序排序以保留任意精度。
    return byId.values.toList()..sort((left, right) {
      final a = '${left['id']}';
      final b = '${right['id']}';
      final length = b.length.compareTo(a.length);
      return length == 0 ? b.compareTo(a) : length;
    });
  }

  Widget _printIssueControls(Json state, int queuePage) {
    final page = state['printIssues'] as Map?;
    final error = state['printIssuesError'] as String? ?? '';
    final total = (page?['total'] as num?)?.toInt() ?? 0;
    final number = (page?['pageNum'] as num?)?.toInt() ?? 1;
    final size = (page?['pageSize'] as num?)?.toInt() ?? 10;
    if (error.isNotEmpty) {
      return TextButton.icon(
        style: _queueButtonStyle(foreground: WorkstationStyle.warn),
        onPressed: bridge.busy
            ? null
            : () => query(number: queuePage, issuePage: number),
        icon: const Icon(Icons.warning_amber_outlined, size: 18),
        label: const Text('打印异常列表加载失败，点击重试'),
      );
    }
    if (total <= size) return const SizedBox.shrink();
    return Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text('打印异常 $total 单 · 第 $number 页'),
        IconButton(
          tooltip: '上一页打印异常',
          onPressed: number > 1 && !bridge.busy
              ? () => query(number: queuePage, issuePage: number - 1)
              : null,
          icon: const Icon(Icons.chevron_left),
        ),
        IconButton(
          tooltip: '下一页打印异常',
          onPressed: number * size < total && !bridge.busy
              ? () => query(number: queuePage, issuePage: number + 1)
              : null,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }

  void _openLogs() => showDialog<void>(
    context: context,
    builder: (context) => PrintLogDialog(
      logs: (bridge.snapshot['logs'] as List? ?? const []).cast<Json>(),
    ),
  );

  ButtonStyle _queueButtonStyle({
    Color foreground = WorkstationStyle.muted,
    Color? background,
  }) => TextButton.styleFrom(
    foregroundColor: foreground,
    backgroundColor: background,
    minimumSize: const Size(44, 44),
    padding: const EdgeInsets.symmetric(horizontal: 10),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(8)),
    ),
  );

  Widget _batchToolbar(List<Json> jobs, {Widget? selectAll}) {
    final eligible = jobs.where(_JobAction.confirm.supports).toList();
    final actions = _JobAction.values.where(
      (action) => action == _JobAction.confirm
          ? eligible.isNotEmpty
          : jobs.every(action.supports),
    );
    final ids = jobs.map((job) => '${job['id']}').toList();
    return ColoredBox(
      color: WorkstationStyle.accentSoft,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Wrap(
          spacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ?selectAll,
            Semantics(
              liveRegion: true,
              child: Text(
                '已选 ${jobs.length} 单',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            if (actions.isEmpty)
              const Text(
                '请勾选相同状态的工单',
                style: TextStyle(color: WorkstationStyle.muted),
              ),
            for (final action in actions)
              if (action == _JobAction.print)
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: WorkstationStyle.accent,
                    minimumSize: const Size(44, 44),
                    shape: const RoundedRectangleBorder(
                      borderRadius: BorderRadius.all(Radius.circular(8)),
                    ),
                  ),
                  onPressed: bridge.busy
                      ? null
                      : () => _applyJobAction(action, ids, jobs),
                  icon: const Icon(Icons.print_outlined, size: 18),
                  label: const Text('打印选中'),
                )
              else if (action == _JobAction.confirm)
                OutlinedButton.icon(
                  icon: const Icon(Icons.done_all, size: 18),
                  label: Text('标记已打印（${eligible.length} 单）'),
                  onPressed: bridge.busy
                      ? null
                      : () => _applyJobAction(
                          action,
                          [for (final job in eligible) "${job['id']}"],
                          eligible,
                          jobs.length - eligible.length,
                        ),
                )
              else
                TextButton(
                  style: _queueButtonStyle(foreground: WorkstationStyle.ink),
                  onPressed: bridge.busy
                      ? null
                      : () => _applyJobAction(action, ids, jobs),
                  child: Text(action.label),
                ),
            TextButton(
              style: _queueButtonStyle(),
              onPressed: () => setState(selected.clear),
              child: const Text('取消选择'),
            ),
          ],
        ),
      ),
    );
  }

  Future<Map<String, int>?> _confirmPaperCounts(
    Map<String, int> minimum,
    String scope,
  ) {
    final form = GlobalKey<FormState>();
    final counts = <String, int>{};
    return showDialog<Map<String, int>>(
      context: context,
      builder: (context) => WorkstationFormDialog(
        title: '确认已打印',
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(scope),
              const Text(
                '请先核对所有工单已出齐。以下旧工单没有原始清单，请按实物填写总张数，含已完成的部分。本操作不会再次打印。',
              ),
              for (final entry in minimum.entries)
                TextFormField(
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: '工单 #${entry.key} 实际出纸总张数',
                  ),
                  validator: (value) {
                    final text = value?.trim() ?? '';
                    final count = int.tryParse(text, radix: 10);
                    if (count == null || count < 1 || count > 2147483647) {
                      return '请填写有效的正整数';
                    }
                    if (count < entry.value) {
                      return '已完成 ${entry.value} 张，不能少于此数量';
                    }
                    return null;
                  },
                  onSaved: (value) =>
                      counts[entry.key] = int.parse(value!.trim(), radix: 10),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                form.currentState!.save();
                Navigator.pop(context, counts);
              }
            },
            child: const Text('确认已打印'),
          ),
        ],
      ),
    );
  }

  Future<void> _applyJobAction(
    _JobAction action,
    List<String> ids, [
    List<Json> jobs = const [],
    int skipped = 0,
  ]) async {
    // 核对纸面期间列表可能刷新，提交弹窗打开时看到的状态和次数。
    final progress = {
      if (action == _JobAction.resume)
        for (final job in jobs)
          '${job['id']}': {
            'attempt': job['attempt'],
            'completedSheets': job['completedSheets'],
          },
    };
    final statuses = {for (final job in jobs) '${job['id']}': job['status']};
    final attempts = {for (final job in jobs) '${job['id']}': job['attempt']};
    if (action == _JobAction.resume &&
        !await confirm('续打剩余照片', '补纸后请先核对纸面和打印队列。照片未出齐且队列无待出作业时再续打。', '续打')) {
      return;
    }
    final queuedCounts = {
      for (final job in jobs)
        if (action == _JobAction.confirm && job['status'] == 'QUEUED')
          "${job['id']}": job['totalSheets'] as int,
    };
    Map<String, int>? paperCounts;
    if (action == _JobAction.confirm) {
      final scope = [
        '本次标记 ${ids.length} 单${skipped > 0 ? "，跳过 $skipped 单" : ""}。',
        if (queuedCounts.isNotEmpty)
          '待打印 ${queuedCounts.length} 单，共 ${queuedCounts.values.reduce((a, b) => a + b)} 张，按整单登记。',
        '打印任务 ${ids.map((id) => "#$id").join("、")}',
      ].join('\n');
      final minimum = <String, int>{
        for (final job in jobs)
          if (job['paperCountRequired'] == true)
            '${job['id']}': job['completedSheets'] as int,
      };
      if (minimum.isNotEmpty) {
        paperCounts = await _confirmPaperCounts(minimum, scope);
        if (paperCounts == null) return;
      } else if (!await confirm(
        '确认已打印',
        '$scope\n请先核对纸面已齐。本操作只更新状态，不会再次打印。',
        '确认已打印',
      )) {
        return;
      }
    }
    if (action == _JobAction.reset &&
        !await confirm('标记为未打印', '将重置整单进度。后续打印会从头出纸，请核对实物，避免重复。', '标记未打印')) {
      return;
    }
    if (mounted) {
      await perform(action.method, [
        ids,
        if (action == _JobAction.confirm || action == _JobAction.reset)
          attempts,
        if (action == _JobAction.reset) statuses,
        if (paperCounts != null || queuedCounts.isNotEmpty) paperCounts,
        if (queuedCounts.isNotEmpty) queuedCounts,
        if (action == _JobAction.resume) {'progress': progress},
      ]);
    }
  }

  Widget _selectAll(Set<String> ids) => Tooltip(
    message: '选择本页任务',
    child: Checkbox(
      tristate: true,
      value: selected.isEmpty
          ? false
          : selected.length == ids.length
          ? true
          : null,
      onChanged: bridge.busy || ids.isEmpty
          ? null
          : (_) => setState(() {
              if (selected.length == ids.length) {
                selected.clear();
              } else {
                selected.addAll(ids);
              }
            }),
    ),
  );

  Widget _queueColumns({
    Widget? checkbox,
    required Widget identity,
    required Widget photos,
    required Widget details,
    required Widget status,
    required Widget time,
    Widget? action,
  }) => Padding(
    padding: const EdgeInsets.only(left: 4, right: 16),
    child: Row(
      spacing: 10,
      children: [
        SizedBox(
          width: 44,
          child: checkbox ?? const SizedBox(height: kMinInteractiveDimension),
        ),
        Expanded(flex: 14, child: identity),
        Expanded(flex: 17, child: photos),
        Expanded(flex: 22, child: details),
        Expanded(flex: 10, child: status),
        Expanded(flex: 14, child: time),
        SizedBox(width: 104, child: Center(child: action)),
      ],
    ),
  );

  Widget _generationCheckControl(
    String receiptId,
    String taskId,
    Json remote,
    String cardTail,
  ) {
    final local = _generationChecks[(receiptId, taskId)];
    final label = remote['label'] as String?;
    if (label == null) return const SizedBox.shrink();
    final localResult = local?.result;
    final sameAttempt =
        remote['requestId'] != null && remote['requestId'] == local?.requestId;
    final current =
        sameAttempt && (remote['checkedAt'] != null || localResult == null)
        ? remote
        : localResult ?? remote;
    final outcome = current['outcome'];
    final state = current['status'];
    final checkedAt = DateTime.tryParse('${current['checkedAt'] ?? ''}');
    final time = checkedAt == null
        ? ''
        : ' · ${_formatQueueTime(checkedAt).substring(11)}';
    final message = local?.submitting == true
        ? '正在提交核对…'
        : local?.message ??
              switch (outcome) {
                'IN_PROGRESS' => '已找到原任务 · 核对时仍在处理',
                'NOT_FOUND' => '暂未查到原任务$time',
                'QUERY_TIMEOUT' => '查询原任务超时$time',
                'UNCONFIRMED' => '结果仍待确认$time',
                'ARCHIVED' => '已归档$time',
                'FAILED' => '核对确认失败$time',
                _ when state == 'RUNNING' =>
                  current['querying'] == false ? '已提交核对 · 等待查询' : '正在核对原任务',
                _ => null,
              };
    final canCheck =
        state == 'READY' &&
        local?.submitting != true &&
        (local?.watching != true ||
            (outcome != null && (sameAttempt || localResult != null)));
    if (message == null && !canCheck) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (message != null)
            Semantics(
              liveRegion: true,
              child: Wrap(
                spacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (local?.submitting == true ||
                      state == 'RUNNING' && current['querying'] == true)
                    const SizedBox.square(
                      dimension: 12,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  Text('$label · $message', style: _jobMeta),
                ],
              ),
            ),
          if (canCheck)
            OutlinedButton(
              onPressed: !bridge.canSend || widget.session == null
                  ? null
                  : () => _checkGenerationImage(
                      receiptId,
                      taskId,
                      label,
                      cardTail,
                    ),
              child: Text('${outcome == null ? '核对原任务' : '再次核对'} · $label'),
            ),
        ],
      ),
    );
  }

  Widget _generatingRow(Json receipt, {required bool table}) {
    final id = receipt['receiptId'] as String;
    final tail = (receipt['cardTail'] as String?)?.trim() ?? '';
    final time = _formatQueueTime(
      DateTime.parse(receipt['submittedAt'] as String),
    );
    final identity = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tail.isEmpty ? '无取片卡' : tail,
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
        Text('小票 #$id', style: _jobMeta),
      ],
    );
    final progress = receipt['generationProgress'];
    final retries = progress is Map && progress['retries'] is List
        ? (progress['retries'] as List).whereType<Json>()
        : const <Json>[];
    final checks = {
      if (progress is Map && progress['checks'] is List)
        for (final check in (progress['checks'] as List).whereType<Json>())
          if (check['taskId'] is String) check['taskId'] as String: check,
    };
    for (final entry in _generationChecks.entries) {
      final (receiptId, taskId) = entry.key;
      if (receiptId == id) {
        checks.putIfAbsent(taskId, () => {'label': entry.value.label});
      }
    }
    final (generationStatus, progressLabel, issues) = switch (progress) {
      {
        'status': final String state,
        'completed': final int completed,
        'expected': final int? expected,
        'issues': final List<dynamic> messages,
      }
          when const {'GENERATING', 'UNKNOWN', 'FAILED'}.contains(state) &&
              completed >= 0 &&
              (expected == null || expected > 0) &&
              messages.every((message) => message is String) =>
        (
          state,
          expected == null
              ? '创意已生成 $completed 张，总数待核'
              : '创意已生成 $completed / $expected 张',
          messages.cast<String>(),
        ),
      null => (_generatingFilter, '当前服务未提供生成进度', const <String>[]),
      _ => ('UNKNOWN', '生成进度数据待核对', const <String>[]),
    };
    final status = StatusBadge(status: generationStatus);
    final submittedLabel = Text(time, style: _jobMeta);
    final originalCount = receipt['originalPhotoCount'] as int?;
    final estimatedTotal = receipt['estimatedTotalSheets'] as int?;
    final summary = receipt['estimatedContentSummary'] as String?;
    final photos = originalCount != null && originalCount > 0
        ? JobThumbnails.originals(
            bridge: bridge,
            receiptId: id,
            originalUrls: (receipt['originalThumbnailUrls'] as List)
                .cast<String>(),
            originalPhotoCount: originalCount,
          )
        : Text(switch (originalCount) {
            0 => '无原片',
            _ when summary == null => '当前服务未提供原片预览',
            _ => '原片待核',
          }, style: _jobMeta);
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          progressLabel,
          style: const TextStyle(
            fontWeight: FontWeight.w600,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
        for (final issue in issues)
          Text(issue, style: _jobMeta.copyWith(color: WorkstationStyle.warn)),
        for (final entry in checks.entries)
          _generationCheckControl(id, entry.key, entry.value, tail),
        for (final retry in retries)
          if (retry case {
            'taskId': final String taskId,
            'label': final String label,
            'status': final String state,
          })
            if (state == 'RUNNING')
              Text('$label · 补生成处理中', style: _jobMeta)
            else if (state == 'READY')
              OutlinedButton(
                onPressed:
                    !bridge.canSend || bridge.busy || widget.session == null
                    ? null
                    : () => perform('retryGenerationImage', [id, taskId]),
                child: Text('补生成 · $label'),
              ),
        if (estimatedTotal != null)
          Text(
            '预计 $estimatedTotal 张',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        Text(summary ?? '当前服务未提供打印明细', style: _jobMeta),
      ],
    );
    return ColoredBox(
      key: ValueKey(id),
      color: WorkstationStyle.card,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: table
            ? _queueColumns(
                identity: identity,
                photos: photos,
                details: details,
                status: Align(alignment: Alignment.centerLeft, child: status),
                time: submittedLabel,
              )
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6,
                  children: [
                    Wrap(
                      spacing: 10,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [identity, status],
                    ),
                    photos,
                    details,
                    submittedLabel,
                  ],
                ),
              ),
      ),
    );
  }

  Widget _jobRow(Json job, {required bool table}) {
    final id = '${job['id']}';
    final tail = '${job['cardTail'] ?? ''}'.trim();
    final phone = '${job['phone'] ?? ''}'.trim();
    final total = (job['totalSheets'] as num?)?.toInt();
    final completed = (job['completedSheets'] as num?)?.toInt() ?? 0;
    final reason = '${job['errorReason'] ?? ''}'.trim();
    final state = '${job['status']}';
    final printStage = job['printStage'] as String?;
    final summary = '${job['contentSummary'] ?? '内容未知'}';
    final locations = (job['pickupLocations'] as List? ?? const []).cast<Map>();
    final printer = '${job['printer'] ?? ''}'.trim();
    final printerLocation = '${job['printerLocation'] ?? ''}'.trim();
    final created = DateTime.tryParse('${job['createdAt']}');
    final time = created == null ? '—' : _formatQueueTime(created);
    final isSelected = selected.contains(id);
    void openPreview() => showDialog<void>(
      context: context,
      builder: (_) => PreviewDialog(
        bridge: bridge,
        jobId: id,
        cardTail: tail,
        contentSummary: summary,
        perform: perform,
      ),
    );

    final checkbox = !bridge.canSend
        ? null
        : Tooltip(
            message: '选择工单 #$id',
            child: Checkbox(
              value: isSelected,
              onChanged:
                  bridge.busy ||
                      !_JobAction.values.any((action) => action.supports(job))
                  ? null
                  : (checked) => setState(() {
                      if (checked == true) {
                        selected.add(id);
                      } else {
                        selected.remove(id);
                      }
                    }),
            ),
          );
    final identity = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tail.isNotEmpty
              ? tail
              : phone.isNotEmpty
              ? phone
              : '无取片卡',
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
        Wrap(
          children: [
            const Text('打印任务 ', style: _jobMeta),
            Text('#$id', style: _jobMeta),
          ],
        ),
        if (tail.isNotEmpty && phone.isNotEmpty) Text(phone, style: _jobMeta),
      ],
    );
    final photos = JobThumbnails(
      key: ValueKey((bridge.config['activeScenicProfileId'], id)),
      bridge: bridge,
      jobId: id,
      contentSummary: summary,
      onOpenPreview: openPreview,
    );
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (total != null && total > 0)
          Text(
            '共 $total 张',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        Text(summary, style: _jobMeta),
        if (state == 'PRINTING' && printer.isNotEmpty)
          Text(
            printerLocation.isEmpty ? printer : '$printerLocation · $printer',
            style: _jobMeta,
          ),
        if (state == 'PRINTED') ...[
          for (final place in locations)
            Text(
              '${place['location'] == '' ? '位置未记录' : place['location']} · ${place['printer']} · ${place['sheets']} 张',
              style: _jobMeta,
            ),
          if (locations.isEmpty) Text('取片位置未记录', style: _jobMeta),
        ],
        if (printStage != null && total != null && total > 0) ...[
          Text('$completed / $total 张', style: _jobMeta),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: SizedBox(
              width: 104,
              child: LinearProgressIndicator(
                minHeight: 3,
                value: (completed / total).clamp(0.0, 1.0),
                semanticsLabel: '工单打印进度',
              ),
            ),
          ),
        ] else if (completed > 0)
          Text(
            total != null && total > 0
                ? '已完成 $completed / $total 张'
                : '已完成 $completed 张',
            style: _jobMeta,
          ),
        if (reason.isNotEmpty)
          Tooltip(
            message: reason,
            child: Text(
              reason,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: _jobMeta.copyWith(color: WorkstationStyle.warn),
            ),
          ),
      ],
    );
    final status = StatusBadge(
      status: printStage ?? switch (state) {
        'FAILED' when reason.startsWith('操作员取消本单') => 'CANCELLED',
        'FAILED' when reason.contains('缺纸') => 'PAPER_OUT',
        _ => state,
      },
    );
    final action = bridge.canSend
        ? _rowAction(job, id)
        : const SizedBox.shrink();
    return ColoredBox(
      key: ValueKey(id),
      color: isSelected ? WorkstationStyle.accentSoft : WorkstationStyle.card,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: table
            ? _queueColumns(
                checkbox: checkbox,
                identity: identity,
                photos: photos,
                details: details,
                status: Align(alignment: Alignment.centerLeft, child: status),
                time: Text(time, style: _jobMeta),
                action: action,
              )
            : Padding(
                padding: const EdgeInsets.only(left: 4, right: 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6,
                  children: [
                    ?checkbox,
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 6,
                        children: [
                          Wrap(
                            spacing: 10,
                            runSpacing: 4,
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [identity, status],
                          ),
                          details,
                          Text(time, style: _jobMeta),
                          SizedBox(
                            width: double.infinity,
                            child: Wrap(
                              spacing: 6,
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [photos, action],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _rowAction(Json job, String id) {
    if (job['canCancel'] == true) {
      return OutlinedButton(
        style: OutlinedButton.styleFrom(foregroundColor: WorkstationStyle.bad),
        onPressed: () async {
          if (await confirm(
            '取消本单',
            '将停止工单 #$id 的后续送打，并尝试取消本单在系统队列里的作业。已送到打印机的照片可能继续出纸。',
            '确认取消本单',
          ) && mounted) {
            await perform('cancelPrintJob', [id]);
          }
        },
        child: const Text('取消本单'),
      );
    }
    if (job['status'] == 'RECOVERY_REQUIRED') {
      return OutlinedButton(
        onPressed: bridge.working || bridge.state['manualPrintBusy'] == true
            ? null
            : () => _openRecovery(id),
        child: const Text('核对打印'),
      );
    }
    final canPrint = _JobAction.print.supports(job);
    final canResume = _JobAction.resume.supports(job);
    final canReprint = job['status'] == 'PRINTED';
    if (canPrint || canResume || canReprint) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              foregroundColor: WorkstationStyle.accent,
              side: const BorderSide(color: WorkstationStyle.line),
              minimumSize: const Size(44, 44),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(8)),
              ),
            ),
            onPressed: bridge.busy
                ? null
                : canResume
                ? () => _applyJobAction(_JobAction.resume, [id], [job])
                : () => showDialog<void>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => PrintSelectionDialog(
                      bridge: bridge,
                      jobId: id,
                      cardTail: '${job['cardTail'] ?? ''}'.trim(),
                      reprint: canReprint,
                      perform: perform,
                    ),
                  ),
            child: Text(canResume ? '续打' : (canReprint ? '重新打印' : '打印本单')),
          ),
          if (canResume) _exceptionMenu(job, id, compact: true),
        ],
      );
    }
    if (job['status'] == 'FAILED' || job['status'] == 'UNKNOWN') {
      return _exceptionMenu(job, id);
    }
    return const SizedBox.shrink();
  }

  Widget _exceptionMenu(Json job, String id, {bool compact = false}) =>
      PopupMenuButton<_JobAction>(
        enabled: !bridge.busy,
        tooltip: '处理异常',
        icon: compact ? const Icon(Icons.more_horiz, size: 18) : null,
        onSelected: (action) => _applyJobAction(action, [id], [job]),
        itemBuilder: (context) => [
          for (final action in [_JobAction.confirm, _JobAction.reset])
            if (action.supports(job))
              PopupMenuItem(value: action, child: Text(action.label)),
        ],
        child: compact
            ? null
            : const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [Text('处理异常'), Icon(Icons.expand_more, size: 16)],
                ),
              ),
      );

  static const _jobMeta = TextStyle(
    color: WorkstationStyle.muted,
    fontSize: 12,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  Widget logsView() => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      const Text('日志仅记录运行事件', style: TextStyle(color: muted)),
      const SizedBox(height: 16),
      for (final entry in (bridge.snapshot['logs'] as List? ?? []).reversed)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: WorkstationSelectableText(
            '${entry['at']}  ${entry['message']}',
          ),
        ),
    ],
  );
}

enum _JobAction {
  print('printJobs', '打印选中'),
  resume('continueJobs', '继续剩余'),
  confirm('confirmPrinted', '确认已打印'),
  reset('markUnprinted', '标记未打印');

  const _JobAction(this.method, this.label);

  final String method;
  final String label;

  bool supports(Json job) {
    final status = job['status'];
    return switch (this) {
      _JobAction.print => status == 'QUEUED',
      _JobAction.resume => _canResume(job),
      _JobAction.confirm =>
        status == 'FAILED' ||
            status == 'UNKNOWN' ||
            (status == 'QUEUED' &&
                job['totalSheets'] is int &&
                job['totalSheets'] > 0),
      _JobAction.reset => status == 'FAILED' || status == 'PRINTED',
    };
  }

  static bool _canResume(Json job) {
    final completed = (job['completedSheets'] as num?)?.toInt() ?? 0;
    final total = (job['totalSheets'] as num?)?.toInt() ?? 0;
    return job['status'] == 'FAILED' &&
        job['paperCountRequired'] != true &&
        completed > 0 &&
        (total <= 0 || completed < total);
  }
}

class StatusBadge extends StatelessWidget {
  const StatusBadge({super.key, required this.status});
  final String status;

  @override
  Widget build(BuildContext context) {
    final (label, color, background) = switch (status) {
      'QUEUED' => ('待打印', WorkstationStyle.muted, WorkstationStyle.bg),
      _generatingFilter => (
        'AI 创意生成中',
        WorkstationStyle.accent,
        WorkstationStyle.accentSoft,
      ),
      'CLAIMED' => (
        '已领取',
        WorkstationStyle.accent,
        WorkstationStyle.accentSoft,
      ),
      'PRINTING' => (
        '打印中',
        WorkstationStyle.accent,
        WorkstationStyle.accentSoft,
      ),
      'PREPARING' => (
        '准备打印', WorkstationStyle.accent, WorkstationStyle.accentSoft,
      ),
      'CANCELLING' => (
        '正在取消', WorkstationStyle.warn, WorkstationStyle.warnSoft,
      ),
      'REPORTING' => (
        '正在回写', WorkstationStyle.accent, WorkstationStyle.accentSoft,
      ),
      'CANCELLED' => ('已取消', WorkstationStyle.muted, WorkstationStyle.bg),
      'PRINTED' => ('已打印', WorkstationStyle.ok, WorkstationStyle.okSoft),
      'FAILED' => ('需处理', WorkstationStyle.warn, WorkstationStyle.warnSoft),
      'PAPER_OUT' => ('缺纸中断', WorkstationStyle.warn, WorkstationStyle.warnSoft),
      'UNKNOWN' || 'RESULT_UNCONFIRMED' || 'RECOVERY_REQUIRED' => (
        '待核对',
        WorkstationStyle.warn,
        WorkstationStyle.warnSoft,
      ),
      _ => (status, WorkstationStyle.muted, WorkstationStyle.bg),
    };
    return StatusTag(label: label, color: color, soft: background);
  }
}
