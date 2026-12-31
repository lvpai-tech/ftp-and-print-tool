import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../diagnostics/print_trace.dart';
import '../../workstation_result_error.dart';
import '../pickup_cards/layout.dart';
import 'print_api.dart';
import 'print_devices.dart';
import 'print_store.dart';

part 'print_operations.dart';
part 'print_execution.dart';

typedef SheetProgressSender = Future<bool> Function(
  String origin,
  String token,
  String jobId,
  int attempt,
  int count,
);

class NativePrintRuntime {
  SheetProgressSender? sendProgress;
  NativePrintRuntime({
    required this.configFile,
    required String base,
    required this.devices,
    required this.onSnapshot,
    required this.onZipProgress,
    this.trace,
    this.readOnly = false,
  }) : runtime = Directory(p.join(configFile.parent.path, '.runtime')) {
    api = NativePrintApi(base.replaceFirst(RegExp(r'/+$'), ''), _personnelFor);
    lock = NativePrintLock(runtime);
  }

  final PrintTrace? trace;
  final File configFile;
  final Directory runtime;
  final NativePrintDevices devices;
  final void Function(PrintJson) onSnapshot;
  final void Function(int completed, int total, bool saving) onZipProgress;
  final bool readOnly;
  late final NativePrintApi api;
  late final NativePrintLock lock;
  final _tokens = <String, String>{};
  PrintJson? _personnel;
  PrintJson _raw = {};
  PrintJson _config = {};
  List<PrintJson> _profiles = [];
  PrintJson? _profile;
  NativePrintStore? _store;
  bool _locked = false,
      _draining = false,
      _closed = false,
      _autoPaused = false,
      _mutating = false,
      _manual = false;
  bool _visible = false, _listing = false, _hasListResult = false;
  int _queryVersion = 0, _dispatchVersion = 0;
  Timer? _listTimer, _monitorTimer, _singleTimer;
  bool _jobPush = false;
  bool _singleFailed = false;

  // 普通派单已在运行时，由原调度器优先领单张。没有执行机时才补查。
  bool get _needsSingleCheck =>
      !_auto && _singlePrinter == null && !_singleFailed &&
      !readOnly && _configured && !_locked && !_closed && !_draining &&
      _config['legacyExternalCommands'] != true &&
      _config['printerStatusAvailable'] == true;

  void _checkSingles() {
    if (!_needsSingleCheck) return;
    for (final printer in _eligibleAutoPrinters) {
      _wakePrinter(printer);
    }
  }
  final _autoTimers = <String, Timer>{};
  final _autoWorkers = <String>{};
  // 本工作台连续单张的执行机。退出自动接普通单后仍可只领单张。
  String? _singlePrinter;
  bool _canDispatch(String name) =>
      _autoPrinters.contains(name) || _singlePrinter == name;
  final _pendingWake = <String>{};
  // 所有唤醒来源共用同一条领单队列，打印和结果回写不占用它。
  Future<void> _claimGate = Future<void>.value();

  /// 通道切换后立即补查，所有实际领取仍经过原有派单互斥。
  void setJobPush(bool enabled) {
    if (_jobPush == enabled) return;
    _jobPush = enabled;
    if (_auto || _singlePrinter != null) jobsChanged();
  }

  void jobsChanged() {
    if (_closed || _locked || _draining || !_configured || readOnly) return;
    if (!_auto && _singlePrinter == null) {
      if (_visible && !_listing) _refreshLater();
      _checkSingles();
      return;
    }
    for (final printer in {?_singlePrinter, ..._autoPrinters}) {
      _wakePrinter(printer);
    }
  }

  Future<void>? _reconciling;
  final _reads = <Future<dynamic>>{};
  final _reservedPrinters = <String>{};
  bool _pickupBusy = false;
  final _autoRecovering = <String>{};
  final _autoPrinters = <String>{};
  // 每次重新暂停、切换档案或改配置都换一批标识，旧页面不能恢复新的暂停。
  final _pauseIds = <String, String>{};
  final _randomPause = Random.secure();

  String _pauseId(String name) => _pauseIds.putIfAbsent(name, () =>
      List.generate(16, (_) => _randomPause.nextInt(256).toRadixString(16).padLeft(2, '0')).join());

  String _queueId(String scenic, String name) => sha256
      .convert(utf8.encode('$scenic\u0000${_profile!['id']}\u0000$name'))
      .toString().substring(0, 32);

  bool get _auto => _autoPrinters.isNotEmpty;
  final _pausedJobs = <String, String>{};
  final _printing = <String, PrintJson>{};
  final _runs = <String, _PrintRun>{};
  bool get _backgroundPrinting => _runs.values.any((run) => run.background);
  final _printerErrors = <String, ({String message, bool device})>{};
  final _printerStates = <String, PrintJson>{};
  final _quickChecks = <String, Timer>{};
  final _probing = <String, Future<PrintJson>>{};
  _TrialPrintImage? _trialImage;
  Timer? _trialImageExpiry;
  final _logs = <PrintJson>[];
  final _history = <PrintJson>[];
  List? _pointsCache;
  PrintJson _query = {
    'printStatus': 'UNPRINTED',
    'pageNum': 1,
    'pageSize': 20,
    'issuePage': 1,
    'createdFrom': '',
    'createdTo': '',
  };
  PrintJson _page = {'list': [], 'total': 0, 'pageNum': 1, 'pageSize': 20};
  PrintJson? _issues;
  String _listError = '',
      _issuesError = '',
      _recoveryError = '',
      _lastError = '';

