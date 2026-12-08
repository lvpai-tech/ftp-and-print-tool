import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';

import 'branding.dart';
import 'diagnostics/crash_journal.dart';
import 'ui/app_dialogs.dart';
import 'workstation_session.dart';

enum _ExitPhase { idle, shuttingDown, showingNotice }

/// 窗口关闭收进托盘，明确退出时等待当前打印结束。
class DesktopLifecycle with WindowListener, TrayListener {
  static const _macLifecycle = MethodChannel('ai.lvpai.ftp/desktop-lifecycle');

  DesktopLifecycle(this.session, this.navigatorKey);
  final WorkstationSession session;
  final GlobalKey<NavigatorState> navigatorKey;
  _ExitPhase _exitPhase = _ExitPhase.idle;

  void connectMacQuit() {
    _macLifecycle.setMethodCallHandler((call) {
      if (call.method != 'prepareQuit') throw MissingPluginException();
      return _finishExit(nativeQuitPending: true);
    });
  }

  Future<void> initialize() async {
    await windowManager.ensureInitialized();
    var title = '$workstationTitle · 版本不可用';
    try {
      final info = await PackageInfo.fromPlatform();
      final version = info.version.trim();
      final build = info.buildNumber.trim();
      if (version.isNotEmpty && build.isNotEmpty) {
        title = '$workstationTitle · v$version+$build';
      }
    } catch (error, stackTrace) {
      developer.log(
        'Workstation package version is unavailable',
        error: error,
        stackTrace: stackTrace,
      );
    }
    await windowManager.waitUntilReadyToShow(
      WindowOptions(
        size: const Size(1440, 900),
        minimumSize: const Size(820, 600),
        title: title,
        center: true,
      ),
      _showWindow,
    );
    windowManager.addListener(this);
    trayManager.addListener(this);
    await trayManager.setIcon(
      Platform.isWindows
          ? 'assets/printing/tray.ico'
          : 'assets/printing/tray.png',
      isTemplate: !Platform.isWindows,
    );
    await trayManager.setToolTip(workstationTitle);
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'show', label: '打开上传与打印工作台'),
          MenuItem.separator(),
          MenuItem(key: 'exit', label: '退出客户端'),
        ],
      ),
    );
    await windowManager.setPreventClose(true);
  }

  @override
  void onWindowClose() {
    session.crashJournal?.record(CrashEvent.windowHidden);
    windowManager.hide();
  }

  @override
  void onWindowMinimize() {
    session.crashJournal?.record(CrashEvent.windowMinimized);
  }

  @override
  void onWindowRestore() {
    session.crashJournal?.record(CrashEvent.windowRestored);
  }

  @override
  void onWindowResized() {
    session.crashJournal?.record(CrashEvent.windowResized);
  }

  @override
  void onWindowMoved() {
    session.crashJournal?.record(CrashEvent.windowMoved);
  }

  @override
  Future<void> onTrayIconMouseDown() => _showWindow();

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  Future<void> onTrayMenuItemClick(MenuItem menuItem) async {
    if (menuItem.key == 'show') {
      await _showWindow();
      return;
    }
    if (menuItem.key == 'exit') await exitClient();
  }

  Future<void> exitClient() async {
    if (Platform.isMacOS) {
      try {
        await _macLifecycle.invokeMethod<void>('requestQuit');
      } catch (error) {
        session.report('退出失败：${appErrorMessage(error)}');
      }
      return;
    }
    await _finishExit();
  }

  Future<bool> _finishExit({bool nativeQuitPending = false}) async {
    if (session.updating) {
      await _showWindow();
      return false;
    }
    if (_exitPhase == _ExitPhase.showingNotice) {
      await _showWindow();
      return false;
    }
    if (_exitPhase == _ExitPhase.shuttingDown) return false;

    try {
      if (session.exitBlocked) {
        await _showExitNotice(title: '当前无法退出', message: '请停止收图监听，等当前任务完成后再退出。');
        return false;
      }
      _exitPhase = _ExitPhase.shuttingDown;
      DialogRoute<void>? progress;
      try {
        final bridge = session.printBridge;
        if (bridge.busy || bridge.starting || bridge.printerPreferencesOpen) {
          await _showWindow();
          final navigator = navigatorKey.currentState;
          if (navigator != null && navigator.mounted) {
            progress = DialogRoute<void>(
              context: navigator.context,
              barrierDismissible: false,
              builder: (_) => _exitProgress(),
            );
            unawaited(navigator.push(progress));
          }
        }
        await session.finishPrintingAndExit();
        await trayManager.destroy();
        session.crashJournal?.close();
        if (!nativeQuitPending) await windowManager.destroy();
        return true;
      } catch (error) {
        if (progress?.isActive == true) {
          progress!.navigator!.removeRoute(progress);
        }
        session.crashJournal?.resume();
        await _showExitNotice(
          title: '退出失败',
          message: '请核对当前任务后重试。\n${appErrorMessage(error)}',
        );
        return false;
      }
    } finally {
      _exitPhase = _ExitPhase.idle;
    }
  }

  Widget _exitProgress() {
    final bridge = session.printBridge;
    return PopScope(
      canPop: false,
      child: ListenableBuilder(
        listenable: bridge,
        builder: (context, _) {
          final preferencesOpen = bridge.printerPreferencesOpen;
          final state = bridge.state;
          final active = (state['activePrintJobs'] as List? ?? const [])
              .whereType<Map>();
          final current = state['currentJob'] as Map?;
          final printers = (state['occupiedPrinters'] as List? ?? const [])
              .join('、');
          return AlertDialog(
            title: Text(
              preferencesOpen ? '等待关闭打印首选项' : '处理完当前任务后退出',
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const LinearProgressIndicator(),
                const SizedBox(height: 16),
                Text(
                  preferencesOpen
                      ? '请在 Windows 打印首选项窗口点「确定」或「取消」。关闭后，工作台会自动继续退出。'
                      : bridge.starting
                      ? '正在等待打印连接初始化。'
                      : '正在结束当前打印操作，退出期间暂停接单。',
                ),
                if (printers.isNotEmpty) Text('打印机 $printers'),
                for (final job in active.take(4))
                  Text(
                    '工单 ${job['id']} · ${job['completedSheets'] ?? 0}/${job['totalSheets'] ?? '?'} 张',
                  ),
                if (active.isEmpty && current?['id'] != null)
                  Text('工单 ${current!['id']} 正在处理'),
              ],
            ),
            actions: [
              if (Platform.isWindows && !preferencesOpen)
                TextButton(
                  onPressed: () async {
                    try {
                      if (await launchUrl(Uri.parse('ms-settings:printers'))) {
                        return;
                      }
                    } catch (_) {
                      // 系统入口不可用时提示手动路径。
                    }
                    if (context.mounted) {
                      await showAppMessage(
                        context,
                        title: '打开打印队列',
                        message: '在 Windows「打印机和扫描仪」选择设备，再打开打印队列。',
                      );
                    }
                  },
                  child: const Text('打开系统打印机设置'),
                ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _showWindow() async {
    session.crashJournal?.record(CrashEvent.windowShown);
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> _showExitNotice({
    required String title,
    required String message,
  }) async {
    _exitPhase = _ExitPhase.showingNotice;
    await _showWindow();
    final context = navigatorKey.currentContext;
    if (context != null && context.mounted) {
      await showAppMessage(context, title: title, message: message);
    }
  }
}
