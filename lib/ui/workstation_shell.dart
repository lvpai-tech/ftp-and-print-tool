import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../branding.dart';
import '../printing/app.dart';
import '../printing/pickup_cards/page.dart';
import '../stickers/page.dart';
import '../workstation_account.dart';
import '../workstation_channel.dart';
import '../workstation_session.dart';
import 'app_dialogs.dart';
import 'dropdown_field.dart';
import 'design.dart';
import 'transfer_page.dart';
import 'update_button.dart';
import 'workstation_home.dart';

class WorkstationShell extends StatefulWidget {
  const WorkstationShell({
    super.key,
    required this.session,
    this.connectionBanner,
    this.onLogout,
    this.onChangeScenic,
    this.initialModule,
  });
  final WorkstationSession session;
  final MaterialBanner? connectionBanner;
  final Future<void> Function()? onLogout;
  final Future<void> Function(WorkstationScenic, WorkModule?)? onChangeScenic;
  final WorkModule? initialModule;

  @override
  State<WorkstationShell> createState() => _WorkstationShellState();
}

class _WorkstationShellState extends State<WorkstationShell> {
  late WorkModule? _module = widget.initialModule;
  bool _openedPickupCards = false;
  bool _uploadDetailOpen = false;

  ModuleStatus get _uploadStatus {
    final session = widget.session;
    if (session.transferIssue case final issue?) {
      return (issue, ModuleActivity.error);
    }
    if (session.transferUploading) return ('上传中', ModuleActivity.running);
    if (session.transferActive) return ('上传任务运行中', ModuleActivity.idle);
    final label = switch (session.transferConfigured) {
      true => '自动上传未开启',
      false => '拍摄点待配置',
      null => '正在读取拍摄点配置',
    };
    return (label, ModuleActivity.off);
  }

  ModuleStatus get _printStatus {
    final bridge = widget.session.printBridge;
    if (bridge.storageUnavailable) return ('打印存储需要处理', ModuleActivity.error);
    if (!bridge.connected) {
      return bridge.error == null
          ? ('连接中', ModuleActivity.off)
          : ('暂不可用', ModuleActivity.error);
    }
    if (bridge.systemPrinterIssue != null) {
      return ('系统打印机需要检查', ModuleActivity.error);
    }
    if (bridge.printing) return ('打印中', ModuleActivity.running);
    if (bridge.state['autoPrint'] == true) {
      return ('自动打印已开启', ModuleActivity.idle);
    }
    if (bridge.busy) return ('正在处理', ModuleActivity.off);
    if (bridge.state['autoPrintPaused'] == true) {
      return ('自动打印已暂停', ModuleActivity.off);
    }
    return (bridge.configured ? '自动打印已关闭' : '景区待配置', ModuleActivity.off);
  }

  void _open(WorkModule module) {
    FocusScope.of(context).unfocus();
    setState(() {
      if (module != WorkModule.upload) _uploadDetailOpen = false;
      _module = module;
      if (module == WorkModule.pickupCards) _openedPickupCards = true;
    });
  }

  void _showHome() => setState(() {
    _module = null;
    _uploadDetailOpen = false;
  });