  static final _profileId = RegExp(r'^[a-f0-9-]{36}$');
  static final _deviceToken = RegExp(r'^[a-f0-9]{64}$');
  static const _mutations = {
    'installPrintAuthorization',
    'saveConfig',
    'switchTrialPrinter',
    'activateScenicProfile',
    'browseScenicProfile',
    'deleteScenicProfile',
    'transferJobs',
    'printJobs',
    'startSelectedPrintJob',
    'continueJobs',
    'recoverPrintJob',
    'savePrintProgress',
    'resumePrintJob',
    'confirmInterrupted',
    'retryWaitingMark',
    'trialPrintItem',
    'markUnprinted',
    'confirmPrinted',
    'queryJobs',
    'refreshJobs',
    'downloadJobZip',
    ...pickupCommands,
    'correctPhotoBatch',
    'savePhotoBatchSplit',
    'movePhotoBatchPhoto',
    'regroupPhotoBatches',
    'removePhotoBatch',
    'removeBatchPhoto',
    'autoPrint',
  };
  static const _kinds = {'COVER', 'SIZE_6', 'ORIGINAL', 'CREATIVE'};
  static const viewCommands = {
    'getPointBinding',
    'browseScenicProfile',
    ...queryCommands,
    'previewJob',
    'previewJobImage',
  };
  static const queryCommands = {'queryJobs', 'refreshJobs'};
  static const pickupCommands = {'printPickupCardPdf', 'registerPickupCardPaper'};

  bool get _configured => _profile != null;

  bool _reporting = false;

  /// 只供同源监控提交使用，密钥不得进入界面快照、日志及诊断包。
  PrintJson? monitorReport(String scenic, String origin) {
    final token = _tokens[_profile?['id']];
    if (_closed ||
        _locked ||
        token == null ||
        _personnel?['scenicId'] != scenic ||
        Uri.parse(api.base).origin != origin ||
        !(_profile!['scenicIds'] as List).contains(scenic)) {
      return null;
    }
    if (!_reporting) {
      _reporting = true;
      _scheduleMonitor();
    }
    return {
      'token': token,
      'state': {
        'autoPrint': _auto,
        'printers': _devices.map((device) {
          final name = device['printer'] as String;
          final job = _printing[name];
          final issue = job?['paperIssue'];
          final reading = _printerStates[name];
          final checked = reading?['checkedAt'] as int?;
          final fresh =
              checked != null &&
              DateTime.now().millisecondsSinceEpoch - checked < 45000;
          return {
            // 配置以系统队列名为键。保留可关联的摘要，隐藏共享主机和路径。
            'id': _queueId(scenic, name),
            'name':
                name
                    .split(RegExp(r'[\\/]'))
                    .where((s) => s.trim().isNotEmpty)
                    .lastOrNull ??
                '照片打印机',
            'participating': _autoPrinters.contains(name),
            'eligible': device['autoPrint'] == true,
            if (device['autoPrint'] == true && !_autoPrinters.contains(name) && !_draining && !readOnly)
              'pauseId': _pauseId(name),
            'status': issue != null
                ? 'fault'
                : fresh
                ? reading!['status']
                : 'unavailable',
            'reason': issue ?? (fresh ? reading!['reasonCode'] : null),
            'printing': job != null,
            'completed': job?['completedSheets'],
            'total': job?['totalSheets'],
            'queued': fresh && job == null ? reading!['queued'] : null,
          };
        }).toList(),
      },
    };
  }

  bool get _pollingForJobs =>
      (_autoWorkers.isNotEmpty || _reconciling != null) &&
      _printing.isEmpty &&
      !_manual;
  bool get _busy =>
      _manual ||
      _printing.isNotEmpty ||
      _autoWorkers.isNotEmpty ||
      _reconciling != null;
  String get _token =>
      _tokens[_profile?['id']] ?? (throw StateError('请先连接已分配的取片点'));
  String get _printer => _config['printer'] as String? ?? '';
  List<PrintJson>? get _photoPrinters =>
      (_config['photoPrinters'] as List?)?.cast<PrintJson>();
  int _ms(String key) => _config[key] as int;
  Future<dynamic> _json(
    String route, {
    String? token,
    bool post = false,
    Object? body,
    int seconds = 30,
  }) => api.json(
    token ?? _token,
    '/print-agents$route',
    method: post ? 'POST' : 'GET',
    body: body,
    timeout: Duration(seconds: seconds),
  );

  List<PrintJson> _allowed(List<PrintJson> profiles) => [
    for (final profile in profiles)
      if (_tokens.containsKey(profile['id']) &&
          (_personnel == null ||
              (profile['scenicIds'] as List).contains(_personnel!['scenicId'])))
        profile,
  ];

  String? _personnelFor(String route, String token) {
    final personnel = _personnel;
    if (personnel == null ||
        RegExp(
          r'^/print-agents/(?:crash-reports$|jobs/[^/]+/(?:progress$|result$|recover$|files/))',
        ).hasMatch(route)) {
      return null;
    }
    if (_locked || _closed) throw StateError('工作台人员会话已锁定');
    final profile = _profiles
        .where((profile) => _tokens[profile['id']] == token)
        .firstOrNull;
    if (profile != null &&
        !(profile['scenicIds'] as List).contains(personnel['scenicId'])) {
      throw StateError('打印档案不属于当前工作景区');
    }
    return personnel['token'] as String;
  }

