import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../auto_upload/cos_upload.dart' show simulatePrinters, localPrintGateway;
import '../diagnostics/print_trace.dart';
import '../workstation_storage.dart';
import 'native/print_devices.dart';
import 'native/print_runtime.dart';
import 'native/print_store.dart';
import 'native/simulated_printers.dart';
import 'native/windows_printing.dart';
import 'print_assignment.dart';

typedef Json = Map<String, dynamic>;
typedef ZipExportProgress = ({int completed, int total, bool saving});

const _occupiedMessage = '本机打印服务正在使用中';

/// 工作台中的 Dart 打印内核及只读工单视图。
class PrintBridge extends ChangeNotifier {
  Future<Set<String>> Function()? grantedPoints;
  PrintTrace? trace;
  NativePrintRuntime? _native;
  SheetProgressSender? _progressSender;

  void setProgressSender(SheetProgressSender? sender) {
    _progressSender = sender;
    _native?.sendProgress = sender;
  }
  bool _jobPush = false;

  void setJobPush(bool enabled) {
    _jobPush = enabled;
    _native?.setJobPush(enabled);
  }

  void jobsChanged() {
    if (canSend && !stopping) _native?.jobsChanged();
  }

  Json? monitorReport(String scenic, String origin) =>
      _native?.monitorReport(scenic, origin);
  NativePrintRuntime? _viewer;
  Future<NativePrintRuntime> Function()? _createViewer;
  Future<void>? _openingViewer;
  Future<void>? _stopping;
  bool stoppedByUser = false;
  bool get stopping => _stopping != null;
  bool get canSend => connected && !stoppedByUser;
  Json snapshot = {};
  String? error;
  String? systemPrinterIssue;
  bool storageUnavailable = false;
  bool occupied = false;
  bool otherWorkstationAvailable = false;
  Future<void>? _starting;
  Future<void>? _checkingPrinters;
  int _openPrinterPreferences = 0;
  bool get printerPreferencesOpen => _openPrinterPreferences > 0;
  bool connected = false;
  bool working = false;
  bool starting = false;
  bool get readOnly => _viewer != null;
  Json _viewSnapshot = {};
  Json get _currentSnapshot => _viewer != null ? _viewSnapshot : snapshot;
  bool get configured => _currentSnapshot['configured'] == true;
  Json get state => Map<String, dynamic>.from(_currentSnapshot['state'] ?? {});
  Json get config =>
      Map<String, dynamic>.from(_currentSnapshot['config'] ?? {});
  List<Json> get jobs => (state['jobPage']?['list'] as List? ?? [])
      .map((e) => Map<String, dynamic>.from(e as Map))
      .toList();
  bool get printing => snapshot['state']?['printBusy'] == true;
  bool get pollingForJobs => snapshot['state']?['pollingForJobs'] == true;
  bool get showPrinting => printing && !pollingForJobs;
  bool get queueBusy => working || showPrinting;
  bool get showProgress => queueBusy && !backgroundPrinting;
  bool get busy => working || printing;
  bool get canSwitchQueueTab =>
      !working || snapshot['state']?['manualPrintBusy'] == true;
  bool get backgroundPrinting =>
      snapshot['state']?['backgroundPrintBusy'] == true;
  bool get canStartAutoPrint =>
      !working ||
      snapshot['state']?['manualPrintBusy'] == true ||
      backgroundPrinting;
  bool get queryBusy =>
      working || showPrinting && !readOnly && !backgroundPrinting;
  bool autoEnabled(String printer) =>
      (state['autoPrinters'] as List?)?.contains(printer) == true;

  Iterable<Json> get printerStates =>
      (state['printerStates'] as List? ?? const []).whereType<Json>();

  Future<void> setPrinterMonitoring(bool visible) async {
    if (!connected || !configured) return;
    try {
      await call('setPrinterStatusVisible', [visible]);
    } on StateError {
      // 下一次连接、授权或页面可见性改变时重新同步。
    }
  }

