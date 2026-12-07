import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../workstation_storage.dart';
import '../workstation_result_error.dart';
import 'native/print_devices.dart';
import 'native/print_runtime.dart';
import 'native/print_store.dart';
import 'print_enrollment.dart';

typedef Json = Map<String, dynamic>;
typedef ZipExportProgress = ({int completed, int total, bool saving});

const _occupiedMessage = '本机打印服务正在使用中';

/// Flutter 与独立打印进程之间的私有管道。断开后禁止自动重试送打。
class PrintBridge extends ChangeNotifier {
  Process? _process;
  NativePrintRuntime? _native;
  NativePrintRuntime? _viewer;
  Future<NativePrintRuntime> Function()? _createViewer;
  Future<void>? _openingViewer;
  Future<void>? _stopping;
  bool stoppedByUser = false;
  bool get stopping => _stopping != null;
  bool get canSend => connected && !stoppedByUser;
  File? _enginePreference;
  bool? _selectedNodeEngine;
  bool useNodeOnRestart = true;
  bool savingEngine = false;
  bool get useNodeEngine => _selectedNodeEngine ?? true;
  bool get canConfigureEngine => _enginePreference != null;
  bool get canChangeEngine =>
      canConfigureEngine &&
      !starting &&
      !stopping &&
      !busy &&
      !savingEngine &&
      state['autoPrint'] != true;

  Future<void> saveEnginePreference(bool useNode) async {
    final preference = _enginePreference;
    if (preference == null || !canChangeEngine) {
      throw StateError('请关闭自动打印并等待当前操作完成');
    }
    savingEngine = true;
    notifyListeners();
    try {
      await preference.parent.create(recursive: true);
      await savePrintJson(preference, {'useNode': useNode});
      useNodeOnRestart = useNode;
    } finally {
      savingEngine = false;
      notifyListeners();
    }
  }

  Future<void> _loadEnginePreference(String configPath) async {
    if (_selectedNodeEngine != null) return;
    final preference = File(p.join(p.dirname(configPath), 'print-engine.json'));
    _enginePreference = preference;
    if (await preference.exists()) {
      final value = jsonDecode(await preference.readAsString());
      if (value is! Json || value['useNode'] is! bool) {
        throw StateError('打印内核设置损坏，请在打印设置重新选择');
      }
      useNodeOnRestart = value['useNode'] as bool;
    }
    _selectedNodeEngine = useNodeOnRestart;
  }

  final _pending = <int, Completer<dynamic>>{};
  int _sequence = 0;
  Json snapshot = {};
  String? error;
  String? systemPrinterIssue;
  bool storageUnavailable = false;
  bool occupied = false;
  bool otherWorkstationAvailable = false;
  Future<void>? _starting;
  Future<void>? _checkingPrinters;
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
  bool get busy => working || printing;
  bool get queryBusy => working || (printing && !readOnly);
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
  ZipExportProgress? _zipProgress;
  ZipExportProgress? get zipProgress => _zipProgress;

  void showError(String message) {
    error = message;
    notifyListeners();
  }