  Future<void> start(
    Map<String, String> credentials,
    PrintJson? personnel,
  ) async {
    if (personnel != null) {
      printId(personnel['scenicId']);
      if (personnel['token'] is! String ||
          (personnel['token'] as String).isEmpty) {
        throw StateError('工作台人员会话无效');
      }
    }
    _personnel = personnel;
    _tokens.addEntries(
      credentials.entries.where(
        (entry) =>
            _profileId.hasMatch(entry.key) &&
            _deviceToken.hasMatch(entry.value),
      ),
    );
    if (!readOnly) await lock.acquire();
    try {
      final raw = await configFile.exists()
          ? printObject(
              jsonDecode(await configFile.readAsString()),
              '打印配置必须是 JSON 对象',
            )
          : <String, dynamic>{};
      await _apply(raw);
      if (!readOnly) _log('Dart 打印内核已启动');
      _schedule();
      _refreshLater();
    } catch (_) {
      if (!readOnly) await lock.release();
      rethrow;
    }
  }

  Future<void> close() async {
    if (!readOnly && (_busy || _mutating || _pickupBusy)) {
      throw StateError('打印处理中，请等待完成后退出');
    }
    _closed = true;
    _stop();
    await Future.wait(
      _reads.toList(),
      eagerError: false,
    ).catchError((Object _) => <dynamic>[]);
    if (!readOnly) await lock.release();
  }

  void _stop() {
    for (final timer in _autoTimers.values) {
      timer.cancel();
    }
    _autoTimers.clear();
    _pendingWake.clear();
    _clearTrialImage();
    _autoPrinters.clear();
    _singlePrinter = null;
    _pauseIds.clear();
    _autoPaused = false;
    _pausedJobs.clear();
    _visible = false;
    _dispatchVersion++;
    _queryVersion++;
    _singleTimer?.cancel();
    _listTimer?.cancel();
    _monitorTimer?.cancel();
    _cancelQuickChecks();
  }

  void _emit() {
    if (!_closed) onSnapshot(snapshot());
  }

  void _log(String message, [String level = 'info']) {
    _logs.add({
      'at': DateTime.now().toUtc().toIso8601String(),
      'level': level,
      'message': message,
    });
    if (_logs.length > 200) _logs.removeAt(0);
  }

  PrintJson snapshot() {
    final profile = _profile;
    final active = _printing.values.where(_matchesDates).toList();
    return {
      'configured': profile != null,
      'config': profile == null
          ? {}
          : {
              ..._config,
              ...profile,
              'activeScenicProfileId': profile['id'],
              'scenicProfiles': _allowed(_profiles),
            },
      'state': {
        'printBusy': _busy,
        'pollingForJobs': _pollingForJobs,
        'manualPrintBusy': _manual,
        'backgroundPrintBusy': _backgroundPrinting,
        'autoPrint': _auto,
        'autoPrintPaused': _autoPaused,
        'autoPrinters': _autoPrinters.toList(),
        if (_singlePrinter != null && !_autoPrinters.contains(_singlePrinter))
          'singleOnlyPrinter': _singlePrinter,
        'printerJobs': {..._printing},
        'listBusy': _listing,
        'quietListing': _listing && _hasListResult,
        'listError': _listError,
        'lastError': _lastError,
        'jobQuery': {..._query},
        'jobPage': _page,
        'printIssues': _issues,
        'printIssuesError': _issuesError,
        'activePrintJobs': active,
        'activePrintJob': active.firstOrNull,
        'occupiedPrinters': {..._printing.keys, ..._reservedPrinters}.toList(),
        'printerErrors': _printerErrors.map(
          (key, error) => MapEntry(key, error.message),
        ),
        'unreadyPrinters': [
          for (final entry in _printerErrors.entries)
            if (entry.value.device) entry.key,
        ],
        'printerStates': [
          for (final device in _devices)
            <String, dynamic>{
              ...?_printerStates[device['printer']],
              'printer': device['printer'],
              'location': device['location'],
              'autoPrint': device['autoPrint'],
              if (!_printerStates.containsKey(device['printer'])) ...{
                'status': 'unavailable',
                'reason': '尚未检测',
              },
              if (_printing[device['printer']]?['paperIssue']
                  case final String issue) ...{
                'status': 'fault',
                'reasonCode': issue,
                'reason': NativePrintDevices.faults[issue],
              },
            },
        ],
        'recoveryJobs': [
          for (final record in _store?.records.values ?? const <PrintJson>[])
            if (!_printing.values.any((job) => job['id'] == record['id']))
              _recoveryRow(record),
        ],
        'recoveryError': _store?.error ?? _recoveryError,
        'phase': _busy ? 'printing' : 'idle',
      },
      'logs': _logs.toList(),
      'history': _history.toList(),
    };
  }

  /// 只恢复当前暂停的指定队列。异步探测期间本机操作、切换景区和断线优先。
  Future<String> resumeQueue(String scenic, String id, String pauseId,
      bool Function() current) async {
    final name = _pauseIds.keys.where((key) => _pauseIds[key] == pauseId).firstOrNull;
    bool valid() => name != null && current() && !readOnly && !_closed && !_locked &&
        !_draining && !_mutating && !_manual && _configured &&
        _personnel?['scenicId'] == scenic && _pauseIds[name] == pauseId &&
        _eligibleAutoPrinters.contains(name) && _queueId(scenic, name) == id &&
        !_autoPrinters.contains(name) && !_printing.containsKey(name) &&
        !_reservedPrinters.contains(name) && !_autoWorkers.contains(name);
    if (name == null || !valid()) return 'STALE';
    final reading = await _probe(name, manual: true);
    if (!valid()) return 'STALE';
    if (reading['status'] != 'ready' || reading['reasonCode'] != null ||
        (reading['queued'] as int? ?? 0) > 0) {
      return switch (reading['reasonCode']) {
        'PaperOut' => 'PAPER_OUT',
        'PaperJam' => 'PAPER_JAM',
        'Offline' => 'OFFLINE',
        _ => 'NOT_READY',
      };
    }
    // EpsonNet can report an empty, ready Windows queue while the printer
    // is still waiting for the operator to acknowledge a paper-out fault.
    if (_isL8050(reading)) {
      final result = await devices.epsonResumeStatus(name);
      if (!valid()) return 'STALE';
      if (result == 'PRINTING') return 'NOT_READY';
      if (result != 'READY') return result;
    }
    _setAuto(true, name, true);
    return _autoPrinters.contains(name) ? 'SUCCESS' : 'FAILED';
  }