  Future<Json> refreshPrinterStatus(String printer) async =>
      await call('refreshPrinterStatus', [printer]) as Json;

  Future<void> openPrinterPreferences(String printer) async {
    _openPrinterPreferences++;
    notifyListeners();
    try {
      await call('printerPreferences', [printer]);
    } finally {
      _openPrinterPreferences--;
      notifyListeners();
    }
  }

  ZipExportProgress? _zipProgress;
  ZipExportProgress? get zipProgress => _zipProgress;

  void showError(String message) {
    error = message;
    notifyListeners();
  }

  Future<void> start({
    String? personnelToken,
    Uri? personnelOrigin,
    String? scenicId,
    bool resume = false,
  }) {
    if (connected || stopping || (stoppedByUser && !resume)) {
      return Future.value();
    }
    if (resume) stoppedByUser = false;
    return _starting ??= _start(
      personnelToken: personnelToken,
      personnelOrigin: personnelOrigin,
      scenicId: scenicId,
    ).whenComplete(() => _starting = null);
  }

  Future<void> _start({
    required String? personnelToken,
    required Uri? personnelOrigin,
    required String? scenicId,
  }) async {
    starting = true;
    error = null;
    storageUnavailable = false;
    notifyListeners();
    try {
      occupied = false;
      otherWorkstationAvailable = false;
      final printOrigin = PrintAssignment.origin;
      if (simulatePrinters &&
          (!kDebugMode ||
              !Platform.isWindows ||
              printOrigin.origin != localPrintGateway)) {
        throw StateError('模拟打印只允许在 Windows 调试版连接本机网关');
      }
      if (personnelOrigin != null &&
          personnelOrigin.origin != printOrigin.origin) {
        throw StateError('打印服务须与工作台登录使用同一网关地址');
      }
      if (personnelOrigin != null &&
          (personnelToken == null || scenicId == null)) {
        throw StateError('请先登录并选择工作景区');
      }
      final String configPath;
      try {
        final override = simulatePrinters ? null : Platform.environment['PRINT_AGENT_CONFIG'];
        configPath = override ??
            p.join(
              (await getApplicationSupportDirectory()).path,
              simulatePrinters ? 'simulated-printing' : 'printing',
              'config.json',
            );
        if (Platform.isMacOS) {
          final configDirectory = await File(configPath).parent
              .create(recursive: true);
          await checkWritableDirectory(configDirectory);
        }
      } on FileSystemException {
        if (!Platform.isMacOS) rethrow;
        throw WorkstationStorageError('无法读写打印数据目录，请检查目录权限和可用空间后重试。');
      } on MissingPlatformDirectoryException {
        if (!Platform.isMacOS) rethrow;
        throw WorkstationStorageError('找不到打印数据目录，请恢复当前用户的数据目录后重试。');
      }
      await checkMacWorkstationCredentials();
      final Map<String, String> credentials;
      try {
        credentials = await PrintAssignment.credentials(
          await grantedPoints?.call() ?? <String>{},
        );
      } on PlatformException catch (error) {
        if (!Platform.isMacOS) rethrow;
        throw macWorkstationStorageError(error);
      }
      final base = printOrigin.replace(path: '/api/operation').toString();
      final personnel = personnelToken == null
          ? null
          : <String, dynamic>{'token': personnelToken, 'scenicId': scenicId};
      final devices = simulatePrinters
          ? SimulatedPrinters(File(configPath).parent)
          : NativePrintDevices();
      _createViewer = () async {
        late final NativePrintRuntime viewer;
        viewer = NativePrintRuntime(
          configFile: File(configPath),
          base: base,
          devices: devices,
          readOnly: true,
          onSnapshot: (value) {
            if (identical(_viewer, viewer)) {
              _viewSnapshot = value;
              notifyListeners();
            }
          },
          onZipProgress: (_, _, _) {},
        );
        await viewer.start(credentials, personnel);
        return viewer;
      };
      final native = NativePrintRuntime(
        trace: trace,
        configFile: File(configPath),
        base: base,
        devices: devices,
        onSnapshot: (value) {
          snapshot = value;
          notifyListeners();
        },
        onZipProgress: (completed, total, saving) {
          _zipProgress = (completed: completed, total: total, saving: saving);
          notifyListeners();
        },
      );
      await native.start(credentials, personnel);
      _native = native;
      native.sendProgress = _progressSender;
      native.setJobPush(_jobPush);
      _finishConnection();
    } catch (e) {
      occupied |= e is PrintLockOccupied;
      storageUnavailable = e is WorkstationStorageError;
      error ??= _errorMessage(e);
      if (occupied) {
        error = _occupiedMessage;
        otherWorkstationAvailable = await _otherWorkstation(false);
      }
      await _ensureViewer();
    } finally {
      starting = false;
      notifyListeners();
    }
  }

