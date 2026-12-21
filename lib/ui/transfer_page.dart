import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/services.dart' show MethodCall, PlatformException;
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../auto_upload/android_folder_watch.dart';
import '../auto_upload/cos_upload.dart';
import '../auto_upload/station_photo_batches.dart';
import '../auto_upload/station_upload.dart';
import '../auto_upload/upload_folders.dart';
import '../auto_upload/upload_slots.dart';
import '../branding.dart';
import '../printing/ui/photo_batch_page.dart';
import '../profile_store.dart';
import '../runtime_reporter.dart';
import '../workstation_account.dart';
import '../workstation_session.dart';
import '../workstation_storage.dart';
import '../workstation_time.dart';
import 'android_upload_panel.dart';
import 'app_dialogs.dart';
import 'auto_upload_panel.dart';
import 'point_binding.dart';
import 'cos_upload_dialog.dart';
import 'design.dart';
import 'update_button.dart';
import 'workstation_enrollment_panel.dart';

class TransferPage extends StatefulWidget {
  const TransferPage({
    super.key,
    this.embedded = false,
    this.visible = true,
    this.onActiveChanged,
    this.onUploadingChanged,
    this.onConfiguredChanged,
    this.onStationDetailChanged,
    this.batchClient,
    this.supportDirectory,
    this.session,
  });

  final bool embedded;
  final bool visible;
  final ValueChanged<bool>? onActiveChanged;
  final ValueChanged<bool>? onUploadingChanged;
  final ValueChanged<bool>? onConfiguredChanged;
  final ValueChanged<bool>? onStationDetailChanged;
  final http.Client? batchClient;
  final Future<Directory> Function()? supportDirectory;
  final WorkstationSession? session;

  @override
  State<TransferPage> createState() => _TransferPageState();
}