  Future<dynamic> call(String method, List<dynamic> args) async {
    if (_closed) throw StateError('打印内核正在退出');
    if (readOnly &&
        method != 'lockPersonnel' &&
        !viewCommands.contains(method)) {
      throw StateError('当前只能查看工单。打印服务连接后可执行此操作。');
    }
    final stopping = method == 'autoPrint' && args.firstOrNull == false;
    final backgroundControl =
        _backgroundPrinting && queryCommands.contains(method) ||
        method == 'autoPrint' && _busy && (!_mutating || _manual);
    // 切换标签只更新列表，_refresh 用查询版本丢弃过期响应。
    final browsing = method == 'queryJobs' && _busy && (!_mutating || _manual);
    final mutation =
        _mutations.contains(method) && !stopping && !backgroundControl;
    if (_draining &&
        (mutation ||
            method == 'markWaitingJob' ||
            method == 'autoPrint' && !stopping)) {
      throw StateError('工作台正在退出，已停止接受新任务');
    }
    final recovery =
        const {'recoverPrintJob', 'savePrintProgress', 'resumePrintJob'}.contains(method) && !_manual && _reconciling == null;
    final pickup = pickupCommands.contains(method);
    final exclusive = mutation && !browsing && !pickup;
    if (exclusive && (_mutating || _pickupBusy || (_busy && !recovery))) {
      throw StateError('任务处理中，请等待完成');
    }
    if (_locked &&
        !stopping &&
        !const {
          'snapshot',
          'resumePersonnel',
          'lockPersonnel',
          'pauseForExit',
          'resumeAfterExitPause',
        }.contains(method)) {
      throw StateError('工作台人员会话已锁定');
    }
    // 取片卡只占用目标队列，不用 _mutating 暂停其他设备自动领单。
    final printer = pickup ? args.first as String : null;
    if (printer != null) {
      if (_mutating || _manual || _pickupBusy) throw StateError('任务处理中，请等待完成');
      if (_printing.containsKey(printer) ||
          _autoWorkers.contains(printer) ||
          !_reservedPrinters.add(printer)) {
        throw StateError('打印机「$printer」正在使用，请稍后重试或选择其他打印机');
      }
      _pickupBusy = true;
    }
    if (exclusive) _mutating = true;
    final future = _call(method, args);
    _reads.add(future);
    try {
      return await future;
    } finally {
      _reads.remove(future);
      if (printer != null) {
        _reservedPrinters.remove(printer);
        _pickupBusy = false;
        _emit();
      }
      if (exclusive) _mutating = false;
    }
  }