  String _errorMessage(Object e) => e is StateError ? e.message : '$e';

  Future<bool> _otherWorkstation(bool activate) async {
    if (!Platform.isWindows) return false;
    try {
      return await findWindowsWorkstation(activate);
    } on StateError {
      return false;
    }
  }

  Future<bool> openOtherWorkstation() => _otherWorkstation(true);

  Future<void> _ensureViewer() async {
    final create = _createViewer;
    if (_viewer != null || create == null) return;
    await (_openingViewer ??= (() async {
      try {
        final viewer = await create();
        if (!identical(_createViewer, create) ||
            (connected && !stoppedByUser)) {
          unawaited(viewer.close());
          return;
        }
        _viewSnapshot = viewer.snapshot();
        _viewer = viewer;
      } catch (e) {
        if (identical(_createViewer, create) && (!connected || stoppedByUser)) {
          error = '${error ?? '本机打印服务不可用'}。无法加载工单：${_errorMessage(e)}';
        }
      }
      notifyListeners();
    })().whenComplete(() => _openingViewer = null));
  }

  void _finishConnection() {
    final viewer = _viewer;
    _viewer = null;
    _viewSnapshot = {};
    if (viewer != null) unawaited(viewer.close());
    error = null;
    connected = true;
    notifyListeners();
    if (Platform.isMacOS) unawaited(checkSystemPrinters());
  }

  Future<void> checkSystemPrinters() {
    if (!connected) return Future.value();
    return _checkingPrinters ??= _checkSystemPrinters().whenComplete(
      () => _checkingPrinters = null,
    );
  }

  Future<void> _checkSystemPrinters() async {
    try {
      final printers = await call('listPrinters') as List<dynamic>;
      systemPrinterIssue = printers.isEmpty
          ? 'macOS 未找到打印机。请在「系统设置 → 打印机与扫描仪」添加后重新检查。'
          : null;
    } catch (_) {
      systemPrinterIssue = '无法读取 macOS 打印机列表。请检查系统打印服务和打印机连接后重试。';
    }
    notifyListeners();
  }

