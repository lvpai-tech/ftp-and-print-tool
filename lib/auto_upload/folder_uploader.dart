import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../transfer.dart';
import '../manual_batch/card_decoder.dart';
import '../photo_normalizer.dart';
import 'automatic_card_ocr.dart';
import 'cos_upload.dart';
import 'journal.dart';
import 'upload_slots.dart';

class AutoJob {
  final String id, source, relative, signature, digest, snapshot;
  final bool normalized;
  // 仅复用本次监听期间正常完成的预扫，旧队列或重启后仍按原流程识别。
  final bool barcodeNotFound;
  final String? captureTime;
  bool printedCardScanned;
  String? printedCardMark;
  bool printedCardUnavailable;
  bool? detectedCardPhoto;
  String state;
  String error;
  int attempts;
  DateTime nextAttempt;
  DateTime? ingestedAt;
  double progress = 0;
  AutoJob({
    required this.id,
    required this.source,
    required this.relative,
    required this.signature,
    required this.digest,
    required this.snapshot,
    this.normalized = false,
    this.barcodeNotFound = false,
    this.captureTime,
    this.printedCardScanned = false,
    this.printedCardMark,
    this.printedCardUnavailable = false,
    this.detectedCardPhoto,
    this.state = 'pending',
    this.error = '',
    this.attempts = 0,
    this.ingestedAt,
    DateTime? nextAttempt,
  }) : nextAttempt = nextAttempt ?? DateTime.fromMillisecondsSinceEpoch(0);
  Map<String, dynamic> toJson() => {
    'type': 'job',
    'id': id,
    'source': source,
    'relative': relative,
    'signature': signature,
    'digest': digest,
    'snapshot': snapshot,
    if (normalized) 'normalized': true,
    if (captureTime != null) 'captureTime': captureTime,
    if (printedCardScanned) 'printedCardScanned': true,
    if (printedCardMark != null) 'printedCardMark': printedCardMark,
    if (printedCardUnavailable) 'printedCardUnavailable': true,
    'detectedCardPhoto': ?detectedCardPhoto,
    'state': state,
    'error': error,
    'attempts': attempts,
    'nextAttempt': nextAttempt.millisecondsSinceEpoch,
    if (ingestedAt != null) 'ingestedAt': ingestedAt!.millisecondsSinceEpoch,
  };
  factory AutoJob.fromJson(Map<String, dynamic> v) => AutoJob(
    id: v['id'] as String,
    source: v['source'] as String,
    relative: v['relative'] as String,
    signature: v['signature'] as String,
    digest: v['digest'] as String,
    snapshot: v['snapshot'] as String,
    normalized: v['normalized'] == true,
    captureTime: v['captureTime'] as String?,
    printedCardScanned: v['printedCardScanned'] == true,
    printedCardMark: v['printedCardMark'] as String?,
    printedCardUnavailable: v['printedCardUnavailable'] == true,
    detectedCardPhoto: v['detectedCardPhoto'] as bool?,
    state: v['state'] as String,
    error: v['error'] as String,
    attempts: v['attempts'] as int,
    nextAttempt: DateTime.fromMillisecondsSinceEpoch(v['nextAttempt'] as int),
    ingestedAt: switch (v['ingestedAt']) {
      final int value => DateTime.fromMillisecondsSinceEpoch(value),
      _ => null,
    },
  );

  Future<Uint8List> readPhotoForReview() async {
    for (final path in [snapshot, source]) {
      try {
        final bytes = await File(path).readAsBytes();
        final expected = digest;
        if (path == source && needsPhotoTranscode(path)) {
          if (sha256.convert(bytes).toString() == expected) return bytes;
          final jpeg = await normalizedCameraPhoto(bytes, path);
          if (sha256.convert(jpeg).toString() == expected) return jpeg;
          break;
        }
        final verified = await compute(_verifiedPhoto, (
          bytes,
          expected,
          source,
        ));
        if (verified != null) return verified;
      } on FileSystemException {
        // The uploaded snapshot can be cleaned up while this row is open.
      }
    }
    throw StateError('队列照片已移走或内容已变化，请重新选择原图');
  }