  Future<dynamic> _call(String method, List<dynamic> args) async {
    final first = args.firstOrNull;
    switch (method) {
      case 'snapshot':
        return snapshot();
      case 'lockPersonnel':
        _locked = true;
        _stop();
        _emit();
        return {'locked': true};
      case 'resumePersonnel':
        _locked = false;
        _schedule();
        _refreshLater();
        return snapshot();
      case 'pauseForExit':
        _draining = true;
        _stop();
        _emit();
        return snapshot();
      case 'resumeAfterExitPause':
        _draining = false;
        if (!_locked) {
          _schedule();
          _refreshLater();
        }
        return snapshot();
      case 'listPrinters':
        return devices.list(
          first == true,
          pickupUsb: args.elementAtOrNull(1) == true,
        );
      case 'listPrinterDrivers':
        return devices.listDrivers();
      case 'checkPickupCardPaper':
        final paper = args.length == 1
            ? PickupPaper.legacy
            : PickupPaper.checked(
                args.elementAtOrNull(1),
                args.elementAtOrNull(2),
              );
        return devices.checkPickupCardPaper(first as String, paper);
      case 'registerPickupCardPaper':
        if (_personnel == null) throw StateError('请先登录工作台');
        final paper = PickupPaper.checked(
          args.elementAtOrNull(1),
          args.elementAtOrNull(2),
        );
        return devices.registerPickupCardPaper(first as String, paper);
      case 'printerPreferences':
        return devices.preferences(first as String);
      case 'photoPrinterResolution':
        final high = args.elementAtOrNull(1);
        if (first is! String || high is! bool) {
          throw StateError('照片打印分辨率查询参数无效');
        }
        return devices.photoResolution(first, high);
      case 'openPrinterSettings':
        if (!Platform.isMacOS) throw StateError('当前平台不支持打开 macOS 打印机设置');
        await openMacPrinterSettings();
        return null;
      case 'cupsJobStatus':
        if (_personnel == null) throw StateError('请先登录工作台');
        if (!Platform.isMacOS) throw StateError('当前平台不支持 CUPS');
        return devices.cupsJobStatus(first as String, args[1] as int);
      case 'printPickupCardPdf':
        if (_personnel == null) throw StateError('请先登录工作台');
        final paper = args.length == 2
            ? PickupPaper.legacy
            : PickupPaper.checked(
                args.elementAtOrNull(2),
                args.elementAtOrNull(3),
              );
        return devices.pickup(first as String, args[1] as String, paper);
      case 'installPrintAuthorization':
        return _install(printObject(first, '打印设备凭据无效'));
    }
    if (!_configured) throw StateError('当前工作景区尚未开通打印');
    switch (method) {
      case 'getPointBinding':
        final profile = _allowed(_profiles)
            .where((row) => row['id'] == first)
            .firstOrNull;
        if (profile == null) throw StateError('打印档案不属于当前景区');
        return _json('/binding', token: _tokens[first]!);
      case 'saveConfig':
        return _saveSettings(printObject(first, '打印配置无效'));
      case 'activateScenicProfile':
        return _activate(printObject(first, '景区档案无效'));
      case 'browseScenicProfile' when readOnly:
        return _activate(printObject(first, '景区档案无效'));
      case 'deleteScenicProfile':
        return _delete(printObject(first, '景区档案无效'));
      case 'transferJobs':
        final transfer = printObject(first, '更换取片点的参数无效');
        final count = await _json(
          '/jobs/transfer',
          post: true,
          body: transfer,
          token: _token,
        );
        if (count != (transfer['ids'] as List).length) {
          throw StateError('更换取片点的结果不完整，请刷新核对');
        }
        await _refresh(quiet: true);
        return snapshot();
      case 'queryJobs':
        await _queryJobs(printObject(first, '打印筛选条件无效'));
        return snapshot();
      case 'refreshJobs':
        await _refresh();
        return snapshot();
      case 'regenerateImage':
        final receiptId = printId(first);
        final taskId = printId(args.elementAtOrNull(1));
        final version = args.elementAtOrNull(2);
        if (version is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(version)) {
          throw StateError('重试版本无效，请刷新生成进度');
        }
        await _json(
          '/generating/$receiptId/images/$taskId/regenerate?retryVersion=$version',
          post: true,
        );
        await _refresh();
        return snapshot();
      case 'autoPrint':
        if (first is! bool ||
            args.length > 2 ||
            (args.length == 2 && args[1] is! String)) {
          throw StateError('自动打印参数无效');
        }
        _setAuto(first, args.elementAtOrNull(1) as String?);
        return snapshot();
      case 'setPrinterStatusVisible':
        _visible = first == true;
        _scheduleMonitor();
        return null;
      case 'printerStatus':
        return devices.probe(_config, first as String, capabilities: true);
      case 'photoPrinterCapabilities':
        return devices.photoCapabilities(first as String);
      case 'windowsPhotoSettings':
        final high = args.elementAtOrNull(1);
        if (first is! String || high is! bool) {
          throw StateError('Windows 照片参数查询无效');
        }
        return devices.windowsPhotoSettings(
          first,
          high,
          _windowsPhotoOptions(args.elementAtOrNull(2)),
        );
      case 'listReadyTrialPrinters':
        return _listReadyTrialPrinters(first as String);
      case 'switchTrialPrinter':
        return _switchTrialPrinter(first as String, args[1] as String);
      case 'refreshPrinterStatus':
        return _probe(first as String, manual: true);
      case 'readSystemPrintQueue':
        return _readSystemPrintQueue(first as String, args.elementAtOrNull(1));
      case 'printerDiagnosticEvents':
        final printer = first as String;
        if (args.elementAtOrNull(1) != _profile?['id'] ||
            !_devices.any((d) => d['printer'] == printer)) {
          throw StateError('打印档案或设备已变更');
        }
        return _diagnosticEvents({printer});
      case 'readPrinterDiagnostics':
        return _diagnostics();
      case 'prepareTrialPrintItem':
        _prepareTrialImage(first as String?);
        return null;
      case 'trialPrintItem':
        return _trial(printObject(first, '试打印条目无效'), args.elementAtOrNull(1));
      case 'previewJob':
        return _preview(
          printId(first),
          reprint: args.elementAtOrNull(1) == true,
        );
      case 'previewJobImage':
        return _previewImage(first as String);
      case 'downloadJobZip':
        return _zip(printId(first), args[1] as String);
      case 'printJobs':
      case 'continueJobs':
        return _printJobs(
          first as List,
          method == 'continueJobs',
          args.elementAtOrNull(1),
        );
      case 'startSelectedPrintJob':
        return _startSelectedPrintJob(first as List, args.elementAtOrNull(1));
      case 'pausePrintJob':
        _pausePrintJob(printId(first), args[1] as int);
        return snapshot();
      case 'savePrintProgress':
        await _savePrintProgress(
          printId(first), args[1] as List, args[2] as String?, args[3] as String,
        );
        return snapshot();
      case 'resumePrintJob':
        await _resumePrintJob(printId(first), args[1] as String);
        return snapshot();
      case 'cancelPrintJob':
        _cancelSelectedPrintJob(printId(first));
        return snapshot();
      case 'markWaitingJob':
        await _markWaitingJob(printId(first), args[1] as int, args[2] as bool);
        return snapshot();
      case 'retryWaitingMark':
        await _retryWaitingMark(
          printId(first),
          args[1] as int,
          args[2] as bool,
        );
        return snapshot();
      case 'confirmInterrupted':
        await _confirmInterrupted(first as Map);
        return snapshot();
      case 'recoverPrintJob':
        await _recover(
          printId(first),
          args[1] as List,
          args.elementAtOrNull(2) as String?,
          args.elementAtOrNull(3) as Map?,
        );
        return snapshot();
      case 'recoveryDetails':
        return _recoveryDetails(printId(first));
      case 'markUnprinted':
      case 'confirmPrinted':
        await _mark(
          first as List,
          method == 'confirmPrinted',
          args.length > 1 ? args[1] as Map : null,
          args.length > 2 ? args[2] as Map? : null,
          args.length > 3 ? args[3] as Map : null,
        );
        return snapshot();
      case 'sendCrashReport':
        return _json('/crash-reports', post: true, body: first, seconds: 10);
      default:
        return _batch(method, args);
    }
  }