  Future<void> _accountAction(
    String action,
    Future<void> Function() perform,
  ) async {
    final blockers = widget.session.signOutBlockers;
    if (blockers.isNotEmpty) {
      final goUpload = widget.session.activeStations.isNotEmpty;
      final goPrint =
          widget.session.printBridge.busy ||
          widget.session.printBridge.state['autoPrint'] == true;
      await showDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text('当前无法$action'),
          content: Text(blockers.join('\n')),
          actions: [
            if (goUpload)
              TextButton(
                onPressed: () {
                  Navigator.pop(dialog);
                  _open(WorkModule.upload);
                },
                child: const Text('去上传'),
              ),
            if (goPrint)
              TextButton(
                onPressed: () {
                  Navigator.pop(dialog);
                  _open(WorkModule.print);
                },
                child: const Text('去打印'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
      return;
    }
    await perform();
  }

  Widget _scenicButton(WorkstationScenic scenic, double width) {
    final scenics =
        widget.session.identity?.scenics ?? const <WorkstationScenic>[];
    final change = widget.onChangeScenic;
    final label = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: width < 520 ? 100 : 184),
      child: Text(scenic.name, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
    if (scenics.length < 2 || change == null) {
      return Tooltip(
        message: '当前工作景区：${scenic.name}',
        child: Chip(
          shape: WorkstationStyle.controlShape,
          backgroundColor: Colors.white,
          side: const BorderSide(color: WorkstationStyle.controlBorder),
          avatar: const WorkGlyph(WorkIcon.pin, size: 16),
          labelStyle: Theme.of(context).textTheme.labelLarge,
          label: label,
        ),
      );
    }
    return Tooltip(
      message: '切换工作景区',
      child: SizedBox(
        width: width < 520
            ? 144
            : width >= 900
            ? 224
            : 184,
        child: DropdownField<WorkstationScenic>(
          label: '切换工作景区',
          showLabel: false,
          placeholder: scenic.name,
          searchHint: '搜索景区名称',
          options: scenics,
          labelFor: (option) => option.name,
          value: scenics.where((option) => option.id == scenic.id).firstOrNull,
          leading: const WorkGlyph(WorkIcon.pin, size: 18),
          menuWidth: 240,
          buttonStyle: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 40),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            shape: WorkstationStyle.controlShape,
          ),
          onChanged: (target) {
            if (target.id != scenic.id) {
              _accountAction('切换景区', () => change(target, _module));
            }
          },
        ),
      ),
    );
  }

  Widget _menuLabel(String label, double maxWidth) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(color: workstationInk),
          ),
        ),
        const RotatedBox(
          quarterTurns: 1,
          child: WorkGlyph(WorkIcon.chevR, size: 16, color: workstationInk),
        ),
      ],
    ),
  );

  Widget _moreMenu(VoidCallback? check) {
    final session = widget.session;
    return PopupMenuButton<VoidCallback>(
      tooltip: '更多操作',
      position: PopupMenuPosition.under,
      offset: const Offset(0, 8),
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        if (session.personnelToken != null &&
            session.scenic != null &&
            session.identity != null)
          PopupMenuItem(
            value: () => _open(WorkModule.pickupCards),
            child: const Text('打印取片码'),
          ),
        PopupMenuItem(
          enabled: check != null,
          value: check,
          child: Text(check == null ? '正在检查…' : '检查更新'),
        ),
        if (Platform.isWindows)
          PopupMenuItem(value: _showUninstallHelp, child: const Text('卸载客户端…')),
        if (session.exitClient case final exit?)
          PopupMenuItem(value: exit, child: const Text('退出客户端')),
      ],
      child: _menuLabel('更多', 48),
    );
  }

  Future<void> _showUninstallHelp() async {
    final openFolder = await showAppConfirm(
      context,
      title: '卸载客户端',
      message:
          '等上传、打印完成并停止监听后，从托盘选择「退出客户端」。\n\n'
          '安装版可在 Windows「设置 → 应用 → 已安装的应用」中卸载。'
          'ZIP 便携版可先打开程序文件夹，退出后删除解压出来的程序文件。'
          '请保留收图文件夹和照片。',
      action: '打开程序文件夹',
    );
    if (!openFolder || !mounted) return;

    final folder = p.dirname(Platform.resolvedExecutable);
    try {
      if (await launchUrl(
        p.toUri(folder),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } catch (_) {
      // 系统拒绝打开时，提供可复制的原始路径。
    }
    if (!mounted) return;
    await showAppMessage(
      context,
      title: '无法打开程序文件夹',
      message: '请复制下面的路径，在文件资源管理器的地址栏中打开。\n\n$folder',
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    return ListenableBuilder(
      listenable: Listenable.merge([session, session.printBridge]),
      builder: (context, _) {
        final module = _module;
        final scenic = session.scenic;
        final width = MediaQuery.sizeOf(context).width;
        final home = module == null;
        final uploadList = module == WorkModule.upload && !_uploadDetailOpen;
        final headerInset = home && width >= workstationWideWidth ? 40.0 : 16.0;
        return Stack(
          fit: StackFit.expand,
          children: [
            Scaffold(
              backgroundColor: workstationBackground,
              appBar: module == WorkModule.print
                  ? null
                  : AppBar(
                      backgroundColor: Colors.white,
                      surfaceTintColor: Colors.transparent,
                      toolbarHeight: 64,
                      titleSpacing: headerInset,
                      shape: const Border(
                        bottom: BorderSide(color: WorkstationStyle.line),
                      ),
                      leading: module == null
                          ? null
                          : IconButton(
                              tooltip: '返回工作台',
                              icon: const WorkGlyph(WorkIcon.back, size: 22),
                              onPressed: _showHome,
                            ),
                      title:
                          home &&
                              width >= workstationWideWidth &&
                              appBrandName == '帧集快拍'
                          ? Image.asset(
                              'assets/branding/wordmark.png',
                              width: 120,
                              semanticLabel: appBrandName,
                            )
                          : Text(
                              module?.label ?? appBrandName,
                              style: WorkText.card.copyWith(
                                color: workstationInk,
                              ),
                            ),
                      actions: [
                        if (home && width >= 800 && session.linkState != null)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Center(
                              child: Text(switch (session.linkState!) {
                                LinkState.online => '在线',
                                LinkState.polling => '在线（轮询）',
                                LinkState.offline => '服务暂不可用',
                              }, style: WorkText.body),
                            ),
                          ),
                        if (uploadList || module == WorkModule.pickupCards)
                          UpdateButton(
                            key: const ValueKey('workstation-update'),
                            session: session,
                          ),
                        if (scenic != null && (home || uploadList))
                          Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: width >= 800 ? 8 : 0,
                            ),
                            child: _scenicButton(scenic, width),
                          ),
                        if (session.identity case final identity?
                            when home && widget.onLogout != null)
                          PopupMenuButton<String>(
                            tooltip: '当前账号：${identity.name}',
                            position: PopupMenuPosition.under,
                            offset: const Offset(0, 8),
                            onSelected: (action) =>
                                _accountAction(action, widget.onLogout!),
                            itemBuilder: (_) => const [
                              PopupMenuItem(value: '切换账号', child: Text('切换账号')),
                              PopupMenuItem(value: '退出登录', child: Text('退出登录')),
                            ],
                            child: _menuLabel(
                              identity.name,
                              width < 520 ? 62 : 130,
                            ),
                          ),
                        if (home)
                          UpdateButton(
                            key: const ValueKey('workstation-update'),
                            session: session,
                            builder: _moreMenu,
                          ),
                        SizedBox(width: headerInset - 8),
                      ],
                    ),
              body: SafeArea(
                top: false,
                child: Column(
                  children: [
                    if (session.notice case final notice?)
                      MaterialBanner(
                        content: Text(notice),
                        actions: [
                          TextButton(
                            onPressed: session.clearNotice,
                            child: const Text('关闭'),
                          ),
                        ],
                      ),
                    ?widget.connectionBanner,
                    Expanded(
                      child: IndexedStack(
                        index: module == null ? 0 : module.index + 1,
                        sizing: StackFit.expand,
                        children: [
                          TickerMode(
                            enabled: module == null,
                            child: WorkstationHome(
                              uploadStatus: _uploadStatus,
                              printStatus: _printStatus,
                              onOpen: _open,
                            ),
                          ),
                          TransferPage(
                            embedded: true,
                            visible: module == WorkModule.upload,
                            onActiveChanged: session.setTransferActive,
                            onUploadingChanged: session.setTransferUploading,
                            onConfiguredChanged: session.setTransferConfigured,
                            onStationDetailChanged: (open) =>
                                setState(() => _uploadDetailOpen = open),
                            session: session,
                          ),
                          Workstation(
                            bridge: session.printBridge,
                            embedded: true,
                            visible:
                                module == WorkModule.print &&
                                !session.workspaceLocked &&
                                !session.closingWorkspace,
                            session: session,
                            onBack: _showHome,
                            locationHeaderAction: scenic == null
                                ? null
                                : _scenicButton(scenic, width),
                          ),
                          if (_openedPickupCards &&
                              session.scenic != null &&
                              session.identity != null)
                            PickupCardsPage(
                              key: ValueKey((
                                session.identity!.id,
                                session.scenic!.id,
                              )),
                              session: session,
                              visible: module == WorkModule.pickupCards,
                            )
                          else
                            const SizedBox.shrink(),
                          if (Platform.isWindows &&
                              module == WorkModule.stickers)
                            StickerPage(
                              key: ValueKey((
                                session.identity?.id,
                                session.scenic?.id,
                              )),
                              session: session,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (session.updating ||
                session.closingWorkspace ||
                session.workspaceLocked)
              const ModalBarrier(dismissible: false),
          ],
        );
      },
    );
  }
}
