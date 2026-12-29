import 'dart:async';
import 'dart:io';
import 'dart:math' show Random;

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
import '../workstation_channel.dart';
import '../workstation_session.dart';
import '../workstation_storage.dart';
import '../workstation_time.dart';
import 'android_upload_panel.dart';
import 'app_dialogs.dart';
import 'assignment_empty_state.dart';
import 'auto_upload_panel.dart';
import 'point_binding.dart';
import 'station_interval.dart';
import 'design.dart';
import 'update_button.dart';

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
  final _stations = <String, StationUpload>{};
  final _operating = <StationUpload>{};
  final _transferSlots = UploadSlots(3);
  final _preparationSlots = UploadSlots(2);
  late final _batchClient = widget.batchClient ?? http.Client();
  Directory? _support, _inbox;
  UploadFolders? _folders;
  StationUpload? _selected;
  bool _loading = true;
  bool _refreshing = false;
  String? _openingStation;
  final _leases =
      <
        String,
        ({AssignedResource resource, CosUploadProfile profile, Stopwatch age})
      >{};
  List<AssignedResource> _choices = [];
  Timer? _heartbeat;
  WorkstationChannel? get _channel => widget.session?.channel;
  bool _syncPending = false;
  int _assignmentEpoch = 0;
  bool _renewing = false;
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
  bool _resumeAfterPulse = false;

  bool get _uploadsOnly => widget.session?.uploadsOnly == true;
  bool get _android => _uploadsOnly && Platform.isAndroid;
  bool get _canRun => _foreground || (_android && _androidServiceRunning);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.session?.updateUploads = _pauseForUpdate;
    widget.session?.releaseStations = _releaseAll;
    final session = widget.session;
    if (session != null) {
      session.attachRuntime(
        (mode) => runtimeBody(session, _stations.values, mode: mode),
        () {
          if (mounted) unawaited(_renew());
        },
      );
    }
    if (_android) {
      _foreground =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      androidUploadChannel.setMethodCallHandler(_androidServiceEvent);
    }
    unawaited(_load());
    _runtimeActivity();
    _scheduleHeartbeat(first: true);
  }

  void _runtimeActivity() {
    unawaited(
      widget.session?.runtimeActivity(
        foreground: !_android || _foreground,
        active: !_android || _canRun,
      ),
    );
  }

  // 首次握手会立即同步。分散同批启动的后续心跳。
  void _scheduleHeartbeat({bool first = false}) {
    final ms = _channel == null
        ? 15000
        : first
        ? 5000 + Random().nextInt(10001)
        : 13500 + Random().nextInt(3001);
    _heartbeat = Timer(Duration(milliseconds: ms), () {
      if (!mounted) return;
      _scheduleHeartbeat();
      unawaited(_renew());
    });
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
        if (!mounted) return;
        _runtimeActivity();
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
            _ => '无法读取拍摄点配置，请重试',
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
    final account = widget.session?.account;
    final site = widget.session?.scenic?.id;
    if (account != null && site != null) {
      _assignmentEpoch++;
      _choices = await account.assigned(site, 'UPLOAD');
      _assignmentEpoch++;
      if (!mounted) return;
      for (final lease in _leases.values.toList()) {
        if (!_choices.any((r) => r.grant == lease.resource.grant)) {
          _leases.remove(lease.resource.id);
          await _forgetProof(account, lease.resource, lease.profile.token);
        }
      }
      if (_openingStation == null && !_uploadsOnly) {
        if (account.origin?.origin != _api!.origin) {
          throw StateError('工作台服务地址不一致');
        }
        final session = widget.session!;
        final token = session.personnelToken;
        bool current() =>
            mounted &&
            token != null &&
            session.personnelToken == token &&
            session.scenic?.id == site;
        for (final r in _choices) {
          if (!current()) return;
          if (r.unassigned || r.site != site || _leases.containsKey(r.id)) {
            continue;
          }
          final proof = await account.restoreUploadProof(r);
          if (!current()) return;
          if (proof != null) _rememberLease(r, proof);
        }
      }
    }
    final profiles = account == null
        ? await _store.loadStations(_api!)
        : _leases.values.map((l) => l.profile).toList();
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
      if (!savedIds.contains(id)) {
        await _stations[id]?.suspend();
        if (!mounted) return;
        _forgetStation(id);
      }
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
    _runtimeActivity();
    if (!_foreground) _syncAndroidLifecycle();
  }

  void _syncAndroidLifecycle() {
    if (!_canRun) _resumeAfterPulse = true;
    // 在后台未运行上传服务时，占用可能已过期。先校验上一批租约，再恢复待传队列。
    if (_canRun && _resumeAfterPulse) return;
    unawaited(
      _changeStations(() async {
        if (!mounted || _pausedForUpdate) return;
        final resume = _canRun && !_resumeAfterPulse;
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
      _runtimeActivity();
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
    widget.session?.detachRuntime();
    WidgetsBinding.instance.removeObserver(this);
    widget.session?.updateUploads = null;
    widget.session?.releaseStations = null;
    _heartbeat?.cancel();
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

  Future<void> _forgetProof(
    WorkstationAccount account,
    AssignedResource r,
    String proof,
  ) async {
    if (mounted && _uploadsOnly) return;
    try {
      await account.forgetUploadProof(r, proof);
    } catch (_) {
      // 服务端已失效的凭据无法续期，清理失败也不能重启监听。
      if (mounted) widget.session?.report('无法清除本机保存的拍摄点凭据，请检查系统安全存储。');
    }
  }

  void _rememberLease(AssignedResource r, String proof) {
    _leases[r.id] = (
      resource: r,
      profile: CosUploadProfile(
        _api!.origin,
        r.id,
        proof,
        stationName: r.name,
        stationCode: r.code,
        scenicId: r.site,
        scenicName: widget.session!.scenic!.name,
      ),
      age: Stopwatch()..start(),
    );
  }

  Future<void> _connect(AssignedResource r) async {
    final session = widget.session!;
    final account = session.account!;
    if (_openingStation != null ||
        _refreshing ||
        session.closingWorkspace ||
        session.scenic?.id != r.site) {
      return;
    }
    setState(() => _openingStation = r.id);
    final proof = deviceProof();
    try {
      if (account.origin?.origin != _api!.origin) {
        throw StateError('工作台服务地址不一致');
      }
      // 先落盘，即使申请成功后立即热重启也能找回凭据。
      if (!_uploadsOnly) {
        try {
          await account.saveUploadProof(r, proof);
        } on PlatformException {
          throw const WorkstationAccountError('无法保存拍摄点凭据，请检查系统安全存储后重试。');
        }
      }
      if (!mounted ||
          session.closingWorkspace ||
          session.scenic?.id != r.site) {
        await _forgetProof(account, r, proof);
        return;
      }
      await account.connection(r, 'OPEN', proof);
      if (!mounted ||
          session.closingWorkspace ||
          session.scenic?.id != r.site) {
        await account.connection(r, 'RELEASE', proof);
        await _forgetProof(account, r, proof);
        return;
      }
      _rememberLease(r, proof);
      await _reloadStations();
      if (!mounted ||
          !widget.visible ||
          session.closingWorkspace ||
          session.scenic?.id != r.site ||
          _selected != null) {
        return;
      }
      final station = _stations[r.id];
      if (station == null || station.profile.token != proof) {
        throw const WorkstationAccountError('拍摄点分配已变更，请刷新拍摄点');
      }
      _selectStation(station);
    } catch (e) {
      if (_leases[r.id]?.profile.token == proof) {
        _leases.remove(r.id);
        try {
          await account.connection(r, 'RELEASE', proof);
        } catch (_) {
          /* 服务端限时回收。 */
        }
        await _forgetProof(account, r, proof);
      } else if (e is WorkstationAccountError && !e.temporarilyUnavailable) {
        await _forgetProof(account, r, proof);
      }
      if (mounted) {
        await showAppMessage(
          context,
          message: e is WorkstationAccountError ? e.message : '无法进入拍摄点，请刷新重试',
        );
      }
    } finally {
      if (mounted) setState(() => _openingStation = null);
    }
  }

  Future<void> _renew() async {
    final session = widget.session;
    if (!mounted ||
        session == null ||
        session.personnelToken == null ||
        (_android && !_canRun)) {
      return;
    }
    if (_renewing) {
      _syncPending = true;
      return;
    }
    final channel = _channel;
    final account = session.account!;
    final epoch = _assignmentEpoch;
    final leases = _leases.values.toList();
    if (channel == null && leases.isEmpty) return;
    _renewing = true;
    try {
      PulseResult? snapshot;
      Object? failure;
      if (channel != null) {
        try {
          snapshot = await channel.pulse([
            for (final lease in leases)
              {
                'id': lease.resource.id,
                'grantId': lease.resource.grant,
                'proof': lease.profile.token,
              },
          ]);
        } catch (error) {
          failure = error;
        }
        if (!mounted ||
            session.personnelToken == null ||
            channel != _channel ||
            session.scenic?.id != channel.site) {
          return;
        }
      }
      final renewed = snapshot?.renewed;
      bool retryRenewal = false;
      await Future.wait(
        leases.map((lease) async {
          final r = lease.resource;
          if (_leases[r.id]?.profile.token != lease.profile.token) return;
          try {
            if (failure != null) throw failure;
            if (renewed == null) {
              // 滚动升级期间的旧服务仍使用原有单个拍摄点协议。
              await account.connection(r, 'RENEW', lease.profile.token);
            } else if (!renewed.contains(r.id)) {
              throw const WorkstationAccountError('拍摄点占用已失效');
            }
            lease.age.reset();
          } catch (error) {
            if (!mounted ||
                _leases[r.id]?.profile.token != lease.profile.token) {
              return;
            }
            if (lease.age.elapsed.inSeconds < 85 &&
                (error is! WorkstationAccountError ||
                    error.temporarilyUnavailable)) {
              retryRenewal = true;
              return;
            }
            await _changeStations(() async {
              if (!mounted ||
                  _leases[r.id]?.profile.token != lease.profile.token) {
                return;
              }
              _leases.remove(r.id);
              await _stations[r.id]?.suspend();
              await _forgetProof(account, r, lease.profile.token);
              if (!mounted) return;
              _forgetStation(r.id);
              _refresh();
              session.report('${r.title} 的占用已失效。请核对待传照片后重新进入拍摄点。');
            });
          }
        }),
      );
      if (!mounted ||
          snapshot == null ||
          session.personnelToken == null ||
          channel == null ||
          channel != _channel ||
          session.scenic?.id != channel.site) {
        return;
      }
      if (_android && _resumeAfterPulse) {
        if (retryRenewal || !_canRun) return;
        _resumeAfterPulse = false;
        _syncAndroidLifecycle();
      }
      session.runtimeSynced(channel);
      final items = snapshot.items;
      if (items == null) return;
      if (!_uploadsOnly) {
        final points = items.where((r) => r.kind == 'PRINT').toList();
        if (!_sameAssignments(session.printAssignments.value, points)) {
          session.printAssignments.value = points;
        }
      }
      final uploads = items.where((r) => r.kind == 'UPLOAD').toList();
      if (epoch != _assignmentEpoch ||
          _refreshing ||
          _openingStation != null ||
          _loading) {
        // 本次列表没有应用到界面，下一次心跳仍需全量同步。
        channel.invalidateAssignments();
      } else if (!_sameAssignments(_choices, uploads)) {
        setState(() => _choices = uploads);
      }
    } finally {
      _renewing = false;
      if (_syncPending && mounted) {
        _syncPending = false;
        unawaited(_renew());
      }
    }
  }

  bool _sameAssignments(
    List<AssignedResource>? old,
    List<AssignedResource> next,
  ) {
    if (old == null || old.length != next.length) return false;
    for (var i = 0; i < next.length; i++) {
      final a = old[i], b = next[i];
      if (a.site != b.site ||
          a.grant != b.grant ||
          a.id != b.id ||
          a.name != b.name ||
          a.code != b.code ||
          a.photographer != b.photographer ||
          a.occupied != b.occupied ||
          a.printPointId != b.printPointId) {
        return false;
      }
    }
    return true;
  }

  Future<void> _releaseAll() async {
    final account = widget.session?.account;
    final leases = _leases.values.toList();
    _leases.clear();
    if (account == null) return;
    await Future.wait(
      leases.map((lease) async {
        try {
          await account
              .connection(lease.resource, 'RELEASE', lease.profile.token)
              .timeout(const Duration(seconds: 5));
        } catch (_) {
          /* 退出时断网，服务端将在最后一次续租的90秒后释放。 */
        }
        await _forgetProof(account, lease.resource, lease.profile.token);
      }),
    );
  }

  String _stationLabel(StationUpload station) =>
      station.name.isEmpty ? '拍摄点 ${station.profile.stationId}' : station.name;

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
      await _reloadStations();
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is WorkstationAccountError
              ? error.message
              : '无法刷新拍摄点列表，请重试';
        });
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _removeStation(StationUpload station) async {
    final action = _uploadsOnly ? '本机上传' : '这台电脑上的监听';
    final confirmed = await showAppConfirm(
      context,
      destructive: true,
      title: '释放拍摄点？',
      message:
          '移除「${_stationLabel(station)}」会停止$action。'
          '收图目录、照片和待传队列会保留，后台拍摄点仍可使用。',
      action: '确认释放',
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
            throw StateError(station.message ?? '拍摄点尚未停止，请重试');
          }
        }
        try {
          final lease = _leases[id];
          if (lease != null) {
            await widget.session!.account!.connection(
              lease.resource,
              'RELEASE',
              lease.profile.token,
            );
            _leases.remove(id);
            _assignmentEpoch++;
            await _forgetProof(
              widget.session!.account!,
              lease.resource,
              lease.profile.token,
            );
          } else {
            await _store.removeCos(station.profile);
          }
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
              : '无法移除拍摄点，请检查系统安全存储权限后重试。',
        );
      }
    } finally {
      if (mounted) setState(() => _operating.remove(station));
    }
  }

  Widget _list() {
    final scenicId = widget.session?.scenic?.id;
    final stations = _stations.values
        .where(
          (station) => scenicId == null || station.profile.scenicId == scenicId,
        )
        .toList();
    final api = _api;
    final available = [
      if (api != null && _error == null)
        for (final r in _choices)
          if (r.site == scenicId && !_leases.containsKey(r.id)) r,
    ];
    final byId = {
      for (final r in _choices)
        if (r.site == scenicId) r.id: r,
    };
    final rows = [
      for (final station in stations)
        (
          id: station.profile.stationId,
          code: station.profile.stationCode ?? station.profile.stationId,
          title: _stationLabel(station),
          station: station,
          occupied: false,
          onTap: _operating.contains(station)
              ? null
              : () => _selectStation(station),
        ),
      if (!_uploadsOnly)
        for (final r in available)
          (
            id: r.id,
            code: r.code,
            title: r.title,
            station: null,
            occupied: r.occupied,
            onTap: !r.unassigned && _openingStation == null && !_refreshing
                ? () {
                    unawaited(_connect(r));
                  }
                : null,
          ),
    ]..sort((a, b) => a.code.compareTo(b.code));
    final unassigned =
        api != null &&
        widget.session?.account != null &&
        scenicId != null &&
        stations.isEmpty &&
        _choices.isEmpty &&
        _error == null;
    final active = stations.where((station) => station.running).length;
    final uploading = stations.where((station) => station.uploading).length;
    Widget actions(StationUpload station) => Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        PopupMenuButton<String>(
          tooltip: '拍摄点操作',
          icon: const WorkGlyph(WorkIcon.moreH),
          enabled: !_operating.contains(station),
          position: PopupMenuPosition.under,
          onSelected: (action) {
            switch (action) {
              case 'remove':
                unawaited(_removeStation(station));
            }
          },
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'remove', child: Text('释放拍摄点')),
          ],
        ),
        const WorkGlyph(WorkIcon.chevR),
      ],
    );
    Widget badge(String id, StationUpload? station, bool occupied) {
      if (station == null) {
        if (byId[id]?.unassigned == true) {
          return StatusTag(
            label: '未分配',
            color: WorkstationStyle.muted,
            soft: WorkstationStyle.bg,
          );
        }
        final opening = _openingStation == id;
        return StatusTag(
          label: opening
              ? '进入中'
              : occupied
              ? '占用中'
              : '待连接',
          color: occupied && !opening
              ? WorkstationStyle.warn
              : WorkstationStyle.muted,
          soft: occupied && !opening
              ? WorkstationStyle.warnSoft
              : WorkstationStyle.bg,
        );
      }
      return StatusTag(
        label: station.running ? '运行中' : '未运行',
        color: station.running ? WorkstationStyle.ok : WorkstationStyle.muted,
        soft: station.running ? WorkstationStyle.okSoft : WorkstationStyle.bg,
      );
    }

    return ListView(
      padding: const EdgeInsets.only(bottom: 8),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              '拍摄点',
              style: WorkText.page.copyWith(color: WorkstationStyle.ink),
            ),
            if (api != null && !unassigned)
              TextButton.icon(
                onPressed: _refreshing || _openingStation != null
                    ? null
                    : _refreshStations,
                icon: const WorkGlyph(WorkIcon.refresh),
                label: Text(_refreshing ? '正在刷新…' : '刷新拍摄点'),
              ),
          ],
        ),
        SizedBox(height: unassigned ? 20 : 8),
        if (_error case final String error) ...[
          Text(error, style: const TextStyle(color: WorkstationStyle.bad)),
          if (api != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(onPressed: _load, child: const Text('重试读取拍摄点')),
            ),
        ] else if (unassigned)
          AssignmentEmptyState(
            printing: false,
            onRefresh: _refreshing ? null : _refreshStations,
          )
        else if (rows.isEmpty)
          Text(_choices.isEmpty ? '本机暂无拍摄点' : '已分配 ${_choices.length} 个拍摄点')
        else
          DefaultTextStyle.merge(
            style: WorkText.body.copyWith(color: WorkstationStyle.muted),
            child: Wrap(
              spacing: 18,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('已绑定 ${stations.length} 个拍摄点'),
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
        if (_uploadsOnly)
          for (final r in available)
            Card(
              child: ListTile(
                title: Text(r.title),
                subtitle: r.unassigned
                    ? const Text('请先分配摄影师')
                    : _openingStation == r.id
                    ? const Text('正在进入…')
                    : r.occupied
                    ? const Text('占用中，点击重试')
                    : null,
                trailing: const WorkGlyph(WorkIcon.chevR),
                enabled:
                    !r.unassigned && _openingStation == null && !_refreshing,
                onTap: r.unassigned ? null : () => _connect(r),
              ),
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

        if (rows.isNotEmpty)
          LayoutBuilder(
            builder: (context, bounds) {
              if (_uploadsOnly ||
                  bounds.maxWidth < 820 ||
                  MediaQuery.textScalerOf(context).scale(14) > 17) {
                return Column(
                  children: [
                    for (final (
                          :id,
                          :title,
                          :station,
                          :occupied,
                          :onTap,
                          code: _,
                        )
                        in rows)
                      Padding(
                        key: ValueKey(id),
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
                            title: Text(title),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const SizedBox(height: 4),
                                badge(id, station, occupied),
                                if (byId[id]?.photographer case final name?)
                                  Text('摄影师 · $name'),
                                const SizedBox(height: 4),
                                if (station == null)
                                  Text(
                                    byId[id]?.unassigned == true
                                        ? '请先分配摄影师'
                                        : occupied && _openingStation != id
                                        ? '点击重试'
                                        : '待传 — · 异常 — · 最近入库 —',
                                  )
                                else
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
                                if (!_uploadsOnly && station != null)
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: actions(station),
                                  ),
                              ],
                            ),
                            trailing: byId[id]?.unassigned == true
                                ? null
                                : station == null
                                ? const WorkGlyph(WorkIcon.chevR)
                                : _uploadsOnly
                                ? actions(station)
                                : null,
                            onTap: onTap,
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
                          Text('拍摄点'),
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
                      for (final (
                            :id,
                            :title,
                            :station,
                            :occupied,
                            :onTap,
                            code: _,
                          )
                          in rows)
                        InkWell(
                          key: ValueKey(id),
                          hoverColor: WorkstationStyle.accentSoft,
                          focusColor: WorkstationStyle.accentSoft,
                          onTap: onTap,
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
                                        Text(title, style: WorkText.card),
                                        if (byId[id]?.photographer
                                            case final name?)
                                          Text('摄影师 · $name'),
                                        if (station != null &&
                                            _operating.contains(station))
                                          const Text('正在处理…')
                                        else if (station != null &&
                                            !const {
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
                                child: badge(id, station, occupied),
                              ),
                              Text(
                                station?.pending.toString() ?? '—',
                                style: WorkText.section,
                              ),
                              Text(
                                station?.failures.toString() ?? '—',
                                style: WorkText.section.copyWith(
                                  color: station != null && station.failures > 0
                                      ? WorkstationStyle.bad
                                      : null,
                                ),
                              ),
                              Text(switch (station?.latestIngested) {
                                final DateTime time => formatWallClock(
                                  shanghaiWallClock(time),
                                ).substring(0, 16),
                                null => '—',
                              }),
                              if (station != null)
                                actions(station)
                              else if (byId[id]?.unassigned == true)
                                const Align(
                                  alignment: Alignment.centerRight,
                                  child: Text('请先分配摄影师'),
                                )
                              else
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  children: [
                                    if (occupied && _openingStation != id)
                                      const Text('点击重试'),
                                    const WorkGlyph(WorkIcon.chevR),
                                  ],
                                ),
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
                    label: const Text('返回拍摄点列表'),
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
                          intervalControl: widget.visible
                              ? StationInterval(
                                  name: station.name,
                                  api: StationPhotoBatches(
                                    _batchClient,
                                    station.profile,
                                    station.personnelToken,
                                  ),
                                )
                              : null,
                          pointBinding: widget.visible
                              ? UploadPoint(
                                  key: ValueKey(
                                    _choices
                                        .where(
                                          (r) =>
                                              r.id == station.profile.stationId,
                                        )
                                        .firstOrNull
                                        ?.printPointId,
                                  ),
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
          scenicName: profile.scenicName ?? '当前拍摄点',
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