  Future<void> _apply(PrintJson raw) async {
    final profiles = [
      for (final value in raw['scenicProfiles'] as List? ?? [])
        _profileData(printObject(value, '景区档案无效')),
    ];
    final allowed = _allowed(profiles);
    final next =
        allowed
            .where((profile) => profile['id'] == raw['activeScenicProfileId'])
            .firstOrNull ??
        allowed.firstOrNull;
    final config = _settings(raw);
    final switched = next?['id'] != _profile?['id'];
    NativePrintStore? store = _store;
    if (switched && next != null) {
      final configuredRuntime = raw['lockDir'] as String?;
      store = NativePrintStore(
        configuredRuntime == null || configuredRuntime.isEmpty
            ? runtime
            : Directory(
                p.isAbsolute(configuredRuntime)
                    ? configuredRuntime
                    : p.join(_legacyRuntimeDirectory, configuredRuntime),
              ),
        api.base,
        next['id'] as String,
      );
      if (!readOnly) await store.load();
    }
    _clearTrialImage();
    _queryVersion++;
    _raw = raw;
    _profiles = profiles;
    _pauseIds.clear();
    _profile = next;
    _config = config;
    // 空闲时仍可保存打印设置，停用或删除的队列不能被旧计时器重新唤醒。
    _autoPrinters.difference(_eligibleAutoPrinters).forEach(_stopAutoPrinter);
    if (_singlePrinter case final name? when switched || !_eligibleAutoPrinters.contains(name)) {
      _stopAutoPrinter(name);
    }
    _store = next == null ? null : store;
    _listing = false;
    if (switched) {
      _singleFailed = false;
      _pausedJobs.clear();
      _autoPaused = false;
      _pointsCache = null;
      _query = {
        ..._query,
        'pageNum': 1,
        'issuePage': 1,
        'printPointId': '',
        'search': '',
      };
      _clearPage();
      _lastError = _recoveryError = '';
    }
    _cancelQuickChecks();
    _printerStates.clear();
    _printerErrors.clear();
    _emit();
  }

  // Interpret relative paths from the old bridge as they were before upgrade.
  String get _legacyRuntimeDirectory =>
      Platform.environment['LVPAI_PRINT_RUNTIME'] ??
      p.normalize(
        p.join(
          p.dirname(Platform.resolvedExecutable),
          Platform.isMacOS ? '../Resources/print-runtime' : 'print-runtime',
        ),
      );

  PrintJson _profileData(PrintJson raw) {
    final id = raw['id'];
    final ids = raw['scenicIds'];
    if (id is! String ||
        id.isEmpty ||
        ids is! List ||
        ids.any((id) => id == null || '$id'.trim().isEmpty)) {
      throw StateError('景区打印档案不完整');
    }
    return {
      'id': id,
      'scenicIds': ids.map((id) => '$id'.trim()).toList(),
      'scenicName': raw['scenicName'] ?? '',
      'scenicCode': raw['scenicCode'] ?? '',
    };
  }

  int _dpi(Object? value) {
    if (value is! int || value < 72 || value > 1200) {
      throw StateError('打印分辨率须为 72–1200 DPI 的整数');
    }
    return value;
  }

  Map<String, String>? _windowsPhotoOptions(Object? value) {
    if (value == null) return null;
    final options = printObject(value, 'Windows 照片参数无效');
    if (options.entries.any(
      (entry) =>
          !const {'media', 'quality', 'resolution'}.contains(entry.key) ||
          entry.value is! String ||
          (entry.value as String).isEmpty ||
          (entry.value as String).length > 128 ||
          (entry.value as String).contains('\u0000'),
    )) {
      throw StateError('Windows 照片参数无效');
    }
    return Map<String, String>.from(options);
  }

  Map<String, String>? _macPhotoOptions(Object? value) {
    if (value == null) return null;
    final options = printObject(value, 'Mac 照片参数无效');
    final labels = {
      'media': RegExp(r'^(0|13)$'),
      'quality': RegExp(r'^[45]$'),
      'bidirectional': RegExp(r'^[01]$'),
      'resolution': RegExp(r'^[1-9][0-9]{0,4} x [1-9][0-9]{0,4}$'),
    };
    if (options.entries.any(
      (entry) =>
          entry.value is! String ||
          labels[entry.key]?.hasMatch(entry.value as String) != true,
    )) {
      throw StateError('Mac 照片参数无效');
    }
    return Map<String, String>.from(options);
  }