class _TransferPageState extends State<TransferPage>
    with WidgetsBindingObserver {
  final _store = const ProfileStore();
  final _api = CosUploadProfile.tryParseApiBase(workstationUploadApiBase);
  final _enrollmentPanel = GlobalKey<WorkstationEnrollmentPanelState>();
  final _stations = <String, StationUpload>{};
  RuntimeReporter? _reporter;
  final _operating = <StationUpload>{};
  final _transferSlots = UploadSlots(3);
  final _preparationSlots = UploadSlots(2);
  late final _batchClient = widget.batchClient ?? http.Client();
  Directory? _support, _inbox;
  UploadFolders? _folders;
  StationUpload? _selected;
  bool _loading = true;
  bool _refreshing = false;
  bool _configuring = false;
  bool _foreground = true;
  bool _pausedForUpdate = false;
  bool? _configuredReported;
  bool _activeReported = false, _uploadingReported = false;
  String? _error;
  Future<void> _stationChanges = Future.value();
  bool _androidServiceRunning = false;
  bool _androidServiceRequested = false;
  bool _androidServiceConfirmed = false;
  bool _androidServiceStopping = false;
  bool _androidReady = false;

  bool get _uploadsOnly => widget.session?.uploadsOnly == true;
  bool get _android => _uploadsOnly && Platform.isAndroid;
  bool get _canRun => _foreground || (_android && _androidServiceRunning);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session?.updateUploads = _pauseForUpdate;
    final session = widget.session;
    if (session != null && !session.uploadsOnly && session.account != null) {
      _reporter = RuntimeReporter(
        () => runtimeBody(session, _stations.values),
        session.account!.reportRuntime,
      )..start();
      session.stopReporting = _reporter!.stop;
    }
    if (_android) {
      _foreground =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      androidUploadChannel.setMethodCallHandler(_androidServiceEvent);
    }
    unawaited(_load());
  }

  @override
  void didUpdateWidget(TransferPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.visible) _selected = null;
  }

  Future<void> _load() async {
    if (!_loading) setState(() => _loading = true);
    try {
      await widget.session?.checkUploadStorage?.call();
      if (_android) {
        _androidServiceRunning =
            await androidUploadChannel.invokeMethod<bool>(
              'uploadServiceRunning',
            ) ==
            true;
      }
      final api = _api;
      if (api == null) throw StateError('上传服务地址无效，请联系管理员');
      await _store.migrateUploads(api);
      await _reloadStations();
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = switch (error) {
            StateError(:final message) => message,
            WorkstationAccountError(:final message) => message,
            PlatformException(code: 'KEYCHAIN') when Platform.isMacOS =>
              macWorkstationStorageError(error).message,
            _ => '无法读取机位配置，请重试',
          };
        });
        _refresh();
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _changeStations(Future<void> Function() change) {
    final next = _stationChanges.then((_) => change());
    _stationChanges = next.catchError((Object _) {});
    return next;
  }

  Future<void> _pauseForUpdate(bool paused) => _changeStations(() async {
    _pausedForUpdate = paused;
    await Future.wait(
      _stations.values.map(
        (station) => paused || (_uploadsOnly && !_canRun)
            ? station.suspendForUpdate()
            : station.resume(),
      ),
    );
    if (_android) _updateAndroidService();
  });

  Future<void> _stopOtherStations() => _changeStations(() async {
    final scenicId = widget.session?.scenic?.id;
    await Future.wait(
      _stations.values
          .where(
            (station) =>
                station.profile.scenicId != scenicId &&
                (station.active || station.enabled),
          )
          .map((station) => station.setEnabled(false)),
    );
  });

  Future<void> _reloadStations() => _changeStations(() async {
    if (!mounted) return;
    final saved = await _store.loadStations(_api!);
    final account = widget.session?.account;
    final profiles = account == null
        ? saved
        : (await Future.wait(
            saved.map((profile) async {
              try {
                final details = await account.stationDetails(profile);
                return CosUploadProfile(
                  profile.api.origin,
                  profile.stationId,
                  profile.token,
                  stationName: details.name,
                  stationCode: details.code,
                  scenicId: details.scenic.id,
                  scenicName: details.scenic.name,
                );
              } on WorkstationAccountError catch (error) {
                if (!error.deniedDevice) rethrow;
                return null;
              }
            }),
          )).whereType<CosUploadProfile>().toList();
    if (_uploadsOnly) {
      profiles.removeWhere(
        (profile) => profile.scenicId != widget.session!.scenic?.id,
      );
    }
    if (profiles.isNotEmpty) {
      final support = _support ??=
          await (widget.supportDirectory ?? getApplicationSupportDirectory)();
      _inbox ??= Directory(
        p.join(
          Platform.isIOS
              ? (await getApplicationDocumentsDirectory()).path
              : support.path,
          Platform.isIOS ? 'CameraInbox' : 'inbox',
        ),
      );
      _folders ??= UploadFolders(
        _store,
        _inbox!,
        Directory(p.join(support.path, 'auto-upload')),
      );
    }
    if (!mounted) return;
    final savedIds = profiles.map((profile) => profile.stationId).toSet();
    for (final id in _stations.keys.toList()) {
      if (!savedIds.contains(id)) _forgetStation(id);
    }
    final starts = <Future<void>>[];
    for (final profile in profiles) {
      final previous = _stations[profile.stationId];
      if (previous != null) {
        if (!mapEquals(previous.profile.toJson(), profile.toJson())) {
          starts.add(
            previous.replaceProfile(
              profile,
              start: _canRun && !_pausedForUpdate,
            ),
          );
        }
        continue;
      }
      final settings = _uploadsOnly ? null : await _store.loadWatch(profile);
      if (!mounted) return;
      final station = StationUpload(
        profile: profile,
        store: _store,
        support: _support!,
        inboxRoot: _inbox!,
        settings: settings,
        folders: _folders,
        transferSlots: _transferSlots,
        preparationSlots: _preparationSlots,
        manualImportOnly: _uploadsOnly,
        personnelToken: account == null
            ? null
            : () => widget.session?.personnelToken,
      )..addListener(_refresh);
      _stations[profile.stationId] = station;
      if (_canRun && !_pausedForUpdate) starts.add(station.restore());
    }
    _error = null;
    _loading = false;
    _refresh();
    await Future.wait(starts);
    if (_android && mounted) {
      _androidReady = true;
      _updateAndroidService();
    }
  });

  void _refresh() {
    if (!mounted) return;
    final configured = _stations.isNotEmpty;
    final active = _stations.values.any((station) => station.active);
    final uploading = _stations.values.any((station) => station.uploading);
    widget.session?.activeStations = _stations.values
        .where((station) => station.active || station.uploading || station.busy)
        .map(_stationLabel)
        .toList();
    widget.session?.setTransferIssue(
      _error != null
          ? '上传配置需要处理'
          : _stations.values.any((station) => station.folderUnavailable)
          ? '收图目录需要处理'
          : null,
    );
    if (_configuredReported != configured) {
      _configuredReported = configured;
      widget.onConfiguredChanged?.call(configured);
    }
    if (_activeReported != active) {
      _activeReported = active;
      widget.onActiveChanged?.call(active);
    }
    if (_uploadingReported != uploading) {
      _uploadingReported = uploading;
      widget.onUploadingChanged?.call(uploading);
    }
    if (_android) _updateAndroidService();
    setState(() {});
  }

  void _updateAndroidService() {
    if (!_androidReady) return;
    final needed =
        !_pausedForUpdate &&
        _stations.values.any(
          (station) =>
              station.running &&
              (station.androidWatch?.enabled == true || station.pending > 0),
        );
    if (!needed) {
      _androidServiceRequested = false;
      if (_androidServiceRunning && !_androidServiceStopping) {
        _androidServiceStopping = true;
        unawaited(_androidCommand('stopUploadService'));
      }
    } else if (_androidServiceRunning && !_androidServiceConfirmed) {
      _androidServiceConfirmed = true;
      unawaited(_androidCommand('confirmUploadService'));
    } else if (_foreground &&
        !_androidServiceRunning &&
        !_androidServiceRequested) {
      _androidServiceRequested = true;
      unawaited(_androidCommand('startUploadService'));
    }
  }

  Future<void> _androidCommand(String method) async {
    try {
      await androidUploadChannel.invokeMethod<void>(method);
    } on PlatformException {
      // The panel reports whether the native foreground service is running.
    }
  }

  Future<void> _androidServiceEvent(MethodCall call) async {
    if (!mounted || call.method != 'uploadServiceChanged') return;
    final running = call.arguments == true;
    if (running == _androidServiceRunning) return;
    _androidServiceRunning = running;
    _androidServiceConfirmed = false;
    _androidServiceStopping = false;
    _refresh();
    if (!_foreground) _syncAndroidLifecycle();
  }

  void _syncAndroidLifecycle() {
    unawaited(
      _changeStations(() async {
        if (!mounted || _pausedForUpdate) return;
        final resume = _canRun;
        await Future.wait([
          for (final station in _stations.values)
            if (!_operating.contains(station))
              resume ? station.resume() : station.suspend(),
        ]);
      }),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_android) {
      if (state == AppLifecycleState.inactive) return;
      final foreground = state == AppLifecycleState.resumed;
      if (_foreground == foreground) return;
      _foreground = foreground;
      if (foreground) {
        _androidServiceRequested = false;
        _updateAndroidService();
      }
      if (!_androidServiceRunning) _syncAndroidLifecycle();
      return;
    }
    if (!Platform.isIOS) return;
    final foreground = state == AppLifecycleState.resumed;
    if (_foreground == foreground) return;
    _foreground = foreground;
    for (final station in _stations.values) {
      if (_operating.contains(station)) continue;
      unawaited(foreground ? station.resume() : station.suspend());
    }
  }

  @override
  void dispose() {
    widget.session?.stopReporting = null;
    _reporter?.dispose();
    WidgetsBinding.instance.removeObserver(this);
    widget.session?.updateUploads = null;
    if (_android) {
      androidUploadChannel.setMethodCallHandler(null);
      unawaited(_androidCommand('stopUploadService'));
    }
    if (widget.batchClient == null) _batchClient.close();
    for (final station in _stations.values) {
      station.removeListener(_refresh);
      station.dispose();
    }
    super.dispose();
  }

  Future<void> _configure([StationUpload? station]) async {
    if (widget.session?.closingWorkspace == true) return;
    final api = _api;
    if (_configuring || _loading || _error != null || api == null) return;
    _configuring = true;
    try {
      final profile = await showDialog<CosUploadProfile>(
        context: context,
        builder: (_) => CosUploadDialog(api: api, initial: station?.profile),
      );
      if (profile == null || !mounted) return;
      if (station == null && _stations.containsKey(profile.stationId)) {
        await showAppMessage(context, message: '该机位已绑定。请返回机位列表，在「机位操作」中更新密钥。');
        return;
      }
      final account = widget.session?.account;
      if (account != null) {
        final details = await account.stationDetails(profile);
        if (details.scenic.id != widget.session?.scenic?.id) {
          throw const WorkstationAccountError('机位不属于当前工作景区');
        }
      }
      await _store.saveCos(profile);
      await _reloadStations();
    } on WorkstationAccountError catch (error) {
      if (mounted) await showAppMessage(context, message: error.message);
    } catch (_) {
      if (mounted) {
        await showAppMessage(context, message: '无法保存或读取机位配置，请检查系统安全存储权限后重试。');
      }
    } finally {
      _configuring = false;
    }
  }

  String _stationLabel(StationUpload station) =>
      station.name.isEmpty ? '机位 ${station.profile.stationId}' : station.name;

  void _selectStation(StationUpload? station) {
    setState(() => _selected = station);
    widget.onStationDetailChanged?.call(station != null);
  }

  void _forgetStation(String id) {
    final station = _stations.remove(id);
    if (station == null) return;
    if (_selected == station) _selectStation(null);
    station.removeListener(_refresh);
    station.dispose();
  }

  Future<void> _refreshStations() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      final applicationsSynced = await _enrollmentPanel.currentState
          ?.refreshApplications();
      await _reloadStations();
      if (mounted && applicationsSynced == false) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('机位申请同步失败，请在申请记录中查看或重试。')));
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is WorkstationAccountError
              ? error.message
              : '无法刷新机位列表，请重试';
        });
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _manageStation(
    StationUpload station, {
    required bool deleting,
  }) async {
    if (_operating.contains(station)) return;
    setState(() => _operating.add(station));
    final profile = station.profile;
    final api = StationPhotoBatches(
      _batchClient,
      profile,
      station.personnelToken,
    );
    try {
      if (deleting) await station.checkDeletable();
      if (!mounted) return;
      if (station.personnelToken?.call() == null) throw StateError('请先登录工作台');
      StationEdit? edit;
      if (deleting) {
        final agreed = await showAppConfirm(
          context,
          title: '删除上传机位？',
          message:
              '将从整个景区删除「${_stationLabel(station)}」，同时解除打印点绑定。本机收图文件会保留。仅想停止这台电脑上传，请选「从本机移除」。',
          destructive: true,
          action: '删除',
        );
        if (!agreed) return;
      } else {
        edit = await editStationDialog(context, api);
        if (edit == null) return;
      }
      final draft = edit;
      await _changeStations(() async {
        if (!mounted) return;
        final id = profile.stationId;
        if (_stations[id] != station ||
            station.profile.token != profile.token ||
            widget.session?.scenic?.id != profile.scenicId) {
          throw StateError('机位或工作景区已变化，请刷新后重试');
        }
        if (draft != null) {
          await api.editStation(
            expectedName: draft.oldName,
            expectedPointId: draft.oldPointId,
            name: draft.name,
            printPointId: draft.pointId,
          );
          final next = CosUploadProfile.fromJson({
            ...station.profile.toJson(),
            'stationName': draft.name,
          });
          await station.replaceProfile(next, start: false);
        } else {
          await station.checkDeletable();
          await api.deleteStation();
          try {
            await _store.removeCos(profile);
          } catch (_) {
            throw StateError('景区机位已删除，本机凭据清理失败，请刷新机位并检查安全存储权限。');
          } finally {
            if (mounted) _forgetStation(id);
          }
        }
        if (mounted) _refresh();
      });
    } catch (error) {
      if (mounted) {
        await showAppMessage(
          context,
          title: deleting ? '删除机位' : '编辑机位',
          message: error is StateError ? error.message : '请求失败，请刷新机位后重试',
        );
      }
    } finally {
      if (mounted) setState(() => _operating.remove(station));
    }
  }

  Future<void> _removeStation(StationUpload station) async {
    final action = _uploadsOnly ? '本机上传' : '这台电脑上的监听';
    final confirmed = await showAppConfirm(
      context,
      destructive: true,
      title: '从本机移除机位？',
      message:
          '移除「${_stationLabel(station)}」会停止$action。'
          '收图目录、照片和待传队列会保留，后台机位仍可使用。',
      action: '确认移除',
    );
    if (!confirmed || !mounted) return;
    setState(() => _operating.add(station));
    try {
      await _changeStations(() async {
        final id = station.profile.stationId;
        if (!mounted || _stations[id] != station) return;
        final restartOnFailure = station.running;
        if (station.active) {
          await station.suspend();
          if (station.active || station.message != null) {
            throw StateError(station.message ?? '机位尚未停止，请重试');
          }
        }
        try {
          await _store.removeCos(station.profile);
        } catch (_) {
          if (restartOnFailure && mounted && _foreground) {
            await station.resume();
          }
          rethrow;
        }
        if (!mounted) return;
        _forgetStation(id);
        _refresh();
      });
    } catch (error) {
      if (mounted) {
        await showAppMessage(
          context,
          message: error is StateError
              ? error.message
              : '无法移除机位，请检查系统安全存储权限后重试。',
        );
      }
    } finally {
      if (mounted) setState(() => _operating.remove(station));
    }
  }

  Widget _list() {
    final scenicId = widget.session?.scenic?.id;
    final stations =
        _stations.values
            .where(
              (station) =>
                  scenicId == null || station.profile.scenicId == scenicId,
            )
            .toList()
          ..sort(
            (a, b) => (a.profile.stationCode ?? a.profile.stationId).compareTo(
              b.profile.stationCode ?? b.profile.stationId,
            ),
          );
    final api = _api;
    final active = stations.where((station) => station.running).length;
    final uploading = stations.where((station) => station.uploading).length;
    Widget actions(StationUpload station) => Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (!_uploadsOnly) ...[
          TextButton(
            onPressed: _operating.contains(station)
                ? null
                : () => _manageStation(station, deleting: false),
            child: const Text('编辑'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: WorkstationStyle.bad),
            onPressed: _operating.contains(station)
                ? null
                : () => _manageStation(station, deleting: true),
            child: const Text('删除'),
          ),
        ],
        PopupMenuButton<String>(
          tooltip: '机位操作',
          icon: const WorkGlyph(WorkIcon.moreH),
          enabled: !_operating.contains(station),
          position: PopupMenuPosition.under,
          onSelected: (action) {
            switch (action) {
              case 'updateKey':
                unawaited(_configure(station));
              case 'remove':
                unawaited(_removeStation(station));
            }
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'updateKey',
              enabled: !station.busy,
              child: const Text('更新机位密钥'),
            ),
            const PopupMenuItem(value: 'remove', child: Text('从本机移除')),
          ],
        ),
        const WorkGlyph(WorkIcon.chevR),
      ],
    );
    Widget badge(StationUpload station) => StatusTag(
      label: station.running ? '运行中' : '未运行',
      color: station.running ? WorkstationStyle.ok : WorkstationStyle.muted,
      soft: station.running ? WorkstationStyle.okSoft : WorkstationStyle.bg,
    );
    return ListView(
      padding: const EdgeInsets.only(bottom: 8),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              '上传机位',
              style: WorkText.page.copyWith(color: WorkstationStyle.ink),
            ),
            if (api != null)
              TextButton.icon(
                onPressed: _refreshing ? null : _refreshStations,
                icon: const WorkGlyph(WorkIcon.refresh),
                label: Text(_refreshing ? '正在刷新…' : '刷新机位'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (_error case final String error) ...[
          Text(error, style: const TextStyle(color: WorkstationStyle.bad)),
          if (api != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(onPressed: _load, child: const Text('重试读取机位')),
            ),
        ] else if (stations.isEmpty)
          Text(
            _uploadsOnly
                ? '本机还没有绑定机位。申请或绑定后可导入照片。'
                : '这台电脑还没有绑定机位。申请或绑定后可选择收图文件夹。',
          )
        else
          DefaultTextStyle.merge(
            style: WorkText.body.copyWith(color: WorkstationStyle.muted),
            child: Wrap(
              spacing: 18,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('已绑定 ${stations.length} 个机位'),
                if (!_uploadsOnly)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 7,
                    children: [
                      Icon(
                        Icons.circle,
                        size: 9,
                        color: active > 0
                            ? WorkstationStyle.ok
                            : WorkstationStyle.muted,
                      ),
                      Text('$active 个监听中'),
                    ],
                  ),
                Text(
                  '$uploading 个上传中',
                  style: uploading > 0
                      ? const TextStyle(
                          color: WorkstationStyle.brandText,
                          fontWeight: FontWeight.w600,
                        )
                      : null,
                ),
              ],
            ),
          ),
        const SizedBox(height: 16),
        if (api != null && _error == null)
          WorkstationEnrollmentPanel(
            key: _enrollmentPanel,
            api: api,
            store: _store,
            onBound: _reloadStations,
            session: widget.session,
            onManual: _configure,
          ),
        if (scenicId != null &&
            _stations.values.any(
              (station) =>
                  station.active && station.profile.scenicId != scenicId,
            ))
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () async {
                try {
                  await _stopOtherStations();
                } catch (_) {
                  if (mounted) {
                    await showAppMessage(context, message: '无法停止其他景区的监听，请重试。');
                  }
                }
              },
              child: const Text('停止其他景区监听'),
            ),
          ),

        if (stations.isNotEmpty)
          LayoutBuilder(
            builder: (context, bounds) {
              if (_uploadsOnly ||
                  bounds.maxWidth < 820 ||
                  MediaQuery.textScalerOf(context).scale(14) > 17) {
                return Column(
                  children: [
                    for (final station in stations)
                      Padding(
                        key: ValueKey(station.profile.stationId),
                        padding: const EdgeInsets.only(top: 12),
                        child: Material(
                          color: WorkstationStyle.card,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(
                              WorkstationStyle.radius,
                            ),
                            side: const BorderSide(
                              color: WorkstationStyle.line,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 6,
                            ),
                            title: Text(_stationLabel(station)),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const SizedBox(height: 4),
                                badge(station),
                                const SizedBox(height: 4),
                                Text(
                                  [
                                    if (_operating.contains(station))
                                      '正在处理…'
                                    else if (!const {
                                      '监听中',
                                      '已暂停',
                                    }.contains(station.status))
                                      station.status,
                                    '待传 ${station.pending} · 异常 ${station.failures}',
                                    if (station.latestIngested
                                        case final DateTime time)
                                      '最近入库 ${formatWallClock(shanghaiWallClock(time)).substring(0, 16)}',
                                  ].join('  ·  '),
                                ),
                                if (!_uploadsOnly)
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: actions(station),
                                  ),
                              ],
                            ),
                            trailing: _uploadsOnly ? actions(station) : null,
                            onTap: _operating.contains(station)
                                ? null
                                : () => _selectStation(station),
                          ),
                        ),
                      ),
                  ],
                );
              }
              const columns = [29, 12, 8, 8, 20, 27];
              return Padding(
                padding: const EdgeInsets.only(top: 20),
                child: Material(
                  color: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: const BorderSide(color: WorkstationStyle.line),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      const WorkTableRow(
                        header: true,
                        flex: columns,
                        cells: [
                          Text('机位'),
                          Text('状态'),
                          Text('待传'),
                          Text('异常'),
                          Text('最近入库'),
                          Align(
                            alignment: Alignment.centerRight,
                            child: Text('操作'),
                          ),
                        ],
                      ),
                      for (final station in stations)
                        InkWell(
                          key: ValueKey(station.profile.stationId),
                          hoverColor: WorkstationStyle.accentSoft,
                          focusColor: WorkstationStyle.accentSoft,
                          onTap: _operating.contains(station)
                              ? null
                              : () => _selectStation(station),
                          child: WorkTableRow(
                            flex: columns,
                            cells: [
                              Row(
                                spacing: 12,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(10),
                                    decoration: BoxDecoration(
                                      color: WorkstationStyle.accentSoft,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const WorkGlyph(
                                      WorkIcon.camera,
                                      color: WorkstationStyle.accent,
                                      size: 24,
                                    ),
                                  ),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      spacing: 3,
                                      children: [
                                        Text(
                                          _stationLabel(station),
                                          style: WorkText.card,
                                        ),
                                        if (_operating.contains(station))
                                          const Text('正在处理…')
                                        else if (!const {
                                          '监听中',
                                          '已暂停',
                                        }.contains(station.status))
                                          Text(station.status),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: badge(station),
                              ),
                              Text(
                                '${station.pending}',
                                style: WorkText.section,
                              ),
                              Text(
                                '${station.failures}',
                                style: WorkText.section.copyWith(
                                  color: station.failures > 0
                                      ? WorkstationStyle.bad
                                      : null,
                                ),
                              ),
                              Text(switch (station.latestIngested) {
                                final DateTime time => formatWallClock(
                                  shanghaiWallClock(time),
                                ).substring(0, 16),
                                null => '—',
                              }),
                              actions(station),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _body() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final station = _selected;
    return PopScope(
      canPop: !widget.visible || station == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.visible && station != null) {
          _selectStation(null);
        }
      },
      child: IndexedStack(
        index: station == null ? 0 : 1,
        sizing: StackFit.expand,
        children: [
          _list(),
          if (station != null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => _selectStation(null),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      foregroundColor: WorkstationStyle.muted,
                    ),
                    icon: const WorkGlyph(WorkIcon.back, size: 18),
                    label: const Text('返回机位列表'),
                  ),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: _uploadsOnly
                      ? AndroidUploadPanel(
                          key: ValueKey(station.profile.stationId),
                          station: station,
                          batchTimeline: _batchTimeline(station),
                          backgroundUploadRunning: _androidServiceRunning,
                        )
                      : AutoUploadPanel(
                          key: ValueKey(station.profile.stationId),
                          station: station,
                          allowDrop: widget.visible,
                          pointBinding: widget.visible
                              ? UploadPoint(
                                  api: StationPhotoBatches(
                                    _batchClient,
                                    station.profile,
                                    station.personnelToken,
                                  ),
                                  name: station.name,
                                )
                              : null,
                          batchTimeline: _batchTimeline(station),
                        ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _batchTimeline(StationUpload station) {
    return ListenableBuilder(
      listenable: station,
      builder: (context, _) {
        final profile = station.profile;
        final batches = StationPhotoBatches(
          _batchClient,
          profile,
          station.personnelToken,
        );
        var ingested = 0;
        var grouped = 0;
        for (final job in station.uploader.jobs) {
          if (job.state == 'ingested') ingested++;
          if (job.state == 'grouped') grouped++;
        }
        return PhotoBatchTimeline.inline(
          key: ValueKey(profile),
          call: batches.call,
          scenicName: profile.scenicName ?? '当前机位',
          stationId: profile.stationId,
          uploadProgress: (ingested: ingested, grouped: grouped),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: widget.embedded ? Colors.transparent : WorkstationStyle.bg,
    appBar: widget.embedded
        ? null
        : AppBar(
            title: const Text('$appBrandName · 照片传输'),
            actions: [if (_selected == null) const UpdateButton()],
          ),
    body: SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1152),
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              _selected == null ? 20 : 8,
              16,
              24,
            ),
            child: _body(),
          ),
        ),
      ),
    ),
  );
}