  Future<Uint8List?> readNormalizedThumbnail() async {
    final codec = await ui.instantiateImageCodec(
      await readPhotoForReview(),
      targetWidth: 144,
      allowUpscaling: false,
    );
    try {
      final frame = await codec.getNextFrame();
      try {
        final png = await frame.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        return png?.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }
}

Uint8List? _verifiedPhoto((Uint8List, String, String) request) {
  final (bytes, expected, source) = request;
  if (sha256.convert(bytes).toString() == expected) return bytes;
  try {
    final normalized = normalizeJpegPrimary(bytes, sourcePath: source);
    if (sha256.convert(normalized).toString() == expected) return normalized;
  } on StateError {
    // Older queue entries used the first frame without reading the MP Index.
  }
  try {
    final first = normalizeJpegPrimary(bytes, legacyFirstImage: true);
    if (sha256.convert(first).toString() == expected) return first;
  } on StateError {
    // The source may have been replaced with an incomplete image.
  }
  return null;
}

class _Observation {
  final String signature;
  final DateTime since;
  String? noBarcodeDigest;
  _Observation(this.signature, this.since);
}

/// 事件触发和定时补扫并用；扫描、落盘及上传各自串行，上传不阻塞新图发现。
class FolderUploader extends ChangeNotifier {
  static const manualImportPrefix = 'lvpai-import-';
  static const importStagingPrefix = '.$manualImportPrefix';
  static const listeningMessage = '正在监听 · 文件稳定后自动上传';
  final Directory storage;
  final Duration scanInterval, stableFor, retryDelay;
  final UploadSlots? transferSlots;
  final UploadSlots? preparationSlots;
  final Map<String, AutoJob> _jobs = {};
  List<AutoJob>? _jobSnapshot;
  final Map<String, AutoJob> _cosJobsByDigest = {};
  final Map<String, String> _seen = {}, _ignored = {};
  final Map<String, _Observation> _observations = {};
  final Map<String, DateTime> _missingSince = {};
  // Singletons have a known position. Larger groups wait for an operator's order.
  final List<List<String>> _waiting = [];
  final Set<String> _fileEvents = {};
  final Set<String> _changedFiles = {};
  String? _confirmedSource;
  String? _discardingSource;
  final Map<String, String> issues = {};
  QueueJournal? _journal;
  StreamSubscription<FileSystemEvent>? _events;
  Timer? _timer, _debounce, _progressTimer;
  ServerProfile? _profile;
  CosUpload? _cos;
  bool _authorizationPaused = false;
  Directory? _root;
  int? _selectionId;
  Future<bool> Function()? _checkFolder;
  Future<void>? _scanTask, _pumpTask, _noticeTask;
  final Map<String, String> _noticeBaseline = {}, _noticeChecked = {};
  final _noticePending = <String, ({String signature, String? requestId})>{};
  static const _noticeFailed = '结束照上传状态上报失败，稍后重试';
  static const _copyFailed = '照片不可读取或磁盘写入失败，等待重试';
  final Map<String, String> _legacyNoticeSignatures = {};
  final Set<String> _reportedEndingRequests = {};
  final Map<String, String> _duplicateSources = {};
  final Set<String> _manualSources = {};
  final _repeatUploads = <String, ({String digest, String requestId})>{};
  ({String source, String signature, String digest})? _duplicateReview;
  bool _reviewExistingDuplicates = false;
  int _skippedDuplicates = 0;
  final Map<String, DateTime> _noticeRetryAt = {};
  final Map<String, String> noticeIssues = {};
  bool _noticeInitialized = false;
  bool running = false, stopping = false, _initialized = false, _closed = false;
  bool _recursive = true, _includeExisting = false;
  String message = '选择接收相机照片的文件夹，点击开始监听';
  String watcherNotice = '';
  String? fatalError;
  bool get authorizationPaused => _authorizationPaused;
  bool get requiresStop => running || stopping || _journal != null;
  bool _directoryReadable = false;
  bool get directoryReadable => running && _directoryReadable;
  bool get canFinishMigration => directoryReadable && queueDrained;
  bool get queueDrained =>
      _waiting.isEmpty &&
      _noticePending.isEmpty &&
      issues.isEmpty &&
      _jobs.values.every(
        (job) => const {'done', 'ingested', 'grouped'}.contains(job.state),
      );
  DateTime? get latestIngested {
    DateTime? latest;
    for (final job in _jobs.values) {
      final time = job.ingestedAt;
      if (time != null && (latest == null || time.isAfter(latest))) {
        latest = time;
      }
    }
    return latest;
  }

  // 只固定顺序，任务对象仍反映实时进度。异步上传期间新增的任务留给下一轮。
  List<AutoJob> get jobs => _jobSnapshot ??= UnmodifiableListView(
    _jobs.values.toList(growable: false).reversed,
  );

  void _recordJob(AutoJob job) {
    _jobs[job.id] = job;
    _jobSnapshot = null;
  }

  /// 监控只需汇总量，避免反复复制和反转整个历史队列。
  ({int pending, int failed, bool uploading, DateTime? latest})
  get runtimeCounts {
    var pending = settling;
    var failed = 0;
    var uploading = false;
    DateTime? latest;
    for (final job in _jobs.values) {
      if (job.state == 'failed') failed++;
      if (job.state == 'uploading') uploading = true;
      if (const {'pending', 'uploading', 'accepted'}.contains(job.state)) {
        pending++;
      }
      final time = job.ingestedAt;
      if (time != null && (latest == null || time.isAfter(latest))) {
        latest = time;
      }
    }
    return (
      pending: pending,
      failed: failed,
      uploading: uploading,
      latest: latest,
    );
  }

  int get settling => _cos == null
      ? _observations.length
      : _waiting.fold(0, (count, group) => count + group.length);
  Map<String, String?> get waitingSources {
    final sources = _cos == null
        ? _observations.keys
        : _waiting.expand((group) => group);
    return Map.unmodifiable({
      for (final source in sources) source: _observations[source]?.signature,
    });
  }

  List<String> get sourcesNeedingOrder =>
      _waiting.isNotEmpty && _waiting.first.length > 1
      ? List.unmodifiable(_waiting.first)
      : const [];

  bool get confirmingNextSource => running && _confirmedSource != null;
  String? get duplicateReviewSource => _duplicateReview?.source;
  int get skippedDuplicates => _skippedDuplicates;

  String? get orderWaitMessage {
    if (_cos == null) return null;
    for (final job in _jobs.values) {
      final reason = switch (job.state) {
        'accepted' => '等待服务端入库，后续照片暂缓上传',
        'failed' => '上传或入库失败，重试后继续上传后续照片',
        'pending' when job.attempts > 0 => '等待重试，后续照片暂缓上传',
        _ => null,
      };
      if (reason != null) return '${job.relative}：$reason';
      if (job.state == 'pending' || job.state == 'uploading') return null;
    }
    if (_waiting.isEmpty || _waiting.first.length > 1) return null;
    final source = _waiting.first.single;
    final reason = issues[source] ?? '等待文件写完，后续照片暂缓上传';
    return '${p.relative(source, from: _root!.path)}：$reason';
  }

  FolderUploader({
    required this.storage,
    this.transferSlots,
    this.preparationSlots,
    this.scanInterval = const Duration(seconds: 2),
    this.stableFor = const Duration(seconds: 3),
    this.retryDelay = const Duration(seconds: 5),
  });

  static Future<bool> _validateLegacyFtpImage(File file) async {
    final input = await file.open();
    try {
      final length = await input.length();
      if (length < 16) return false;
      final head = await input.read(8);
      await input.setPosition(length - 12);
      final tail = await input.read(12);
      final jpeg =
          head[0] == 0xff &&
          head[1] == 0xd8 &&
          head[2] == 0xff &&
          tail[10] == 0xff &&
          tail[11] == 0xd9;
      final png =
          listEquals(head, [137, 80, 78, 71, 13, 10, 26, 10]) &&
          listEquals(tail, [0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]);
      if (!jpeg && !png) return false;
    } finally {
      await input.close();
    }
    final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final codec = await descriptor.instantiateCodec(
          targetWidth: 64,
          targetHeight: 64,
        );
        try {
          final frame = await codec.getNextFrame();
          frame.image.dispose();
          return true;
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  void _notify() {
    _cancelProgressNotification();
    if (!_closed) notifyListeners();
  }

  void _cancelProgressNotification() {
    _progressTimer?.cancel();
    _progressTimer = null;
  }

  String _signature(FileStat s) =>
      '${s.size}:${s.modified.microsecondsSinceEpoch}';
  static String _hash(String value) =>
      sha256.convert(utf8.encode(value)).toString();

  // Keep the last stage visible even if the VM exits before async writes drain.
  static final _debugDir = kDebugMode && Platform.isWindows
      ? Platform.environment['LVPAI_DEBUG_DIR']
      : null;

  static void _trace(String source, String stage, [Object? error]) {
    if (!kDebugMode || _debugDir == null || _debugDir!.isEmpty) return;
    try {
      final key = _hash('$_debugDir:$source').substring(0, 12);
      final failure = error == null ? '' : ' error=${error.runtimeType}';
      File(p.join(_debugDir!, 'upload.log')).writeAsStringSync(
        '${DateTime.now().toUtc().toIso8601String()} photo=$key $stage$failure\n',
        mode: FileMode.append,
      );
    } on FileSystemException {
      debugPrint('无法写入本次上传诊断日志');
    }
  }

  bool _isPhoto(String path) {
    if (p
        .split(p.relative(path, from: _root!.path))
        .any((part) => part.startsWith(importStagingPrefix))) {
      return false;
    }
    final extension = p.extension(path).toLowerCase();
    return cameraPhotoExtensions.any((type) => extension == '.$type');
  }

  void _prioritizeSource(String source, {bool reviewDuplicates = false}) {
    if (reviewDuplicates) _manualSources.addAll(_waiting.first);
    _waiting.first.remove(source);
    _waiting.insert(0, [source]);
    if (_waiting[1].isEmpty) _waiting.removeAt(1);
  }

  void _resolveSource(String source) {
    if (_waiting.isEmpty || !_waiting.first.remove(source)) return;
    if (_waiting.first.isEmpty) _waiting.removeAt(0);
    _clearDuplicateReview(source);
  }

  void _clearDuplicateReview(String source) {
    _manualSources.remove(source);
    _repeatUploads.remove(source);
    if (_duplicateReview?.source == source) _duplicateReview = null;
  }

  void _discardSource(String source, String? signature) {
    final index = _waiting.indexWhere((group) => group.contains(source));
    if (index >= 0) {
      final group = _waiting[index];
      group.remove(source);
      if (group.isEmpty) _waiting.removeAt(index);
    }
    if (signature != null) _seen[source] = signature;
    _observations.remove(source);
    _duplicateSources.remove(source);
    _clearDuplicateReview(source);
    _missingSince.remove(source);
    issues.remove(source);
    if (signature == null) {
      _noticePending.remove(source);
      _noticeRetryAt.remove(source);
      noticeIssues.remove(source);
    }
  }

  Future<void> discardWaitingSource(String source, String? signature) async {
    // Reserve the scan slot before validating or writing the discard event.
    while (_scanTask != null) {
      await _scanTask;
    }
    if (!running ||
        _cos == null ||
        source == _confirmedSource ||
        !_waiting.any((group) => group.contains(source))) {
      throw StateError('照片已离开待准备队列，请刷新后核对。');
    }
    _discardingSource = source;
    final discard = _persistDiscard(source, signature);
    final scanSlot = discard
        .then<void>((_) {}, onError: (Object _) {})
        .whenComplete(() {
          _scanTask = null;
          _discardingSource = null;
        });
    _scanTask = scanSlot;
    try {
      await discard;
    } finally {
      await scanSlot;
    }
    _notify();
    _tick();
  }

  Future<void> _persistDiscard(String source, String? signature) async {
    if (signature == null) await _noticeTask;
    final stat = await File(source).stat();
    final current = stat.type == FileSystemEntityType.file
        ? _signature(stat)
        : null;
    if (current != signature) throw StateError('文件有变化，请核对最新缩略图后再移除。');
    await _recordDiscard(source, signature);
  }

  Future<void> _recordDiscard(
    String source,
    String? signature, {
    bool duplicate = false,
  }) async {
    await _append({
      'type': 'discardSource',
      'source': source,
      'signature': signature,
      if (duplicate) 'duplicate': true,
    });
    if (duplicate) _skippedDuplicates++;
    _discardSource(source, signature);
  }

  Future<void> resolveDuplicate(String source, {required bool upload}) async {
    while (_scanTask != null) {
      await _scanTask;
    }
    final review = _duplicateReview;
    if (!running || review == null || review.source != source) {
      throw StateError('照片已离开重复确认队列，请刷新后核对。');
    }
    final decision = () async {
      final stat = await File(source).stat();
      if (stat.type != FileSystemEntityType.file ||
          _signature(stat) != review.signature) {
        _duplicateReview = null;
        throw StateError('照片已变化，请核对重新检测的结果。');
      }
      if (!upload) {
        await _recordDiscard(source, review.signature, duplicate: true);
        return;
      }
      final random = Random.secure();
      final requestId = _hash(
        List.generate(32, (_) => random.nextInt(256)).join(','),
      );
      await _append({
        'type': 'repeatUpload',
        'source': source,
        'digest': review.digest,
        'requestId': requestId,
      });
      _repeatUploads[source] = (digest: review.digest, requestId: requestId);
      _duplicateReview = null;
    }();
    final scanSlot = decision
        .then<void>((_) {}, onError: (Object _) {})
        .whenComplete(() => _scanTask = null);
    _scanTask = scanSlot;
    try {
      await decision;
    } finally {
      await scanSlot;
      _notify();
      _tick();
    }
  }

  void confirmNextSource(String source) {
    if (running &&
        _confirmedSource == null &&
        source != _discardingSource &&
        sourcesNeedingOrder.contains(source)) {
      _confirmedSource = source;
      _notify();
      _tick();
    }
  }

  Future<void> _append(Map<String, dynamic> event) async {
    try {
      await _journal!.append(event);
    } catch (_) {
      _fail();
      throw const _PersistenceFailure();
    }
  }

  Future<void> start(
    Directory root,
    ServerProfile? profile, {
    CosUploadProfile? cosProfile,
    String? Function()? personnelToken,
    bool recursive = true,
    bool includeExisting = false,
    bool reviewExistingDuplicates = false,
    bool watchFileEvents = true,
    int? selectionId,
    bool recoverOriginal = false,
    Future<bool> Function()? checkFolder,
  }) async {
    if (running || stopping || _journal != null) throw StateError('请先停止当前监听');
    if (!Platform.isWindows &&
        !Platform.isMacOS &&
        !Platform.isLinux &&
        !Platform.isIOS &&
        !(Platform.isAndroid && !watchFileEvents && cosProfile != null)) {
      throw StateError('当前平台不支持目录监听');
    }
    if ((profile == null) == (cosProfile == null)) {
      throw StateError('请选择一个自动上传通道');
    }
    final absolute = Directory(await root.resolveSymbolicLinks());
    if (p.isWithin(absolute.path, storage.absolute.path) ||
        p.equals(absolute.path, storage.absolute.path)) {
      throw StateError('监听目录不能包含应用待传区');
    }
    _root = absolute;
    _selectionId = selectionId;
    _checkFolder = checkFolder;
    _profile = profile;
    _authorizationPaused = false;
    _directoryReadable = false;
    _cos = cosProfile == null
        ? null
        : CosUpload(cosProfile, personnelToken: personnelToken);
    _recursive = recursive;
    _includeExisting = includeExisting;
    _reviewExistingDuplicates = includeExisting && reviewExistingDuplicates;
    _resetQueue();
    final key = cosProfile != null
        ? _cosQueueKey(absolute.path, cosProfile)
        : _hash(
            '${absolute.path}\u0000${profile!.host.toLowerCase()}\u0000'
            '${profile.port}\u0000${profile.user}\u0000${profile.directory}',
          );
    final journal = QueueJournal(_queueFile(key));
    await _startQueue(
      absolute,
      journal,
      recursive,
      watchFileEvents,
      recoverOriginal,
    );
  }

  void clearView() {
    if (requiresStop) throw StateError('请先停止当前监听');
    _resetQueue();
    message = '确认相机导出目录后，点击开始监听';
    watcherNotice = '';
    _notify();
  }

  void _resetQueue() {
    _jobs.clear();
    _jobSnapshot = null;
    _clearBaseline();
    _cosJobsByDigest.clear();
    _observations.clear();
    _missingSince.clear();
    _noticePending.clear();
    _reportedEndingRequests.clear();
    _duplicateSources.clear();
    _manualSources.clear();
    _repeatUploads.clear();
    _duplicateReview = null;
    _skippedDuplicates = 0;
    _noticeRetryAt.clear();
    noticeIssues.clear();
    _waiting.clear();
    _fileEvents.clear();
    _changedFiles.clear();
    _confirmedSource = null;
    issues.clear();
    fatalError = null;
    _initialized = false;
  }

  void _clearBaseline() {
    _ignored.clear();
    _seen.clear();
    _noticeBaseline.clear();
    _noticeChecked.clear();
    _legacyNoticeSignatures.clear();
    _noticeInitialized = false;
  }

  // 完整扫描确认原文件已移走后，同一路径可能被相机重新使用。
  void _forgetRemoved(Iterable<String> paths) {
    for (final path in paths) {
      _ignored.remove(path);
      _noticeBaseline.remove(path);
    }
  }

  void _trackNotice(String source, String signature, String? requestId) {
    _noticePending[source] = (signature: signature, requestId: requestId);
    // 重试写日志期间，上传任务可能已收到入库回执。
    final job = _jobs[requestId];
    if (job != null) _finishIngestedNotice(job);
  }

  // 入库日志本身就是结束凭据。回放和在线确认都只清理同一请求的提前上报。
  void _finishIngestedNotice(AutoJob job) {
    if (job.state != 'ingested' && job.state != 'grouped') return;
    final source = job.source;
    if (_noticePending[source]?.requestId != job.id) return;
    _noticePending.remove(source);
    _noticeRetryAt.remove(source);
    if (noticeIssues[source] == _noticeFailed) noticeIssues.remove(source);
  }

  void _replay(Map<String, dynamic> event) {
    switch (event['type']) {
      case 'initialized':
        _initialized =
            _selectionId == null || event['selectionId'] == _selectionId;
        _clearBaseline();
        if (event['ignored'] != null) {
          _ignored.addAll(Map<String, String>.from(event['ignored'] as Map));
        }
      case 'removedBaseline':
        _forgetRemoved((event['paths'] as List).cast<String>());
      case 'noticeBaseline':
        _noticeInitialized = true;
        _noticeBaseline.addAll(Map<String, String>.from(event['files'] as Map));
      case 'noticePending':
        final source = event['source'] as String;
        final signature = event['signature'] as String;
        _trackNotice(source, signature, event['requestId'] as String?);
        if (event['contentIdentity'] != true) {
          _legacyNoticeSignatures[source] = signature;
        }
      case 'noticeChecked':
        final source = event['source'] as String;
        final signature = event['signature'] as String;
        _noticePending.remove(source);
        _noticeChecked[source] = signature;
        if (event['contentIdentity'] != true) {
          _legacyNoticeSignatures[source] = signature;
        }
        final requestId = event['reportedRequestId'];
        if (requestId is String) _reportedEndingRequests.add(requestId);
      case 'ignore':
        _ignored[event['source'] as String] = event['signature'] as String;
      case 'arrival':
        _waiting.addAll(
          (event['groups'] as List).map(
            (group) => List<String>.from(group as List),
          ),
        );
        final manual = event['manual'];
        if (manual is List) _manualSources.addAll(manual.cast<String>());
      case 'nextSource':
        _prioritizeSource(
          event['source'] as String,
          reviewDuplicates: event['reviewDuplicates'] == true,
        );
      case 'resolvedSource':
        final source = event['source'] as String;
        _seen[source] = event['signature'] as String;
        _resolveSource(source);
      case 'discardSource':
        if (event['duplicate'] == true) _skippedDuplicates++;
        _discardSource(
          event['source'] as String,
          event['signature'] as String?,
        );
      case 'repeatUpload':
        _repeatUploads[event['source'] as String] = (
          digest: event['digest'] as String,
          requestId: event['requestId'] as String,
        );
      case 'job':
        final job = AutoJob.fromJson(event);
        if (job.state == 'uploading') job.state = 'pending';
        // Status updates for older jobs cannot consume a later observation
        // of a different photo written to the same filename.
        if (!_jobs.containsKey(job.id)) {
          // 旧日志没有请求号，只关联紧随待上报记录首次入队的同路径、同签名任务。
          final pending = _noticePending[job.source];
          if (pending != null &&
              pending.requestId == null &&
              pending.signature == job.signature) {
            _noticePending[job.source] = (
              signature: job.signature,
              requestId: job.id,
            );
          }
          _resolveSource(job.source);
          _seen[job.source] = job.signature;
        }
        _recordJob(job);
        _finishIngestedNotice(job);
        if (_cos != null) {
          final existing = _cosJobsByDigest[job.digest];
          if (existing == null || existing.id == job.id) {
            _cosJobsByDigest[job.digest] = job;
          }
        }
      default:
        throw StateError('队列日志版本无法识别');
    }
  }

  Future<void> _startQueue(
    Directory absolute,
    QueueJournal journal,
    bool recursive,
    bool watchFileEvents,
    bool recoverOriginal,
  ) async {
    try {
      await journal.openAndReplay(_replay);
      if (!_initialized && _selectionId != null) {
        if (!queueDrained && !recoverOriginal) {
          throw StateError('原目录还有未完成任务，不能重建收图记录');
        }
        if (recoverOriginal) await _checkPendingSources();
        _clearBaseline();
      }
      _journal = journal;
      running = true;
      message = watchFileEvents ? listeningMessage : '';
      watcherNotice = '';
      if (watchFileEvents) {
        try {
          _events = absolute
              .watch(recursive: recursive)
              .listen(
                (event) {
                  if (_cos != null && !event.isDirectory) {
                    if (event is FileSystemDeleteEvent ||
                        event is FileSystemMoveEvent) {
                      final key = p.canonicalize(event.path);
                      _fileEvents.remove(key);
                      _changedFiles.remove(key);
                    }
                    if (event case FileSystemModifyEvent(contentChanged: true)
                        when _isPhoto(event.path)) {
                      _changedFiles.add(p.canonicalize(event.path));
                    }
                    final path = switch (event) {
                      FileSystemCreateEvent() => event.path,
                      FileSystemMoveEvent() => event.destination,
                      _ => null,
                    };
                    if (path != null && _isPhoto(path)) {
                      _fileEvents.add(p.canonicalize(path));
                    }
                  }
                  _debounce?.cancel();
                  _debounce = Timer(const Duration(milliseconds: 300), _tick);
                },
                onError: (Object error) {
                  watcherNotice = '系统文件事件不可用，仍每${scanInterval.inSeconds}秒补扫';
                  _notify();
                },
              );
        } catch (_) {
          watcherNotice = '系统文件事件不可用，仍每${scanInterval.inSeconds}秒补扫';
        }
      }
      _timer = Timer.periodic(scanInterval, (_) => _tick());
      await scanNow();
      _notify();
    } catch (_) {
      running = false;
      _timer?.cancel();
      _debounce?.cancel();
      await _events?.cancel();
      _journal = null;
      _cos?.close();
      _cos = null;
      await journal.close();
      rethrow;
    }
  }

  File _queueFile(String key) => File(p.join(storage.path, key, 'queue.jsonl'));

  static String _cosQueueKey(String folder, CosUploadProfile profile) =>
      _hash('$folder\u0000cos\u0000${profile.queueTarget}');

  // 旧日志的待准备项只有路径。不能让缺失原片进入普通的超时移除流程。
  Future<void> _checkPendingSources() async {
    for (final source in {
      ..._waiting.expand((group) => group),
      ..._noticePending.keys,
    }) {
      if (!await File(source).exists()) {
        throw StateError('原队列中的照片缺失，请恢复原收图目录后重试。');
      }
    }
  }

  /// 更换目录必须清空队列。用户确认原目录时只检查日志与未完成任务的来源。
  Future<bool> checkQueueForChange(
    String folder,
    CosUploadProfile profile, {
    bool recovering = false,
    bool deletingStation = false,
  }) async {
    final file = _queueFile(_cosQueueKey(folder, profile));
    if (!await file.exists()) return false;
    final journal = QueueJournal(file);
    final history = FolderUploader(storage: storage);
    try {
      final hasRecords = await journal.openAndReplay(
        history._replay,
        readOnly: true,
      );
      if (recovering) {
        await history._checkPendingSources();
      } else if (!history.queueDrained) {
        if (deletingStation) throw StateError('收图队列仍有未完成任务，请先处理后再删除拍摄点');
        throw StateError('请先恢复原目录监听，处理完未完成任务后再更换目录');
      }
      return hasRecords;
    } on FormatException {
      if (deletingStation) throw StateError('收图队列日志损坏，无法确认待传任务，暂不能删除拍摄点');
      throw StateError('收图队列日志损坏，请检查日志后再更换目录');
    } on FileSystemException {
      throw StateError('无法检查收图队列，请确认没有其他客户端占用且日志可读');
    } finally {
      history.dispose();
      await journal.close();
    }
  }

  void _tick() {
    if (!running || _closed) return;
    unawaited(scanNow().catchError((Object error) => _fail()));
    _pumpTask ??= _pump().catchError((Object error) => _fail()).whenComplete(
      () {
        _pumpTask = null;
      },
    );
  }

  void _fail() {
    fatalError = '队列持久化或读取失败，已停止自动任务；请检查磁盘和目录权限后停止并重启监听';
    running = false;
    _timer?.cancel();
    _debounce?.cancel();
    _notify();
  }

  Future<void> scanNow() {
    if (!running) return Future.value();
    return _scanTask ??= _scan().whenComplete(() {
      _scanTask = null;
      if (running) {
        _pumpTask ??= _pump()
            .catchError((Object error) => _fail())
            .whenComplete(() => _pumpTask = null);
      }
    });
  }

  Future<bool> _sameFolder() async {
    final check = _checkFolder;
    if (check == null || await check()) return true;
    _directoryReadable = false;
    message = '收图目录已变化或离线，已暂停收图。请恢复原目录或重新选择文件夹。';
    _notify();
    return false;
  }

  Future<void> _scan() async {
    final files = <File>[];
    try {
      if (!await _sameFolder()) return;
      await for (final entity in _root!.list(
        recursive: _recursive,
        followLinks: false,
      )) {
        if (entity is File && _isPhoto(entity.path)) {
          files.add(entity);
        }
      }
    } on FileSystemException {
      _directoryReadable = false;
      issues.removeWhere((source, _) => _missingSince.containsKey(source));
      _missingSince.clear();
      message = '无法读取监听目录，等待恢复；请检查磁盘、目录和权限';
      _notify();
      return;
    }
    if (!running || !await _sameFolder()) return;
    _directoryReadable = true;
    message = listeningMessage;
    final reserved = !_initialized || (_cos != null && !_noticeInitialized)
        ? {..._waiting.expand((group) => group), ..._noticePending.keys}
        : const <String>{};
    if (!_initialized) {
      // 首次快照先固定忽略集合，防止初始化途中新增照片被当作历史图。
      final baseline = <String, String>{};
      for (final file in files) {
        if (!_includeExisting && !reserved.contains(file.path)) {
          final stat = await file.stat();
          if (stat.type == FileSystemEntityType.file) {
            final signature = _signature(stat);
            baseline[file.path] = signature;
          }
        }
      }
      await _append({
        'type': 'initialized',
        'ignored': baseline,
        'selectionId': ?_selectionId,
      });
      _ignored.addAll(baseline);
      _initialized = true;
    }
    final present = files.map((f) => f.path).toSet();
    if (_cos != null && _ignored.isNotEmpty) {
      final removed = _ignored.keys
          .where((path) => !present.contains(path))
          .toList();
      if (removed.isNotEmpty) {
        await _append({'type': 'removedBaseline', 'paths': removed});
        _forgetRemoved(removed);
      }
    }
    _observations.removeWhere((path, _) => !present.contains(path));
    _duplicateSources.removeWhere((path, _) => !present.contains(path));
    issues.removeWhere((path, _) => !present.contains(path));
    if (_cos != null) {
      if (!_noticeInitialized) {
        for (final file in files) {
          if (reserved.contains(file.path)) continue;
          final stat = await file.stat();
          if (stat.type != FileSystemEntityType.file) continue;
          final signature = _signature(stat);
          if (_ignored[file.path] == signature ||
              !_fileEvents.contains(p.canonicalize(file.path))) {
            _noticeBaseline[file.path] = signature;
          }
        }
        await _append({'type': 'noticeBaseline', 'files': _noticeBaseline});
        _noticeInitialized = true;
      }
      await _scanInOrder(files);
      _reviewExistingDuplicates = false;
    } else {
      for (final file in files) {
        if (!running) break;
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file &&
            _observe(file.path, stat)) {
          await _enqueue(file, stat);
        }
      }
    }
    _notify();
  }

  bool _observe(String source, FileStat stat, {bool reserved = false}) {
    final signature = _signature(stat);
    if (!reserved &&
        (_seen[source] == signature ||
            (!_includeExisting && _ignored[source] == signature))) {
      _observations.remove(source);
      return false;
    }
    final observed = _observations[source];
    if (observed == null || observed.signature != signature) {
      _observations[source] = _Observation(signature, DateTime.now());
      issues.remove(source);
      return false;
    }
    return stat.size > 0 &&
        DateTime.now().difference(observed.since) >= stableFor;
  }

  Future<void> _scanInOrder(List<File> files) async {
    final reserved = _waiting.expand((group) => group).toSet();
    final discovered = <String, String>{};
    final ready = <String, FileStat>{};
    final present = <String>{};
    final listed = <String>{};
    for (final file in files) {
      if (!running) return;
      final key = p.canonicalize(file.path);
      listed.add(key);
      final changed = _changedFiles.remove(key) || _fileEvents.contains(key);
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) continue;
      present.add(file.path);
      // A watcher can report a startup file after the initial scan on macOS.
      // Keep the baseline when the observed file still has its startup signature.
      if (changed && _ignored[file.path] != _signature(stat)) {
        _seen.remove(file.path);
        _ignored.remove(file.path);
        _noticeBaseline.remove(file.path);
        // 旧日志没有已上报的请求号，迟到的文件事件不能抹掉同一签名的检查结果。
        if (_legacyNoticeSignatures[file.path] != _signature(stat)) {
          _noticeChecked.remove(file.path);
        }
        _observations.remove(file.path);
        _duplicateSources.remove(file.path);
      }
      final isReserved = reserved.contains(file.path);
      if (_observe(file.path, stat, reserved: isReserved)) {
        ready[file.path] = stat;
      }
      if (!isReserved && _observations.containsKey(file.path)) {
        discovered[key] = file.path;
      }
    }
    final ordered = [
      for (final key in _fileEvents)
        if (discovered.containsKey(key)) discovered[key]!,
    ];
    _fileEvents.removeWhere(listed.contains);
    if (discovered.isNotEmpty && running) {
      final groups = discovered.length == ordered.length
          ? ordered.map((source) => [source]).toList()
          : [discovered.values.toList()];
      final manual = discovered.values.where((source) {
        final parts = p.split(p.relative(source, from: _root!.path));
        return (parts.length > 1 &&
                parts.first.startsWith(manualImportPrefix)) ||
            (_reviewExistingDuplicates && !ordered.contains(source));
      }).toList();
      await _append({
        'type': 'arrival',
        'groups': groups,
        if (manual.isNotEmpty) 'manual': manual,
      });
      _manualSources.addAll(manual);
      _waiting.addAll(groups);
    }
    await _discardMissingSources(reserved, present);
    for (final entry in ready.entries) {
      if (!running) return;
      final signature = _signature(entry.value);
      if (_duplicateSources[entry.key] == signature &&
          !_manualSources.contains(entry.key)) {
        await _recordDiscard(entry.key, signature);
      }
    }
    final confirmed = _confirmedSource;
    if (confirmed != null) {
      try {
        if (sourcesNeedingOrder.contains(confirmed)) {
          await _append({
            'type': 'nextSource',
            'source': confirmed,
            'reviewDuplicates': true,
          });
          _prioritizeSource(confirmed, reviewDuplicates: true);
        }
      } finally {
        _confirmedSource = null;
        _notify();
      }
    }
    if (_noticeTask == null) {
      final noticeFiles = Map<String, FileStat>.of(ready);
      for (final source in _noticePending.keys.toList()) {
        if (!present.contains(source) || noticeFiles.containsKey(source)) {
          continue;
        }
        final stat = await File(source).stat();
        if (stat.type == FileSystemEntityType.file &&
            _noticePending[source]?.signature == _signature(stat)) {
          noticeFiles[source] = stat;
        }
      }
      _noticeTask = _scanNotices(noticeFiles)
          .catchError((Object error) => _fail())
          .whenComplete(() {
            _noticeTask = null;
            _notify();
          });
    }
    while (running && _waiting.isNotEmpty && _waiting.first.length == 1) {
      final source = _waiting.first.single;
      if (!present.contains(source)) break;
      final stat = ready[source];
      if (stat == null) break;
      final signature = _signature(stat);
      if (_noticeBaseline[source] != signature &&
          _noticeChecked[source] != signature &&
          !(noticeIssues.containsKey(source) &&
              _noticePending[source]?.signature == signature)) {
        break;
      }
      final slots = preparationSlots;
      final prepared = slots == null
          ? await _enqueue(File(source), stat)
          : await slots.run(
              () async => running && await _enqueue(File(source), stat),
            );
      if (!prepared) break;
    }
  }

  Future<void> _discardMissingSources(
    Set<String> reserved,
    Set<String> present,
  ) async {
    final now = DateTime.now();
    for (final source in reserved) {
      if (!running) return;
      if (present.contains(source)) {
        _missingSince.remove(source);
        continue;
      }
      issues[source] = '文件不在监听目录，持续缺失时将自动移出队列';
      final since = _missingSince[source];
      _missingSince[source] = since ?? now;
      // Let any in-flight ending notice finish before discarding its local state.
      if (since == null ||
          now.difference(since) < stableFor ||
          _noticeTask != null) {
        continue;
      }
      final stat = await File(source).stat();
      if (stat.type == FileSystemEntityType.file) {
        _missingSince.remove(source);
        issues.remove(source);
        continue;
      }
      if (running) await _recordDiscard(source, null);
    }
  }

  Future<void> _scanNotices(Map<String, FileStat> ready) async {
    final cos = _cos!;
    final noticeDir = Directory(p.join(_journal!.file.parent.path, 'notices'));
    for (final entry in ready.entries) {
      if (!running) return;
      final source = entry.key;
      final signature = _signature(entry.value);
      if (_noticeBaseline[source] == signature ||
          _noticeChecked[source] == signature ||
          (_noticeRetryAt[source]?.isAfter(DateTime.now()) ?? false)) {
        continue;
      }
      final file = File(source);
      await noticeDir.create(recursive: true);
      final snapshot = File(
        p.join(noticeDir.path, 'ending${photoUploadExtension(source)}'),
      );
      final contentIdentity = _legacyNoticeSignatures[source] != signature;
      String? requestId;
      String? secret;
      var copied = false;
      var duplicate = false;
      try {
        Future<void> recognize() async {
          if (!running) return;
          if (!await _sameFolder()) return;
          _trace(source, 'precheck.copy');
          await file.copy(snapshot.path);
          if (!await _sameFolder()) return;
          if (_signature(await file.stat()) != signature ||
              await snapshot.length() != entry.value.size) {
            return;
          }
          copied = true;
          _trace(source, 'precheck.normalize');
          await normalizePhotoSnapshot(snapshot, sourcePath: source);
          final digest = (await sha256.bind(snapshot.openRead()).first)
              .toString();
          final existing = _cosJobsByDigest[digest];
          if (existing != null &&
              (existing.source != source ||
                  _noticePending[source]?.requestId != existing.id)) {
            duplicate = true;
            return;
          }
          _trace(source, 'precheck.barcode');
          secret = await decodeEndingBarcode(snapshot, throwOnError: true);
          if (secret == null) {
            _observations[source]?.noBarcodeDigest = digest;
          } else {
            requestId =
                existing?.id ?? _photoRequestId(source, signature, digest);
          }
        }

        final slots = preparationSlots;
        if (slots == null) {
          await recognize();
        } else {
          await slots.runPrecheck(recognize);
        }
        if (!running) return;
        if (!copied || _signature(await file.stat()) != signature) continue;
      } catch (error) {
        _trace(source, 'precheck.error', error);
        if (_signature(await file.stat()) != signature) continue;
        // 未取得稳定副本时不能写 noticeChecked，解锁后由下一轮扫描重试。
        // 已正式上传的上报重试不新增待准备错误，以免入库后仍阻塞换目录。
        if (!copied) {
          if (_waiting.any((group) => group.contains(source))) {
            issues[source] = _copyFailed;
          }
          continue;
        }
        // 副本已就绪但预识别失败，仍允许正式上传。
      } finally {
        if (await snapshot.exists()) await snapshot.delete();
      }
      if (duplicate) _duplicateSources[source] = signature;
      final endingRequestId = requestId;
      if (endingRequestId != null &&
          !_reportedEndingRequests.contains(endingRequestId)) {
        final pending = (signature: signature, requestId: endingRequestId);
        if (_noticePending[source] != pending) {
          await _append({
            'type': 'noticePending',
            'requestId': endingRequestId,
            'source': source,
            'signature': signature,
            'contentIdentity': contentIdentity,
          });
          _trackNotice(source, signature, endingRequestId);
        }
        if (_noticePending[source] != pending) continue;
        try {
          await cos.reportEnding(endingRequestId, secret!);
          _reportedEndingRequests.add(endingRequestId);
        } catch (_) {
          if (_noticePending[source] != pending) continue;
          noticeIssues[source] = _noticeFailed;
          _noticeRetryAt[source] = DateTime.now().add(retryDelay);
          continue;
        }
      }
      noticeIssues.remove(source);
      _noticeRetryAt.remove(source);
      await _append({
        'type': 'noticeChecked',
        'source': source,
        'signature': signature,
        'contentIdentity': contentIdentity,
        'reportedRequestId': ?endingRequestId,
      });
      _trace(source, 'precheck.checked');
      _noticeChecked[source] = signature;
      _noticePending.remove(source);
      // 自动监听只在顺序明确的队首就绪时唤醒，仍由正常扫描复核文件状态。
      if (_events != null && _waiting.firstOrNull?.singleOrNull == source) {
        _tick();
      }
    }
  }

  String _uploadRelative(String source) => p.posix.joinAll(
    p.split(
      p.setExtension(
        p.relative(source, from: _root!.path),
        photoUploadExtension(source),
      ),
    ),
  );

  String _photoRequestId(String source, String signature, String digest) {
    // Reuse the legacy request ID if an older client may have reported this
    // ending before the corresponding upload job was written.
    if (_cos == null || _legacyNoticeSignatures[source] == signature) {
      return _hash('${_uploadRelative(source)}\u0000$digest');
    }
    return _hash('cos-content-v1\u0000$digest');
  }

  Future<bool> _enqueue(File file, FileStat stat) async {
    final signature = _signature(stat);
    final review = _duplicateReview;
    if (review?.source == file.path) {
      if (review!.signature == signature) return false;
      _duplicateReview = null;
    }
    File? snapshot;
    try {
      _trace(file.path, 'queue.copy');
      final tempDir = Directory(p.join(_journal!.file.parent.path, 'pending'));
      await tempDir.create(recursive: true);
      snapshot = File(
        p.join(
          tempDir.path,
          'capture-${DateTime.now().microsecondsSinceEpoch}${photoUploadExtension(file.path)}',
        ),
      );
      if (!await _sameFolder()) return false;
      await file.copy(snapshot.path);
      if (!await _sameFolder()) return false;
      if (_signature(await file.stat()) != signature ||
          await snapshot.length() != stat.size) {
        _observations.remove(file.path);
        return false;
      }
      final raw = isRawCameraPhoto(file.path);
      var normalized = false;
      try {
        _trace(file.path, 'queue.normalize');
        normalized = await normalizePhotoSnapshot(
          snapshot,
          sourcePath: file.path,
        );
      } on FileSystemException {
        rethrow;
      } catch (error) {
        _trace(file.path, 'queue.normalize.error', error);
        if (_cos == null) rethrow;
        // 转换完成后才会写入副本。COS 解析失败时交服务端校验原始字节。
      }
      if (_cos == null) {
        try {
          if (!await _validateLegacyFtpImage(snapshot)) {
            throw StateError('照片无法解码');
          }
        } catch (_) {
          throw StateError('照片无法解码');
        }
      }
      _trace(file.path, 'queue.digest');
      final digest = (await sha256.bind(snapshot.openRead()).first).toString();
      final barcodeNotFound =
          _observations[file.path]?.noBarcodeDigest == digest;
      final relative = _uploadRelative(file.path);
      final captureTime = _cos != null && (raw || isJpegCameraPhoto(file.path))
          ? await readJpegCaptureTime(snapshot)
          : null;
      if (_cos == null && _signature(await file.stat()) != signature) {
        _observations.remove(file.path);
        return false;
      }
      final originalId = _photoRequestId(file.path, signature, digest);
      final paired =
          captureTime != null &&
          _jobs.values.any(
            (job) =>
                job.captureTime == captureTime &&
                (raw
                    ? isJpegCameraPhoto(job.source)
                    : isRawCameraPhoto(job.source)) &&
                p.equals(
                  p.withoutExtension(job.source),
                  p.withoutExtension(file.path),
                ),
          );
      final repeat = _repeatUploads[file.path];
      final repeatId = repeat?.digest == digest ? repeat?.requestId : null;
      final cos = _cos;
      if (cos != null &&
          !paired &&
          repeatId == null &&
          _manualSources.contains(file.path) &&
          !_authorizationPaused) {
        final existing = _cosJobsByDigest[digest];
        final ingested = existing == null
            ? await cos.wasIngested(originalId)
            : const {'ingested', 'grouped'}.contains(existing.state);
        if (ingested) {
          if (!barcodeNotFound && await decodeEndingBarcode(snapshot) != null) {
            await _recordDiscard(file.path, signature, duplicate: true);
            return true;
          }
          _duplicateReview = (
            source: file.path,
            signature: signature,
            digest: digest,
          );
          issues.remove(file.path);
          return false;
        }
      }
      if (_authorizationPaused) return false;
      final id = repeatId ?? originalId;
      if (repeatId == null &&
          (_jobs.containsKey(id) ||
              _cosJobsByDigest.containsKey(digest) ||
              paired)) {
        if (_cos != null) {
          await _append({
            'type': 'resolvedSource',
            'source': file.path,
            'signature': signature,
          });
          _resolveSource(file.path);
        }
        _seen[file.path] = signature;
        _observations.remove(file.path);
        issues.remove(file.path);
        return true;
      }
      _trace(file.path, 'queue.persist');
      final stableSnapshot = await snapshot.rename(
        p.join(tempDir.path, '$id${photoUploadExtension(file.path)}'),
      );
      snapshot = stableSnapshot;
      final job = AutoJob(
        id: id,
        source: file.path,
        relative: relative,
        signature: signature,
        digest: digest,
        snapshot: snapshot.path,
        normalized: normalized,
        barcodeNotFound: barcodeNotFound,
        captureTime: captureTime,
      );
      // 复制文件的失败与日志写入失败分开处理，持久化失败必须中止。
      await _append(job.toJson());
      _trace(file.path, 'queue.pending');
      _recordJob(job);
      if (_cos != null) _cosJobsByDigest.putIfAbsent(digest, () => job);
      _resolveSource(file.path);
      _seen[file.path] = signature;
      _observations.remove(file.path);
      issues.remove(file.path);
      snapshot = null;
      return true;
    } on CosUploadAuthorizationError catch (error) {
      _trace(file.path, 'queue.authorization', error);
      _authorizationPaused = true;
      issues[file.path] = error.message;
    } on SocketException {
      issues[file.path] = '无法查询照片上传记录，等待重试';
    } on HttpException {
      issues[file.path] = '无法查询照片上传记录，等待重试';
    } on FileSystemException {
      issues[file.path] = _copyFailed;
    } on StateError catch (e) {
      issues[file.path] = '${e.message}，等待重新检测';
    } finally {
      if (snapshot != null && await snapshot.exists()) {
        await snapshot.delete();
      }
    }
    return false;
  }

  final _automaticCardOcr = AutomaticCardOcr();

  Future<void> _scanPrintedCard(AutoJob job, File photo) async {
    if (!running) return;
    _trace(job.source, 'card.scan');
    final result = await _automaticCardOcr.scan(
      photo,
      barcodeAlreadyReported: _reportedEndingRequests.contains(job.id),
      barcodeNotFound: job.barcodeNotFound,
      scanOcr: !job.printedCardScanned,
      detectedCardPhoto: job.detectedCardPhoto,
    );
    job.detectedCardPhoto ??= result.cardPhoto;
    if (!job.printedCardScanned) {
      job.printedCardScanned = true;
      job.printedCardMark = result.mark;
      job.printedCardUnavailable = result.unavailable;
    }
    if (result.failed) {
      noticeIssues[job.source] = '此照片的数字 OCR 未能运行，已按条码流程继续上传';
    }
    if (result.detectorFailed) {
      noticeIssues[job.source] = '此照片的卡照检测未能运行，照片继续上传';
    }
  }

  Future<void> _pump() async {
    if (_authorizationPaused) return;
    for (final job in jobs.reversed) {
      if (!running) break;
      if (_cos != null && job.state == 'accepted') {
        await _refreshCosStatus(priority: job);
        if (job.state == 'accepted' || job.state == 'failed') return;
      }
      if (_cos != null &&
          (job.state == 'failed' ||
              (job.state == 'pending' &&
                  job.nextAttempt.isAfter(DateTime.now())))) {
        break;
      }
      if (job.state != 'pending' || job.nextAttempt.isAfter(DateTime.now())) {
        continue;
      }
      job.state = 'uploading';
      job.attempts++;
      _trace(job.source, 'verify attempt=${job.attempts}');
      job.progress = 0;
      await _append(job.toJson());
      _notify();
      final transfer = _profile == null ? null : PhotoTransfer(_profile!);
      try {
        final file = File(job.snapshot);
        if (!await file.exists() ||
            (await sha256.bind(file.openRead()).first).toString() !=
                job.digest) {
          throw StateError('待传副本丢失或变化，请检查本机存储');
        }
        void onProgress(double progress) {
          job.progress = progress;
          if (!_closed) {
            _progressTimer ??= Timer(
              const Duration(milliseconds: 100),
              _notify,
            );
          }
        }

        if (transfer != null) {
          _trace(job.source, 'ftp.start');
          await transfer.open(_profile!.directory);
          await transfer.uploadQueued(
            file,
            job.relative,
            job.id,
            job.digest,
            onProgress,
          );
          job.state = 'done';
        } else {
          if ((!job.printedCardScanned || job.detectedCardPhoto == null) &&
              (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
            final preparation = preparationSlots;
            // 已上报的条码只更新任务标记，无需等图片处理名额。
            if (preparation == null ||
                _reportedEndingRequests.contains(job.id)) {
              await _scanPrintedCard(job, file);
            } else {
              await preparation.run(() => _scanPrintedCard(job, file));
            }
            await _append(job.toJson());
            _notify();
          }
          Future<String> upload() => _cos!.upload(
            file,
            job.id,
            job.digest,
            onProgress,
            recover: job.attempts > 1,
            detectedCardPhoto: job.detectedCardPhoto == true,
            printedCardMark: job.printedCardUnavailable
                ? null
                : job.printedCardMark,
          );
          String? status;
          if (running) {
            _trace(job.source, 'cos.submit');
            final slots = transferSlots;
            status = slots == null
                ? await upload()
                : await slots.run<String?>(
                    () async => running ? await upload() : null,
                  );
          }
          if (status == null) {
            job.state = 'pending';
            job.attempts--;
          } else {
            job.state = switch (status) {
              'GROUPED' => 'grouped',
              'INGESTED' => 'ingested',
              _ => 'accepted',
            };
            if (job.state == 'ingested' || job.state == 'grouped') {
              job.ingestedAt ??= DateTime.now();
            }
            job.nextAttempt = DateTime.now();
          }
        }
        if (job.state != 'pending') {
          job.progress = 1;
          job.error = '';
        }
      } on CosUploadAuthorizationError catch (error) {
        _trace(job.source, 'transfer.authorization', error);
        _authorizationPaused = true;
        message = error.message;
        job.error = error.message;
        job.state = 'pending';
        job.attempts--;
      } catch (error) {
        _trace(job.source, 'transfer.error', error);
        job.error = error is StateError
            ? error.message
            : '连接或传输失败，请检查网络、账号和服务器权限';
        final permanent =
            error is StateError &&
            (error.message.contains('同名') ||
                error.message.contains('副本') ||
                error.message.contains('不合法'));
        job.state = permanent || job.attempts >= 3 ? 'failed' : 'pending';
        job.nextAttempt = DateTime.now().add(retryDelay * job.attempts);
      } finally {
        _cancelProgressNotification();
        try {
          await transfer?.close();
        } catch (_) {
          message = 'FTP连接关闭异常，已保留任务结果';
        }
      }
      await _append(job.toJson());
      _trace(job.source, 'transfer.${job.state}');
      if (const {'done', 'ingested', 'grouped'}.contains(job.state)) {
        _finishIngestedNotice(job);
        await _removeSnapshot(job);
      }
      _notify();
      if (_cos != null && job.state != 'ingested' && job.state != 'grouped') {
        break;
      }
    }
    if (_cos != null && !_authorizationPaused) await _refreshCosStatus();
  }

  Future<void> _removeSnapshot(AutoJob job) async {
    try {
      final copy = File(job.snapshot);
      if (await copy.exists()) await copy.delete();
    } on FileSystemException {
      message = '已上传，但本机待传副本清理失败';
    }
  }

  Future<void> _refreshCosStatus({AutoJob? priority}) async {
    final due =
        _jobs.values
            .where(
              (job) =>
                  const {'accepted', 'ingested'}.contains(job.state) &&
                  !job.nextAttempt.isAfter(DateTime.now()),
            )
            .toList()
          ..sort((a, b) {
            if (a == b) return 0;
            if (a == priority) return -1;
            if (b == priority) return 1;
            return a.nextAttempt.compareTo(b.nextAttempt);
          });
    for (final job in due.take(12)) {
      if (!running) break;
      job.nextAttempt = DateTime.now().add(
        job.state == 'accepted' ? scanInterval : const Duration(seconds: 15),
      );
      late final ({String status, String error}) result;
      try {
        _trace(job.source, 'cos.status');
        result = await _cos!.status(job.id);
      } on CosUploadAuthorizationError catch (error) {
        _trace(job.source, 'cos.status.authorization', error);
        _authorizationPaused = true;
        message = error.message;
        _notify();
        break;
      } catch (error) {
        _trace(job.source, 'cos.status.error', error);
        message = '暂时无法查询 COS 归集状态，稍后重试';
        _notify();
        break;
      }
      if (result.status == 'GROUPED') {
        job.state = 'grouped';
        job.error = '';
      } else if (result.status == 'INGESTED' && job.state == 'accepted') {
        job.state = 'ingested';
        job.error = '';
      } else if (result.status == 'FAILED') {
        job.state = 'failed';
        job.error = result.error;
      } else {
        continue;
      }
      final ingested = job.state == 'grouped' || job.state == 'ingested';
      if (ingested) job.ingestedAt ??= DateTime.now();
      await _append(job.toJson());
      _trace(job.source, 'cos.${job.state}');
      if (ingested) {
        _finishIngestedNotice(job);
        await _removeSnapshot(job);
      }
      _notify();
    }
  }

  Future<void> retryFailed() async {
    if (!running) return;
    try {
      for (final job
          in _jobs.values.where((j) => j.state == 'failed').toList()) {
        job.state = 'pending';
        job.attempts = 0;
        job.nextAttempt = DateTime.fromMillisecondsSinceEpoch(0);
        await _append(job.toJson());
      }
      _tick();
      _notify();
    } catch (_) {
      _fail();
    }
  }

  Future<void> stop() async {
    if (stopping) return;
    running = false;
    stopping = true;
    _timer?.cancel();
    _debounce?.cancel();
    await _events?.cancel();
    _events = null;
    message = '正在停止，当前文件完成后保留剩余任务';
    _notify();
    try {
      await _scanTask;
      await _pumpTask;
      await _noticeTask;
    } finally {
      try {
        _cos?.close();
        _cos = null;
        await _journal?.close();
      } finally {
        _journal = null;
        stopping = false;
        message = '监听已停止，重新开始时恢复未完成任务';
        _notify();
      }
    }
  }

  @override
  void dispose() {
    _closed = true;
    _cancelProgressNotification();
    unawaited(stop().catchError((Object _) {}));
    super.dispose();
  }
}

class _PersistenceFailure implements Exception {
  const _PersistenceFailure();
}