  PrintJson _settings(PrintJson raw) {
    final skip =
        raw['skipPrint'] ??
        RegExp(
          r'^(1|true|yes)$',
          caseSensitive: false,
        ).hasMatch(Platform.environment['PRINT_DESKTOP_SKIP_PRINT'] ?? '');
    if (skip != false) {
      throw StateError('当前配置启用了跳过出纸，请使用对应的测试环境');
    }
    final legacy = raw['printers'];
    final names = <String>{
      if (legacy is Map)
        ...legacy.values
            .whereType<String>()
            .map((value) => value.trim())
            .where((v) => v.isNotEmpty),
      if (raw['allowDefaultPrinter'] == true && raw['defaultPrinter'] is String)
        (raw['defaultPrinter'] as String).trim(),
    };
    var printer =
        (raw['printer'] as String?)?.trim() ??
        (names.length == 1 ? names.first : '');
    final list = raw['photoPrinters'];
    final settings = <PrintJson>[];
    final seen = <String>{};
    if (raw.containsKey('photoPrinters')) {
      if (list is! List) throw StateError('照片打印机配置必须是列表');
      for (final value in list) {
        final row = printObject(value, '照片打印机配置无效');
        final name = (row['printer'] as String?)?.trim() ?? '';
        final location = (row['location'] as String?)?.trim() ?? '';
        if (name.isEmpty ||
            !seen.add(name.toLowerCase()) ||
            location.length > 40 ||
            row['highPrintQuality'] is! bool ||
            (row['epsonPhotoPreset'] ?? false) is! bool ||
            row['autoPrint'] is! bool) {
          throw StateError('照片打印机设置无效');
        }
        settings.add({
          'printer': name,
          'location': location,
          if (!Platform.isMacOS)
            'printDpi': _dpi(
              row['printDpi'] ?? (Platform.isWindows ? 300 : null),
            ),
          'highPrintQuality': row['highPrintQuality'],
          if (Platform.isMacOS || row.containsKey('epsonPhotoPreset'))
            'epsonPhotoPreset': row['epsonPhotoPreset'] ?? false,
          if (Platform.isMacOS)
            'macPhotoOptions': _macPhotoOptions(row['macPhotoOptions']),
          if (Platform.isWindows && row.containsKey('windowsPhotoOptions'))
            'windowsPhotoOptions': _windowsPhotoOptions(
              row['windowsPhotoOptions'],
            ),
          'autoPrint': row['autoPrint'],
        });
      }
    }
    final primary =
        settings.where((entry) => entry['printer'] == printer).firstOrNull ??
        settings.firstOrNull;
    if (list != null) printer = primary?['printer'] as String? ?? '';
    final (systemPrint, systemStatus) = _systemCommands(raw);
    final quality = raw['highPrintQuality'] ?? false;
    if (quality is! bool) throw StateError('高画质设置无效');
    final epsonPhotoPreset = raw['epsonPhotoPreset'] ?? false;
    if (epsonPhotoPreset is! bool) throw StateError('Epson 相纸预设无效');
    int positive(String key, int defaultValue) {
      final value = raw[key] ?? defaultValue;
      if (value is! int || value < 1) throw StateError('$key 必须是正整数');
      return value;
    }

    // 旧版会把默认的 5 分钟写入配置，升级时一并缩短空闲领单间隔。
    const defaultAutoPrintMs = 5000;
    final autoPrintMs = positive('autoPrintMs', defaultAutoPrintMs);
    return {
      'base': api.base,
      'printer': printer,
      'printerSelectionRequired':
          list == null &&
          printer.isEmpty &&
          (names.length > 1 || raw['printerSelectionRequired'] == true),
      if (list != null) 'photoPrinters': settings,
      if (!Platform.isMacOS)
        'printDpi': primary?['printDpi'] ?? _dpi(raw['printDpi'] ?? 300),
      'highPrintQuality': primary?['highPrintQuality'] ?? quality,
      'epsonPhotoPreset': primary == null
          ? epsonPhotoPreset
          : primary['epsonPhotoPreset'] == true,
      'macPhotoOptions': ?_macPhotoOptions(
        primary == null ? raw['macPhotoOptions'] : primary['macPhotoOptions'],
      ),
      'autoPrintMs': autoPrintMs == 300000 ? defaultAutoPrintMs : autoPrintMs,
      'listRefreshMs': positive('listRefreshMs', 30000),
      'resultRetries': positive('resultRetries', 5),
      'printerWatchMaxMs': positive('printerWatchMaxMs', 600000),
      'printerPollMs': positive('printerPollMs', 2000),
      'printerSheetSettleMs': positive(
        'printerSheetSettleMs',
        min(10000, positive('printerSettleMs', 30000)),
      ),
      'printerStatusAvailable': systemStatus,
      'legacyExternalCommands': !systemPrint || !systemStatus,
    };
  }

  (bool, bool) _systemCommands(PrintJson raw) {
    final command = _savedCommand(raw['command']);
    final status = _savedCommand(raw['statusCommand']);
    final bool systemPrint, systemStatus;
    if (Platform.isWindows) {
      systemPrint =
          command.isEmpty ||
          _matchesCommand(command, const [
            '{winPrint}',
            'print',
            '{printer}',
            '{file}',
            '{documentName}',
            '{copies}',
            '{dpi}',
            '{highQuality}',
          ]) ||
          _legacyWin(command, 'print-image.ps1', const [
            '-File',
            '{file}',
            '-Printer',
            '{printer}',
            '-Copies',
            '{copies}',
            '-Kind',
            '{kind}',
          ]);
      systemStatus =
          _matchesCommand(status, const [
            '{winPrint}',
            'status',
            '{printer}',
          ]) ||
          _legacyWin(status, 'printer-status.ps1', const [
            '-Printer',
            '{printer}',
          ]);
    } else if (Platform.isMacOS) {
      systemPrint =
          command.isEmpty ||
          _matchesCommand(command, const ['{cups}', 'print']) ||
          _matchesCommand(command, const [
            '/bin/bash',
            '{scriptDir}/print-image-mac.sh',
            '-File',
            '{file}',
            '-Printer',
            '{printer}',
            '-Copies',
            '{copies}',
            '-Kind',
            '{kind}',
          ]);
      systemStatus =
          _matchesCommand(status, const ['{cups}', 'status']) ||
          _matchesCommand(status, const [
            '{node}',
            '{scriptDir}/../src/mac-printer.js',
            '{printer}',
            '{jobId}',
          ]);
    } else {
      return (false, false);
    }
    return (systemPrint, systemStatus || (status.isEmpty && systemPrint));
  }