  Future<String> resumeQueue(String scenic, String id, String pauseId, bool Function() current) async {
    final native = _native;
    if (native == null || !canSend || stopping) return 'STALE';
    return native.resumeQueue(scenic, id, pauseId,
        () => current() && canSend && !stopping && native == _native);
  }

  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    final viewer = _viewer;
    if (viewer != null &&
        (!connected || NativePrintRuntime.viewCommands.contains(method))) {
      return viewer.call(method, args);
    }
    if (stoppedByUser &&
        !const {
          'pauseForExit',
          'resumeAfterExitPause',
          'lockPersonnel',
          'setPrinterStatusVisible',
        }.contains(method)) {
      throw StateError('本机打印服务正在停止或已停止');
    }
    final native = _native;
    if (!connected || native == null) throw StateError(error ?? '打印内核未连接');
    return native.call(method, args);
  }

  Future<dynamic> run(String method, [List<dynamic> args = const []]) async {
    if (method == 'pausePrintJob' ||
        method == 'cancelPrintJob' ||
        method == 'markWaitingJob' ||
        method == 'queryJobs' && printing && canSwitchQueueTab ||
        printing && method == 'autoPrint' && canStartAutoPrint ||
        backgroundPrinting &&
            NativePrintRuntime.queryCommands.contains(method)) {
      return call(method, args);
    }
    final browse = readOnly && NativePrintRuntime.viewCommands.contains(method);
    final stopAuto =
        method == 'autoPrint' && args.firstOrNull == false;
    final recover =
        const {'recoverPrintJob', 'savePrintProgress', 'resumePrintJob'}.contains(method) && state['manualPrintBusy'] != true;
    final allowDuringPrint =
        !working && (recover || NativePrintRuntime.pickupCommands.contains(method));
    if ((browse ? queryBusy : busy) && !stopAuto && !allowDuringPrint) {
      throw StateError('请等待当前操作完成');
    }
    if (busy && stopAuto) return call(method, args);
    working = true;
    if (!readOnly) error = null;
    notifyListeners();
    try {
      return await call(method, args);
    } catch (_) {
      // 业务失败由界面弹窗展示，不写入顶栏 error（顶栏仅留给连接/内核故障）。
      rethrow;
    } finally {
      working = false;
      if (method == 'downloadJobZip') _zipProgress = null;
      notifyListeners();
    }
  }

  Future<void> blockNewWork() async {
    await _stopping;
    if (starting) await waitUntilIdle();
    if (connected || readOnly) await call('lockPersonnel');
  }

  Future<void> pauseForExit() async {
    await _stopping;
    await _starting;
    if (connected) await call('pauseForExit');
  }

  Future<void> resumeAfterExitPause() async {
    if (connected) await call('resumeAfterExitPause');
  }

  Future<void> waitUntilIdle() async {
    final idle = Completer<void>();
    void check() {
      if (!starting && !busy && !idle.isCompleted) idle.complete();
    }

    addListener(check);
    try {
      check();
      await idle.future.timeout(const Duration(minutes: 20));
    } finally {
      removeListener(check);
    }
  }

  Future<void> shutdown() async {
    await _stopping;
    await _starting;
    _createViewer = null;
    await _closeEngine();
    await _openingViewer;
    final viewer = _viewer;
    _viewer = null;
    _viewSnapshot = {};
    if (viewer != null) await viewer.close();
    stoppedByUser = false;
    notifyListeners();
  }

  Future<void> stopPrinting() {
    if (_stopping case final pending?) return pending;
    if (!canSend) {
      throw StateError('当前无法停止打印服务，请稍后重试');
    }
    stoppedByUser = true;
    final stop = _stopPrinting();
    _stopping = stop.whenComplete(() {
      _stopping = null;
      notifyListeners();
    });
    notifyListeners();
    return _stopping!;
  }

  Future<void> _stopPrinting() async {
    try {
      await call('pauseForExit');
      final viewing = _ensureViewer();
      await waitUntilIdle();
      if (!connected) {
        throw StateError('打印服务在收尾时断开，请核对在途工单和系统打印队列。');
      }
      await _closeEngine(keepSnapshot: true);
      await viewing;
    } catch (_) {
      stoppedByUser = false;
      if (connected) {
        final viewer = _viewer;
        _viewer = null;
        _viewSnapshot = {};
        if (viewer != null) unawaited(viewer.close());
        await resumeAfterExitPause();
      } else {
        await _ensureViewer();
      }
      rethrow;
    }
  }

  Future<void> _closeEngine({bool keepSnapshot = false}) async {
    if (busy) throw StateError('打印处理中，请等待完成后退出');
    await _native?.close();
    _native = null;
    connected = false;
    if (!keepSnapshot) snapshot = {};
    error = null;
    systemPrinterIssue = null;
    storageUnavailable = false;
    occupied = false;
    otherWorkstationAvailable = false;
    notifyListeners();
  }
}