  /// 发布包只使用随包内核；开发通过显式环境变量指定仓库内核。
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
      final previous = _process;
      if (previous != null) {
        await previous.exitCode.timeout(
          const Duration(seconds: 5),
          onTimeout: () => throw StateError('旧打印内核仍在收尾，请稍后重新连接。'),
        );
        _process = null;
      }
      occupied = false;
      otherWorkstationAvailable = false;
      final printOrigin = PrintEnrollment.origin;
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
        configPath =
            Platform.environment['PRINT_AGENT_CONFIG'] ??
            p.join(
              (await getApplicationSupportDirectory()).path,
              'printing',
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
      await _loadEnginePreference(configPath);
      final runtime = resolvePrintRuntime();
      final node =
          Platform.environment['LVPAI_PRINT_NODE'] ??
          p.join(runtime, Platform.isWindows ? 'node.exe' : 'node');
      final script = p.join(runtime, 'src', 'flutter-bridge.cjs');
      await checkMacWorkstationCredentials();
      final Map<String, String> credentials;
      try {
        credentials = await PrintEnrollment.credentials();
      } on PlatformException catch (error) {
        if (!Platform.isMacOS) rethrow;
        throw macWorkstationStorageError(error);
      }
      final base = printOrigin.replace(path: '/api/operation').toString();
      final windowsHelper = p.join(
        p.dirname(Platform.resolvedExecutable),
        'lvpai_print_win32.exe',
      );
      final personnel = personnelToken == null
          ? null
          : <String, dynamic>{'token': personnelToken, 'scenicId': scenicId};
      final devices = NativePrintDevices(runtime, windowsHelper);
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
      if (!useNodeEngine) {
        final native = NativePrintRuntime(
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
        _finishConnection();
        return;
      }
      if (!File(node).existsSync() || !File(script).existsSync()) {
        throw StateError('Node 打印内核未打包，请使用构建脚本生成完整客户端');
      }
      final package = await PackageInfo.fromPlatform()
          .timeout(const Duration(seconds: 2))
          .then<PackageInfo?>((value) => value, onError: (Object _) => null);
      final process = _process = await Process.start(
        node,
        [script],
        workingDirectory: runtime,
        environment: {
          'LVPAI_WORKSTATION_PID': pid.toString(),
          'PRINT_AGENT_CONFIG': configPath,
          'LVPAI_PRINT_APP_ROOT': runtime,
          if (package != null)
            'LVPAI_WORKSTATION_VERSION':
                '${package.version}+${package.buildNumber}',
          if (Platform.isWindows) 'LVPAI_WIN_PRINT_HELPER': windowsHelper,
          'PRINT_AGENT_BASE': base,
        },
      );
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) {
              if (identical(_process, process)) _receive(line);
            },
            onError: (_) {
              if (identical(_process, process)) _disconnected();
            },
            onDone: () {
              if (identical(_process, process)) _disconnected();
            },
          );
      // stderr 仅用于启动失败提示；不写入令牌、请求或图片内容。
      process.stderr.transform(utf8.decoder).listen((text) {
        if (!identical(_process, process)) return;
        error = text.trim();
        notifyListeners();
      });
      await _callProcess('initialize', [credentials, ?personnel]);
      _finishConnection();
    } catch (e) {
      occupied |= e is PrintLockOccupied;
      storageUnavailable = e is WorkstationStorageError;
      error ??= _errorMessage(e);
      final process = _process;
      if (process != null) {
        try {
          await process.stdin.close();
          await process.exitCode.timeout(const Duration(seconds: 3));
          _process = null;
        } catch (_) {
          // 保留进程引用，重新连接前等待其退出。
        }
      }
      if (occupied) {
        error = _occupiedMessage;
        otherWorkstationAvailable = await _otherWorkstation(
          '--find-other-workstation',
        );
      }
      await _ensureViewer();
    } finally {
      starting = false;
      notifyListeners();
    }
  }

  String _errorMessage(Object e) => e is StateError ? e.message : '$e';

  Future<bool> _otherWorkstation(String command) async {
    final executable = Platform.resolvedExecutable;
    if (!Platform.isWindows ||
        p.basename(executable).toLowerCase() != 'lvpai_ftp_client.exe') {
      return false;
    }
    try {
      final result = await Process.run(executable, [command, pid.toString()]);
      return result.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  Future<bool> openOtherWorkstation() =>
      _otherWorkstation('--open-other-workstation');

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

  void _receive(String line) {
    try {
      final message = jsonDecode(line) as Json;
      if (message['event'] == 'startupError' && message['code'] == 'ELOCKED') {
        occupied = true;
        error = _occupiedMessage;
        return;
      }
      if (message['event'] == 'snapshot') {
        snapshot = Map<String, dynamic>.from(message['data']);
        notifyListeners();
        return;
      }
      if (message['event'] == 'zipProgress') {
        final data = message['data'];
        if (_pending.containsKey(message['id']) && data is Json) {
          final completed = data['completed'];
          final total = data['total'];
          if (completed is int && total is int) {
            _zipProgress = (
              completed: completed,
              total: total,
              saving: data['saving'] == true,
            );
            notifyListeners();
          }
        }
        return;
      }
      final pending = _pending.remove(message['id']);
      if (pending == null) return;
      if (message['error'] != null) {
        final error = message['error'] as String;
        final code = message['resultCode'];
        pending.completeError(
          code is int ? WorkstationResultError(error, code) : StateError(error),
        );
      } else {
        final data = message['data'];
        if (data is Map && data.containsKey('state')) {
          final map = Map<String, dynamic>.from(data);
          // 未配置快照自带 configured:false，必须保留；勿一律写成 true。
          if (!map.containsKey('configured')) {
            map['configured'] = true;
          }
          snapshot = map;
          notifyListeners();
        }
        pending.complete(data);
      }
    } catch (_) {
      _disconnected();
    }
  }

  void _disconnected() {
    final wasConnected = connected;
    connected = false;
    if (!stoppedByUser) {
      snapshot = {};
      error ??= '打印内核连接已断开。若有送打，请先核对实物与服务端状态，再重新连接。';
    } else {
      snapshot = {
        ...snapshot,
        'state': {...?snapshot['state'] as Json?, 'printBusy': false},
      };
    }
    for (final pending in _pending.values) {
      pending.completeError(StateError(error ?? '打印服务已关闭'));
    }
    _pending.clear();
    notifyListeners();
    if (wasConnected && !stoppedByUser) unawaited(_ensureViewer());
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
          'shutdown',
          'lockPersonnel',
          'setPrinterStatusVisible',
        }.contains(method)) {
      throw StateError('本机打印服务正在停止或已停止');
    }
    if (!connected) throw StateError(error ?? '打印内核未连接');
    final native = _native;
    if (native != null) return native.call(method, args);
    return _callProcess(method, args);
  }

  Future<dynamic> _callProcess(String method, List<dynamic> args) async {
    if (_process == null) throw StateError('打印内核未启动');
    final id = ++_sequence;
    final result = Completer<dynamic>();
    _pending[id] = result;
    _process!.stdin.writeln(
      jsonEncode({'id': id, 'method': method, 'args': args}),
    );
    // ZIP 网络请求在内核中限时十分钟。额外等待用于写盘和接收响应。
    final downloadingZip = method == 'downloadJobZip';
    final checkingStatus =
        method == 'refreshPrinterStatus' ||
        method == 'setPrinterStatusVisible' ||
        method == 'readPrinterDiagnostics';
    final checkingGeneration =
        method == 'checkGenerationImage' || method == 'latestGenerationCheck';
    final lifecycle =
        method == 'initialize' ||
        method == 'pauseForExit' ||
        method == 'resumeAfterExitPause' ||
        method == 'shutdown';
    // 送打可能持续较久，超时后须核对实物。
    return result.future.timeout(
      downloadingZip
          ? const Duration(minutes: 10, seconds: 30)
          : checkingStatus || checkingGeneration || lifecycle
          ? const Duration(seconds: 20)
          : const Duration(hours: 2),
      onTimeout: () {
        _pending.remove(id);
        if (downloadingZip) {
          throw StateError('未收到 ZIP 导出结果，请先检查保存位置再重试');
        }
        if (checkingStatus) throw StateError('读取打印机状态超时，请重新检测');
        if (checkingGeneration) throw TimeoutException('读取生成核对响应超时');
        if (method == 'initialize') throw TimeoutException('打印内核启动超时，请重试');
        if (lifecycle) throw TimeoutException('打印内核未响应退出请求，请稍后重试');
        throw StateError('操作超时，结果未知；请核对工单与实物，勿重复送打');
      },
    );
  }

  Future<dynamic> run(String method, [List<dynamic> args = const []]) async {
    final browse = readOnly && NativePrintRuntime.viewCommands.contains(method);
    final stopAuto =
        method == 'autoPrint' && args.length == 1 && args[0] == false;
    final recover =
        method == 'recoverPrintJob' && state['manualPrintBusy'] != true;
    if ((browse ? queryBusy : busy) && !stopAuto && (!recover || working)) {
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
    if (!canSend || savingEngine) {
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
    if (busy || savingEngine) throw StateError('打印处理中，请等待完成后退出');
    final process = _process;
    final native = _native;
    if (native != null) {
      await native.close();
      _native = null;
    } else {
      if (connected) await call('shutdown');
      if (process != null) {
        await process.stdin.close();
        await process.exitCode.timeout(const Duration(seconds: 30));
        _process = null;
      }
    }
    connected = false;
    if (!keepSnapshot) snapshot = {};
    error = null;
    systemPrinterIssue = null;
    storageUnavailable = false;
    occupied = false;
    otherWorkstationAvailable = false;
    notifyListeners();
  }

  /// 环境变量优先；否则可执行文件旁，再尝试 macOS `Contents/Resources/print-runtime`。
  static String resolvePrintRuntime() {
    final fromEnv = Platform.environment['LVPAI_PRINT_RUNTIME'];
    if (fromEnv != null && fromEnv.isNotEmpty) {
      return fromEnv;
    }
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final beside = p.join(exeDir, 'print-runtime');
    if (Directory(beside).existsSync()) {
      return beside;
    }
    if (Platform.isMacOS) {
      final inResources = p.normalize(
        p.join(exeDir, '..', 'Resources', 'print-runtime'),
      );
      if (Directory(inResources).existsSync()) {
        return inResources;
      }
    }
    return beside;
  }
}