  List<String> _savedCommand(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List ||
        raw.isEmpty ||
        raw.any((part) => part is! String || part.isEmpty)) {
      throw StateError('打印命令无效');
    }
    return raw.cast<String>();
  }

  bool _matchesCommand(List<String> saved, List<String> known) =>
      saved.length == known.length &&
      saved.indexed.every((entry) => entry.$2 == known[entry.$1]);

  bool _legacyWin(List<String> command, String script, List<String> args) {
    if (command.isEmpty ||
        !RegExp(
          r'^powershell(?:\.exe)?$',
          caseSensitive: false,
        ).hasMatch(command.first)) {
      return false;
    }
    return _matchesCommand(command.sublist(1), [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      '{scriptDir}/$script',
      ...args,
    ]);
  }

  Future<void> _persist(PrintJson values) async {
    final normalized = _settings(values);
    final clean = {...values}..remove('token');
    if (normalized['legacyExternalCommands'] != true) {
      clean.remove('command');
      clean.remove('statusCommand');
    }
    clean['scenicProfiles'] = [
      for (final raw in clean['scenicProfiles'] as List? ?? [])
        {...raw as PrintJson}..remove('token'),
    ];
    await configFile.parent.create(recursive: true);
    await savePrintJson(configFile, clean);
    await _apply(clean);
    _schedule();
  }

  Future<PrintJson> _bound(String id, String token, String scenic) async {
    final me = printObject(await _json('/me', token: token), '打印授权响应不完整');
    if (printId(me['scenicId']) != scenic) throw StateError('打印授权景区不一致');
    return {
      'id': id,
      'scenicIds': [scenic],
      'scenicName': me['scenicName'] ?? '',
      'scenicCode': me['scenicCode'] ?? '',
    };
  }

  Future<PrintJson> _install(PrintJson args) async {
    _assertCanSwitch();
    final id = args['id'], token = args['token'];
    final scenic = printId(args['scenicId']);
    if (id is! String ||
        !_profileId.hasMatch(id) ||
        token is! String ||
        !_deviceToken.hasMatch(token)) {
      throw StateError('打印设备凭据无效');
    }
    if (_personnel != null && _personnel!['scenicId'] != scenic) {
      throw StateError('打印授权不属于当前工作景区');
    }
    final entry = await _bound(id, token, scenic);
    _tokens[id] = token;
    await _persist({
      ..._raw,
      'base': api.base,
      'autoPrint': false,
      'activeScenicProfileId': id,
      'scenicProfiles': [..._profiles.where((row) => row['id'] != id), entry],
    });
    _refreshLater();
    return snapshot();
  }

  void _assertCanSwitch() {
    if (_auto || _busy) throw StateError('请暂停自动打印并等待当前任务完成');
  }

  Future<PrintJson> _activate(PrintJson args) async {
    _assertCanSwitch();
    final id = args['id'];
    final profile = _allowed(_profiles)
        .where((row) => row['id'] == id)
        .firstOrNull;
    if (profile == null) throw StateError('景区档案不存在或不属于当前景区');
    final ids = profile['scenicIds'] as List;
    final scenic = (_personnel?['scenicId'] ?? ids.firstOrNull) as String?;
    if (scenic == null) throw StateError('景区档案缺少授权景区');
    final bound = await _bound(id as String, _tokens[id]!, scenic);
    final next = {
      ..._raw,
      'activeScenicProfileId': id,
      'scenicProfiles': [
        for (final item in _profiles) item['id'] == id ? bound : item,
      ],
    };
    if (readOnly) {
      await _apply(next);
      _schedule();
    } else {
      await _persist(next);
    }
    await _refresh(quiet: true);
    return snapshot();
  }

  Future<PrintJson> _delete(PrintJson args) async {
    _assertCanSwitch();
    final id = args['id'];
    if (_profiles.length <= 1 || id == _profile?['id']) {
      throw StateError('无法删除当前或唯一打印档案');
    }
    if (!_allowed(_profiles).any((row) => row['id'] == id)) {
      throw StateError('打印档案不属于当前景区');
    }
    await _persist({
      ..._raw,
      'scenicProfiles': _profiles.where((row) => row['id'] != id).toList(),
    });
    return snapshot();
  }

  Future<PrintJson> _saveSettings(PrintJson patch) async {
    final changes = {
      for (final key in [
        'printer',
        if (!Platform.isMacOS) 'printDpi',
        'highPrintQuality',
        'epsonPhotoPreset',
        'macPhotoOptions',
        'photoPrinters',
      ])
        if (patch.containsKey(key)) key: patch[key],
    };
    final values = {..._raw, ...changes};
    if (changes.containsKey('printer') &&
        changes['printer'] != _printer &&
        !changes.containsKey('macPhotoOptions')) {
      values.remove('macPhotoOptions');
    }
    if (patch['useSystemPrinting'] == true) {
      if (_auto) throw StateError('请先暂停自动打印');
      values.remove('command');
      values.remove('statusCommand');
    }
    final settings = _settings(values);
    if (changes.containsKey('photoPrinters')) {
      final available = {
        ...await devices.list(false),
        ..._devices.map((row) => row['printer']),
      };
      if ((settings['photoPrinters'] as List).any(
        (row) => !available.contains(row['printer']),
      )) {
        throw StateError('所选照片打印机已移除，请刷新并重新选择');
      }
      if (Platform.isWindows) {
        final original = {for (final row in _devices) row['printer']: row};
        for (final row
            in (settings['photoPrinters'] as List).cast<PrintJson>()) {
          final options = row['windowsPhotoOptions'] as Map<String, String>?;
          if (options == null || options.isEmpty) continue;
          final name = row['printer'] as String;
          final old = original[name];
          final previous = old?['windowsPhotoOptions'] as Map<String, String>?;
          if (old?['highPrintQuality'] == row['highPrintQuality'] &&
              previous?.length == options.length &&
              options.entries.every(
                (entry) => previous![entry.key] == entry.value,
              )) {
            continue;
          }
          await devices.windowsPhotoSettings(
            name,
            row['highPrintQuality'] == true,
            options,
            validateOnly: true,
          );
        }
      }
    }
    await _persist(values);
    return snapshot();
  }
}
