part of 'print_runtime.dart';

enum _SheetOutcome { verified, transferred, retry }

// Local, per-sheet counters. Only fixed events and numeric device states
// are passed to PrintTrace, never queue names, job IDs or documents.
class _SheetTrace {
  _SheetTrace(this.write);
  final void Function(String) write;
  final clock = Stopwatch();
  int probes = 0, probeErrors = 0, reads = 0, unknown = 0, noReply = 0;
  String decision = 'interrupted';
  String? lastDetail, lastQueue;

  void device(String detail) {
    if (detail == 'no_reply') noReply++;
    if (detail != lastDetail) write('epson_probe_$detail');
    lastDetail = detail;
  }

  void queue(String state) {
    if (state != lastQueue) write('queue_$state');
    lastQueue = state;
  }

  void finish() {
    write('watch_end decision=$decision elapsedMs=${clock.elapsedMilliseconds} '
        'probes=$probes probeErrors=$probeErrors deviceReads=$reads '
        'notReady=$unknown noReply=$noReply');
  }
}

extension _PrintExecution on NativePrintRuntime {
  List<PrintJson> _sheets(PrintJson record) =>
      (record['sheets'] as List).cast<PrintJson>();
  int _completed(PrintJson record) =>
      _sheets(record).where((sheet) => sheet['state'] == 'DONE').length;

  List<PrintJson> _expand(PrintJson job, String id) {
    final items = job['items'];
    if (items is! List || items.isEmpty) throw StateError('工单缺少打印清单');
    final sheets = <PrintJson>[];
    for (final raw in items) {
      final item = printObject(raw, '工单打印条目无效');
      final kind = item['kind'];
      final file = item['fileUrl'];
      final copies = item['copies'] ?? 1;
      if (!NativePrintRuntime._kinds.contains(kind) ||
          file is! String ||
          !(file.startsWith('/print-agents/jobs/$id/files/') ||
              file.startsWith('/print-agents/jobs/$id/preview-files/')) ||
          copies is! int ||
          copies < 1 ||
          copies > 32767) {
        throw StateError('工单打印条目不完整');
      }
      for (var i = 0; i < copies; i++) {
        sheets.add({
          'kind': kind,
          'fileUrl': file.replaceFirst('/preview-files/', '/files/'),
          'label': item['label'] ?? kind,
        });
      }
    }
    final count = job['totalSheets'];
    if (count != null && count != sheets.length) {
      throw StateError('工单张数和打印清单不符');
    }
    return sheets;
  }

  bool _matches(PrintJson record, List<PrintJson> items) {
    final sheets = _sheets(record);
    return sheets.length == items.length &&
        sheets.indexed.every(
          (entry) =>
              entry.$2['fileUrl'] == items[entry.$1]['fileUrl'] &&
              entry.$2['kind'] == items[entry.$1]['kind'],
        );
  }

  String _requirePrinter([String? name]) {
    if (_config['legacyExternalCommands'] == true) {
      throw StateError(NativePrintDevices.legacyCommandError);
    }
    final printer = name ?? _printer;
    if (printer.isEmpty) throw StateError('请先在打印设置中选择并保存本机打印机');
    return printer;
  }

  PrintJson _device(String printer) =>
      _devices.where((device) => device['printer'] == printer).firstOrNull ??
      {
        'printer': printer,
        'location': '',
        if (!Platform.isMacOS) 'printDpi': _config['printDpi'],
        'highPrintQuality': _config['highPrintQuality'],
        'epsonPhotoPreset': false,
        'macPhotoOptions': null,
      };

  bool _isL8050(PrintJson status) =>
      status['portType'] == 'EpsonNet' &&
      status['driver']?.toString().toUpperCase() == 'EPSON L8050 SERIES';

  bool _uncertain(String printer, {String? except}) =>
      _store!.records.values.any(
        (record) =>
            record['id'] != except &&
            record['result'] == null &&
            _sheets(record).any(
              (sheet) =>
                  sheet['state'] == 'UNCERTAIN' &&
                  sheet['printer'] == printer,
            ),
      );

  String _errorText(Object error) => error is StateError ? error.message : '$error';

  void _assertStorage(List<String> ids) {
    if (_store!.error case final error?) throw StateError(error);
    if (ids.any(_store!.records.containsKey)) {
      throw StateError('请先核对该工单的本机打印中断记录');
    }
  }

  static const _paperResumeMs = 5000;

  void _showPaperWait(String printer, String issue) {
    final current = _printing[printer];
    if (current == null || current['printStage'] == 'CANCELLING') return;
    _printing[printer] = {
      ...current,
      'printStage': issue == 'PaperJam' ? 'WAITING_JAM' : 'WAITING_PAPER',
      'paperIssue': issue,
    };
    _log('打印机 $printer ${NativePrintDevices.faults[issue]}，恢复正常后自动继续');
    _emit();
  }

  // L8050 also reports Offline/Error during paper faults. The cover
  // may remain open while a jam is being cleared.
  String? _paperIssue(Set<String> flags, String? previous, bool ignorePaper) {
    final issue = flags.contains('PaperJam')
        ? 'PaperJam'
        : flags.contains('PaperOut') && !ignorePaper
        ? 'PaperOut'
        : previous;
    if (issue == null) return null;
    final faults = flags.where(NativePrintDevices.jobFaults.containsKey);
    for (final fault in faults) {
      // CUPS may stop the queue or hold the job during paper handling.
      // Never release it ourselves. Wait for the driver to resume.
      if (Platform.isMacOS &&
          (fault == 'Paused' || fault == 'RejectingJobs')) {
        continue;
      }
      if (fault == 'DoorOpen' && issue == 'PaperJam') continue;
      if (!const {
        'PaperJam', 'PaperOut', 'Offline', 'Error', 'UserIntervention',
        'Blocked', 'PaperProblem', 'ManualFeed',
      }.contains(fault)) {
        return null;
      }
    }
    return issue;
  }

  Future<PrintJson> _waitBeforeSheet(
    PrintJson config,
    String printer,
    _PrintRun? selected,
    String issue,
    bool ignorePaper,
  ) async {
    final clock = Stopwatch()..start();
    final max = config['printerWatchMaxMs'] as int;
    final poll = config['printerPollMs'] as int;
    int? stableSince;
    _showPaperWait(printer, issue);
    while (clock.elapsedMilliseconds < max) {
      selected?.checkBeforeSheet();
      final delay = stableSince == null
          ? poll
          : (stableSince + _paperResumeMs - clock.elapsedMilliseconds).clamp(0, poll);
      await Future<void>.delayed(Duration(milliseconds: delay));
      selected?.checkBeforeSheet();
      final status = await devices.probe(config, printer);
      final flags = NativePrintDevices.flags(status['printerStatus']);
      final state = NativePrintDevices.describe(status)['status'];
      if (state == 'ready') {
        stableSince ??= clock.elapsedMilliseconds;
        if (clock.elapsedMilliseconds - stableSince >= _paperResumeMs) {
          return status;
        }
      } else {
        stableSince = null;
        final next = _paperIssue(flags, issue, ignorePaper);
        if (next == null || state == 'unavailable') return status;
        if (next != issue) _showPaperWait(printer, next);
        issue = next;
      }
    }
    throw StateError('${NativePrintDevices.faults[issue]}后等待打印机就绪超时：$printer');
  }

  Future<PrintJson?> _ready(
    PrintJson config,
    String printer, {
    bool ignorePaper = false,
    bool confirm = false,
    bool idle = false,
    bool claimed = false,
    _PrintRun? selected,
  }) async {
    if (config['printerStatusAvailable'] != true) {
      if (idle) throw StateError('自动派单需要可用的打印机状态检查');
      return null;
    }
    PrintJson status;
    try {
      status = await devices.probe(config, printer);
      if (claimed) {
        final flags = NativePrintDevices.flags(status['printerStatus']);
        final issue = _paperIssue(flags, null, ignorePaper);
        if (issue != null) {
          status = await _waitBeforeSheet(
            config, printer, selected, issue, ignorePaper,
          );
        }
      }
    } catch (_) {
      if (!idle) rethrow;
      throw _PrintNotReady(
        '无法读取系统队列状态',
        faults: const ['无法读取系统队列状态'],
        canSwitch: false,
      );
    }
    final faults = NativePrintDevices.deviceFaults(
      status,
      ignorePaper: ignorePaper,
    );
    if (confirm &&
        faults.isNotEmpty &&
        faults.every((fault) => fault == '缺纸')) {
      return {
        'needConfirm': true,
        'reason': '缺纸',
        'printer': printer,
        'printers': [printer],
        'message': '打印机 $printer 驱动报告缺纸；若纸匣有纸，可能是误报。',
      };
    }
    if (faults.isNotEmpty) {
      final flags = NativePrintDevices.flags(status['printerStatus']);
      throw _PrintNotReady(
        '打印机未就绪：$printer（${faults.join('、')}）',
        faults: faults,
        canSwitch: flags.any(
          const {'Offline', 'Paused', 'RejectingJobs'}.contains,
        ),
      );
    }
    final info = NativePrintDevices.describe(status);
    if (idle && info['status'] == 'unavailable') {
      final reason = info['reason'] as String;
      throw _PrintNotReady(reason, faults: [reason], canSwitch: false);
    }
    if (info['status'] == 'unavailable' ||
        (idle && info['status'] != 'ready')) {
      throw StateError('打印机 $printer：${info['reason']}');
    }
    // A sheet can still be in the printer after Windows removed it.
    if (idle && Platform.isWindows && _isL8050(status) && _uncertain(printer)) {
      final hardware = await devices.epsonResumeStatus(printer);
      if (hardware != 'READY') {
        final reason = switch (hardware) {
          'PAPER_OUT' => '缺纸',
          'PAPER_JAM' => '卡纸',
          'OFFLINE' => '离线',
          'PRINTING' => '打印中',
          _ => '无法确认打印机就绪',
        };
        throw _PrintNotReady(reason, faults: [reason], canSwitch: false);
      }
    }
    return claimed ? status : null;
  }

  void _clearTrialImage() {
    _trialImageExpiry?.cancel();
    _trialImageExpiry = null;
    _trialImage?.client.close(force: true);
    _trialImage = null;
  }

  void _prepareTrialImage(String? url) {
    if (url != null && _trialImage?.url == url) return;
    _clearTrialImage();
    if (url == null ||
        _draining ||
        _mutating ||
        _busy ||
        !_configured ||
        _printer.isEmpty ||
        _config['legacyExternalCommands'] == true) {
      return;
    }
    if (!_previewFileRoute.hasMatch(url)) {
      throw StateError('试打印原图地址无效');
    }
    final image = _TrialPrintImage(api, _token, url);
    _trialImage = image;
    _trialImageExpiry = Timer(const Duration(minutes: 1), _clearTrialImage);
    unawaited(
      image.result.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (identical(_trialImage, image)) _clearTrialImage();
        },
      ),
    );
  }

  Future<PrintJson> _trial(PrintJson item, Object? options) async {
    final kind = item['kind'], url = item['fileUrl'];
    if (!NativePrintRuntime._kinds.contains(kind) ||
        url is! String ||
        !_previewFileRoute.hasMatch(url)) {
      throw StateError('试打印只支持工单预览照片');
    }
    final printer = _requirePrinter();
    final config = {..._config, ..._device(printer)};
    final ignore = options is PrintJson && options['ignorePaperOut'] == true;
    final label = item['label'] ?? kind;
    final imageRequest = _trialImage?.url == url ? _trialImage : null;
    if (imageRequest != null) {
      _trialImage = null;
      _trialImageExpiry?.cancel();
      _trialImageExpiry = null;
    }
    final clock = Stopwatch()..start();
    final timings = <String>[];
    var phase = '检查队列';
    var last = 0;
    void finishPhase() {
      final now = clock.elapsedMilliseconds;
      timings.add('$phase ${now - last}ms');
      last = now;
    }

    var outcome = '未完成';
    Directory? directory;
    try {
      final ready = await _ready(
        config,
        printer,
        ignorePaper: ignore,
        confirm: !ignore,
      );
      if (ready != null) {
        outcome = '待确认缺纸';
        return {...ready, 'kind': kind, 'label': label};
      }
      finishPhase();
      phase = imageRequest == null ? '下载原图' : '等待预取原图';
      if (_locked || _closed) throw StateError('工作台已停止接受打印');
      final image = await (imageRequest?.result ?? api.printImage(_token, url));
      phase = '$phase（${image.source}）';
      finishPhase();
      phase = '写入暂存';
      if (_locked || _closed) throw StateError('工作台已停止接受打印');
      directory = await Directory.systemTemp.createTemp('lvpai-dart-trial-');
      final file = File(
        p.join(directory.path, 'trial${_extension(image.mime)}'),
      );
      await file.writeAsBytes(image.bytes);
      if (_locked || _closed) throw StateError('工作台已停止接受打印');
      finishPhase();
      phase = '驱动提交';
      final spool = await devices.submit(
        config,
        item,
        file,
        printer,
        'lvpai-trial-${printUuid()}',
      );
      outcome = spool == null ? '已受理' : '已受理（系统作业 $spool）';
      _log('试打印已受理：$label → $printer');
      _emit();
      return {
        'skipped': false,
        'kind': kind,
        'printer': printer,
        'label': label,
        'bytes': image.bytes.length,
        'ignoredPaperOut': ignore,
      };
    } on _PrintNotReady catch (error) {
      if (error.canSwitch) {
        outcome = '打印机未就绪';
        return {'unreadyPrinter': printer, 'message': error.message};
      }
      rethrow;
    } finally {
      finishPhase();
      clock.stop();
      imageRequest?.client.close(force: true);
      if (directory != null) await _cleanTemp(directory);
      await _writeDiagnostic({
        'printer': printer,
        'status': outcome,
        'reportedFlags':
            '${timings.join(' / ')} / 合计 ${clock.elapsedMilliseconds}ms',
        'elapsedMs': clock.elapsedMilliseconds,
      }, '试打印');
    }
  }

  List<PrintJson> get _rows => [
    ...(_page['list'] as List).cast<PrintJson>(),
    ...(_issues?['list'] as List? ?? []).cast<PrintJson>(),
  ];

  Future<PrintJson> _startSelectedPrintJob(List ids, Object? options) {
    final run = _PrintRun(background: true);
    _track(
      _printJobs(ids, false, options, selected: run).then<void>(
        (result) {
          if (!run.accepted.isCompleted) run.accepted.complete(result);
        },
        onError: (Object error, StackTrace stack) {
          if (!run.accepted.isCompleted) run.accepted.completeError(error, stack);
        },
      ),
    );
    return run.accepted.future;
  }

  Future<void> _markWaitingJob(String id, int attempt, bool printed) async {
    final run = _runs[id];
    final job = _printing.values.where((row) => row['id'] == id).firstOrNull;
    if (run == null || run.cancelRequested || run.finishing ||
        job?['attempt'] != attempt ||
        !const {'WAITING_PAPER', 'WAITING_JAM'}.contains(job?['printStage'])) {
      throw StateError('工单 #$id 已变化，请重新核对');
    }
    if (!printed && _auto) throw StateError('标记未打印前请先暂停自动打印');
    final done = Completer<void>();
    run.mark = (printed: printed, done: done);
    _cancelSelectedPrintJob(id);
    await done.future;
  }

  Future<void> _retryWaitingMark(String id, int attempt, bool printed) async {
    _assertStorage([]);
    final record = _store!.records[id];
    if (record == null || record['attempt'] != attempt ||
        record['markPending'] != true || record['result'] != null) {
      throw StateError('工单 #$id 已变化，请重新核对');
    }
    if (!printed && _auto) throw StateError('标记未打印前请先暂停自动打印');
    try {
      await _finishWaitingMark(record, printed, _token);
    } finally {
      _refreshLater();
      _emit();
    }
  }

  Future<void> _finishWaitingMark(PrintJson record, bool printed, String token) async {
    if (printed) {
      await _cancelAndWaitForQueue(record);
    } else {
      await _checkStoppedQueue(record);
    }
    final id = record['id'] as String;
    final sheets = _sheets(record);
    if (_locked || _draining || _closed) throw StateError('工作台已停止接受操作');
    final result = printed
        ? _result(record, 'PRINTED', sheets.length)
        : _result(record, 'FAILED', _completed(record), '操作员停止本单并申请重新排队');
    await _store!.seal(record, result);
    await _report(id, result, token);
    await _store!.remove(id);
    if (!printed) {
      final rows = await _submitMark(
        [id], false, {id: record['attempt']}, {id: 'FAILED'}, null, null,
      );
      if (rows is! List || rows.length != 1 || rows.single is! Map ||
          '${rows.single['id']}' != id || rows.single['status'] != 'QUEUED') {
        throw StateError('服务端未确认工单 #$id 已重新排队，请刷新核对');
      }
    }
    _log('工单 #$id 已人工标记为${printed ? "已打印" : "未打印"}');
  }

  Future<void> _cancelAndWaitForQueue(PrintJson record) async {
    const limit = Duration(seconds: 10);
    final clock = Stopwatch()..start();
    final requested = <(String, int)>{};
    Duration remaining() {
      final left = limit - clock.elapsed;
      if (left <= Duration.zero) throw TimeoutException('等待队列释放');
      return left;
    }

    try {
      for (var poll = 0; ; poll++) {
        if (poll > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 300)).timeout(remaining());
        }
        final budget = remaining();
        final pending = await _pendingJobs(record, retryProbe: true).timeout(budget);
        if (pending == null) continue;
        if (pending.isEmpty) return;
        for (final (printer, name, id, deleting) in pending) {
          if (deleting || !requested.add((printer, id))) continue;
          final wait = remaining();
          try {
            await devices.cancel(printer, name, id).timeout(wait);
          } on TimeoutException {
            rethrow;
          } catch (error) {
            throw StateError('取消原打印作业失败，请核对系统打印队列：${_errorText(error)}');
          }
        }
      }
    } on TimeoutException {
      throw StateError('等待原打印作业退出超时，请核对系统打印队列后重试');
    }
  }

  Future<void> _checkStoppedQueue(PrintJson record) async {
    if ((await _pendingJobs(record))?.isNotEmpty ?? true) {
      throw StateError('原作业仍在系统打印队列，请等作业退出后再核对');
    }
  }

  Future<List<(String, String, int, bool)>?> _pendingJobs(
    PrintJson record, {
    bool retryProbe = false,
  }) async {
    final pending = <(String, String, int, bool)>[];
    final sheets = _sheets(record);
    final queues = <String, List<PrintJson>>{};
    for (final sheet in sheets.where((s) => s['state'] == 'UNCERTAIN')) {
      final printer = sheet['printer'] as String;
      final List<PrintJson> jobs;
      try {
        jobs = queues[printer] ??= NativePrintDevices.jobs(
          await devices.probe(_config, printer),
        );
      } catch (_) {
        if (!retryProbe) rethrow;
        return null;
      }
      for (final job in jobs) {
        if (job['documentName'] != sheet['documentName'] &&
            (sheet['spoolId'] == null || job['id'] != sheet['spoolId'])) {
          continue;
        }
        final flags = NativePrintDevices.flags(job['status']);
        if (flags.any(NativePrintDevices.inProgress.contains) ||
            !flags.any({...NativePrintDevices.done, 'Deleted'}.contains)) {
          final id = job['id'];
          final name = sheet['documentName'];
          if (id is! int || name is! String || job['documentName'] != name ||
              (sheet['spoolId'] != null && sheet['spoolId'] != id) ||
              (sheet['spoolId'] == null &&
                  jobs.where((j) => j['documentName'] == name).length != 1)) {
            throw StateError('无法确认原作业身份，请核对系统打印队列');
          }
          pending.add((printer, name, id, flags.contains('Deleting')));
        }
      }
    }
    return pending;
  }

  void _pausePrintJob(String id, int attempt) {
    final run = _runs[id];
    final printer = _printing.entries
        .where((entry) => entry.value['id'] == id)
        .firstOrNull?.key;
    if (run == null || printer == null || run.finishing ||
        run.cancelRequested || _printing[printer]?['attempt'] != attempt) {
      throw StateError('工单状态已变化，请刷新后重试');
    }
    run.pauseRequested = true;
    if (_canDispatch(printer)) _setAuto(false, printer);
    _printing[printer] = {..._printing[printer]!, 'pausing': true};
    _emit();
  }

  void _cancelSelectedPrintJob(String id) {
    final run = _runs[id];
    if (run == null || run.finishing) throw StateError('该工单已结束或正在回写结果');
    if (run.cancelRequested) return;
    run.cancelRequested = true;
    if (run.background) run.downloads.close(force: true);
    final printer = _printing.entries
        .firstWhere((entry) => entry.value['id'] == id)
        .key;
    _printing[printer] = {
      ..._printing[printer]!,
      'printStage': 'CANCELLING',
      'canCancel': false,
    };
    _emit();
  }

  Future<PrintJson> _printJobs(
    List ids,
    bool continuing,
    Object? options, {
    _PrintRun? selected,
  }) async {
    final list = ids.map(printId).toSet().toList();
    if (list.isEmpty) throw StateError('请先勾选要打印的任务');
    final selection = options is PrintJson && options['selection'] != null
        ? printObject(options['selection'], '打印选片无效')
        : null;
    final chosen = selection?['indexes'];
    if (selected != null && selection == null) throw StateError('缺少工单选片');
    if (selection != null &&
        (continuing || list.length != 1 || chosen is! List || chosen.isEmpty)) {
      throw StateError('请在单张工单中选择要打印的照片');
    }
    final reprint = selection?['reprintRequestId'] != null;
    final progress = continuing && options is Map ? options['progress'] : null;
    final resumes = <String, PrintJson>{};
    final rows = {for (final row in _rows) '${row['id']}': row};
    for (final id in list) {
      final row = rows[id];
      if (continuing) {
        final count = row?['completedSheets'], total = row?['totalSheets'];
        if (row?['status'] != 'FAILED' ||
            count is! int ||
            total is! int ||
            count < 1 ||
            count >= total) {
          throw StateError('工单 $id 无可继续打印的已确认进度');
        }
        final expected = progress is Map ? progress[id] : null;
        final attempt = row?['attempt'];
        if (expected is! Map ||
            attempt is! int ||
            attempt < 1 ||
            attempt != expected['attempt'] ||
            count != expected['completedSheets']) {
          throw StateError('工单 $id 续打次数或进度已变化，请刷新后重新核对纸面');
        }
        resumes[id] = {'attempt': attempt, 'completedSheets': count};
      } else if (row != null &&
          row['status'] != (reprint ? 'PRINTED' : 'QUEUED')) {
        throw StateError('工单 $id 当前状态无法直接打印');
      }
    }
    final generation = _dispatchVersion;
    final printer = _requirePrinter();
    final device = _device(printer);
    final config = {..._config, ...device};
    final token = _token;
    final ignore = options is PrintJson && options['ignorePaperOut'] == true;
    _manual = true;
    _emit();
    try {
      _assertStorage(list);
      final ready = await _ready(
        config,
        printer,
        // Old records protect their own order. Other orders may proceed
        // once the system queue no longer has any active work.
        idle: _uncertain(printer),
        ignorePaper: ignore,
        confirm: !ignore,
      );
      if (ready != null) {
        return {
          ...snapshot(),
          ...ready,
          'ids': list,
          'mode': continuing ? 'continue' : 'begin',
        };
      }
      final route = selection != null
          ? 'begin-selection'
          : (continuing ? 'continue' : 'begin');
      for (final id in list) {
        if (_locked || generation != _dispatchVersion) {
          if (selection != null) throw StateError('打印设置已变化，请刷新后重试');
          break;
        }
        await _ready(config, printer, ignorePaper: ignore);
        if (_locked || generation != _dispatchVersion) {
          if (selection != null) throw StateError('打印设置已变化，请刷新后重试');
          break;
        }
        final job = printObject(
          await _json(
            '/jobs/$id/$route',
            post: true,
            token: token,
            body: continuing ? resumes[id] : selection,
          ),
          '领取工单响应不完整，请核对工单',
        );
        final targetId = reprint ? printId(job['id']) : id;
        _validateClaim(job, targetId);
        final resumed = resumes[id];
        if (resumed != null &&
            (job['attempt'] != resumed['attempt'] + 1 ||
                job['completedSheets'] != resumed['completedSheets'])) {
          throw StateError('续打领取结果与已核对进度不符，请核对工单');
        }
        if ((reprint && targetId == id) ||
            (chosen is List && job['totalSheets'] != chosen.length)) {
          throw StateError('领取结果与选片不符，请核对打印队列');
        }
        final row = rows[id];
        await _execute(
          job,
          reprint && row != null
              ? {...row, 'createdAt': job['createdAt']}
              : row,
          config,
          token,
          ignorePaper: ignore,
          continuing: continuing,
          selected: selected,
        );
      }
    } catch (error) {
      _lastError = '$error';
      _log(_lastError, 'error');
      rethrow;
    } finally {
      _manual = false;
      _emit();
      _refreshLater();
    }
    return snapshot();
  }

  void _validateClaim(PrintJson job, String id) {
    if (printId(job['id']) != id ||
        job['attempt'] is! int ||
        job['attempt'] < 1 ||
        job['status'] != 'CLAIMED') {
      throw StateError('领取工单响应与打印任务不符，请核对工单');
    }
  }

  String _progressRevision(PrintJson record) =>
      sha256.convert(utf8.encode(jsonEncode(record))).toString();

  // 只修改本机逐张记录。未出齐的工单留给操作员播放，不领取或占用打印机。
  Future<void> _savePrintProgress(
    String id, List remaining, String? printer, String revision,
  ) async {
    final store = _store!;
    _assertStorage([]);
    final record = store.records[id];
    if (record == null || _progressRevision(record) != revision ||
        record['result'] != null ||
        _autoRecovering.contains(id) || _runs.containsKey(id)) {
      throw StateError('工单状态已变化，请重新打开后矫正');
    }
    final sheets = _sheets(record);
    if (remaining.any((i) => i is! int || i < 0 || i >= sheets.length)) {
      throw StateError('照片选择无效');
    }
    if (printer != null && !_devices.any((d) => d['printer'] == printer)) {
      throw StateError('打印机配置已变化，请重新选择');
    }
    final pending = remaining.cast<int>().toSet();
    final token = _token;
    _manual = true;
    _emit();
    try {
      // 旧版中断标记也可逐张核对，原作业仍在队列或查询失败时禁止改写。
      if (record['markPending'] == true) await _checkStoppedQueue(record);
      final state = await _reconcile(store, record, token);
      if (state == null) return;
      final (current, active) = state;
      if (active) throw StateError('照片仍在系统打印队列中，请等出纸或取消作业后再矫正');
      if (_locked || _progressRevision(current) != revision) {
        throw StateError('打印进度已变化，请重新打开后矫正');
      }
      final corrected = {
        ...current,
        'operatorPaused': true,
        'assignedPrinter': ?printer,
        'sheets': [
          for (final (i, sheet) in sheets.indexed)
            {...sheet, 'state': pending.contains(i) ? 'READY' : 'DONE'},
        ],
      }..remove('markPending')
       ..remove('operatorCancelled');
      if (pending.isEmpty) {
        await _reportCompleted(store, corrected, token);
      } else {
        await store.save(corrected);
        _log('工单 #$id 已矫正，剩余 ${pending.length} 张，等待继续打印');
      }
    } finally {
      _manual = false;
      _emit();
      _refreshLater();
    }
  }

  Future<void> _resumePrintJob(String id, String revision) async {
    final record = _store!.records[id];
    if (record == null || _progressRevision(record) != revision ||
        record['result'] != null || record['markPending'] == true ||
        _sheets(record).any((sheet) => sheet['state'] == 'UNCERTAIN')) {
      throw StateError('请先点击打印进度，按实际出纸情况矫正');
    }
    await _recover(id, [
      for (final (index, sheet) in _sheets(record).indexed)
        if (sheet['state'] == 'READY') index,
    ], null, null);
  }

  PrintJson _recoveryRow(PrintJson record) {
    final held = record['operatorPaused'] == true;
    final resuming = _autoRecovering.contains(record['id']);
    final paused = _pausedJobs.containsKey(record['id']) &&
        !_autoPrinters.contains(_pausedJobs[record['id']]) &&
        record['result'] == null &&
        record['resultConflict'] == null &&
        record['operatorCancelled'] != true;
    final last = _sheets(record)
        .where((sheet) => sheet['printer'] is String)
        .lastOrNull;
    return {
      'id': record['id'],
      'cardTail': record['cardTail'],
      'createdAt': record['createdAt'],
      'status': 'RECOVERY_REQUIRED',
      'progressRevision': _progressRevision(record),
      'needsCorrection': record['markPending'] == true ||
          _sheets(record).any((s) => s['state'] == 'UNCERTAIN'),
      'resultPending': record['result'] != null,
      if (record['markPending'] == true && record['result'] == null)
        'markPending': true,
      'attempt': record['attempt'],
      'totalSheets': _sheets(record).length,
      'completedSheets': _completed(record),
      'printer': last?['printer'] ?? record['assignedPrinter'],
      'contentSummary': resuming
          ? '正在检查原打印队列'
          : held
          ? '本单已暂停'
          : paused
          ? '自动打印已暂停'
          : '本机打印中断',
      'errorReason': resuming
          ? '队列正常 5 秒后续打未送照片'
          : held && record['result'] == null
          ? ''
          : paused
          ? '继续自动打印后续打剩余照片'
          : record['result'] != null
          ? '结果待回写'
          : record['interruptionReason'] ?? '请核对打印队列和纸面',
      if (resuming) 'autoRecovering': true,
      if (paused) 'autoPaused': true,
    };
  }

  PrintJson _recoveryDetails(String id) {
    final record = _store!.records[id];
    if (record == null) throw StateError('工单恢复记录已处理，请刷新列表');
    final details = _recoveryRow(record);
    return {
      ...details,
      'resultPending': record['result'] != null,
      'resultConflict': record['resultConflict'],
      'originalPrinter': record['assignedPrinter'] ?? details['printer'],
      if (_photoPrinters != null)
        'printers': [
          for (final device in _devices)
            {...device, 'busy': _printing.containsKey(device['printer'])},
        ],
      'sheets': [
        for (final (index, sheet) in _sheets(record).indexed)
          {
            ...sheet,
            'index': index,
            'fileUrl': (sheet['fileUrl'] as String).replaceFirst(
              '/files/',
              '/preview-files/',
            ),
          },
      ],
    };
  }

  Future<void> _confirmInterrupted(Map attempts) async {
    if (attempts.isEmpty) throw StateError('请先勾选要操作的任务');
    _assertStorage([]);
    final store = _store!;
    final token = _token;
    _manual = true;
    _emit();
    var confirmed = 0;
    try {
      for (final entry in attempts.entries) {
        final id = printId(entry.key);
        final record = store.records[id];
        if (_locked ||
            _closed ||
            record == null ||
            entry.value is! int ||
            record['attempt'] != entry.value) {
          throw StateError('工单 #$id 已变化，请刷新后重试');
        }
        await _reconcile(store, record, token, markPrinted: true);
        confirmed++;
      }
    } catch (error) {
      throw StateError('待核对工单已标记 $confirmed 单，其余请刷新核对。$error');
    } finally {
      _manual = false;
      _emit();
      await _refresh(quiet: true);
    }
  }

  List<int> _unsentIndexes(PrintJson record, String printer) {
    if (record['operatorPaused'] == true ||
        record['assignedPrinter'] != printer ||
        record['result'] != null ||
        record['resultConflict'] != null ||
        record['operatorCancelled'] == true ||
        '${record['interruptionReason']}'.contains('操作员取消本单')) {
      return const [];
    }
    final indexes = <int>[];
    for (final (index, sheet) in _sheets(record).indexed) {
      if (sheet['state'] == 'UNCERTAIN' && sheet['printer'] != printer) {
        return const [];
      }
      if (sheet['state'] != 'READY') continue;
      // A previous manual reprint selection can carry an old spool ID.
      if (sheet['spoolId'] != null || sheet['documentName'] != null) {
        return const [];
      }
      indexes.add(index);
    }
    return indexes;
  }

  Future<void> _recover(
    String id,
    List indexes,
    String? printer,
    Map? checkedConflict, {
    bool Function()? autoActive,
  }) async {
    final automatic = autoActive != null;
    if (_autoRecovering.contains(id) ||
        _printing.values.any((r) => r['id'] == id)) {
      throw StateError('工单正在续打，请勿重复操作');
    }
    final store = _store!;
    final record = store.records[id];
    if (record == null || store.error != null) {
      throw StateError(store.error ?? '工单恢复记录已处理');
    }
    final sheets = _sheets(record);
    if (indexes.any(
      (index) => index is! int || index < 0 || index >= sheets.length,
    )) {
      throw StateError('补印照片选择无效');
    }
    final selection = indexes.cast<int>().toSet();
    final target =
        printer ?? (record['assignedPrinter'] as String?) ?? _printer;
    if (selection.isNotEmpty &&
        (_reservedPrinters.contains(target) ||
            _printing.containsKey(target) ||
            (_photoPrinters != null &&
                !_devices.any((device) => device['printer'] == target)))) {
      throw StateError('请选择已配置的空闲打印机，或先核对该队列的其他工单');
    }
    final config = {..._config, ..._device(target)};
    final token = _token;
    if (automatic) {
      _autoRecovering.add(id);
    } else {
      _manual = true;
    }
    if (selection.isNotEmpty) _reservedPrinters.add(target);
    _emit();
    var validatingOrder = false;
    try {
      if (autoActive != null) {
        await _ready(config, target, idle: true);
        final clock = Stopwatch()..start();
        final poll = (config['printerPollMs'] as int).clamp(100, 1000);
        while (autoActive()) {
          final left = _paperResumeMs - clock.elapsedMilliseconds;
          if (left <= 0) break;
          await Future<void>.delayed(Duration(milliseconds: min(left, poll)));
          await _ready(config, target, idle: true);
        }
        if (!autoActive()) return;
      }
      validatingOrder = true;
      final state = await _reconcile(
        store,
        record,
        token,
        checkedConflict: checkedConflict,
      );
      if (state == null) return;
      final (current, active) = state;
      if (active) {
        validatingOrder = false;
        throw StateError('有照片仍在系统打印队列，请等出纸或确认已取消后再核对');
      }
      if (_sheets(current).indexed.any(
        (entry) =>
            entry.$2['state'] == 'DONE' && selection.contains(entry.$1),
      )) {
        throw StateError('已核对进度有变化，请重新打开工单确认照片');
      }
      validatingOrder = false;
      if (selection.isNotEmpty) {
        await _ready(
          config,
          _requirePrinter(target),
          idle: automatic || _uncertain(target, except: id),
        );
      }
      if (autoActive != null && !autoActive()) return;
      if (_locked) throw StateError('工作台已停止接受打印');
      validatingOrder = true;
      final job = printObject(
        await _json(
          '/jobs/$id/recover',
          token: token,
          post: true,
          body: {'attempt': record['attempt']},
          seconds: 10,
        ),
        '工单恢复响应不完整',
      );
      _validateClaim(job, id);
      if (autoActive != null && !autoActive()) return;
      if (job['attempt'] != record['attempt'] ||
          job['status'] != 'CLAIMED' ||
          !_matches(current, _expand(job, id))) {
        throw StateError('工单恢复响应与本机记录不符');
      }
      if (automatic) {
        final completed = job['completedSheets'] ?? 0;
        if (completed is! int || completed < 0 || completed > selection.first) {
          throw StateError('服务端与本机打印进度不符，请核对工单');
        }
        validatingOrder = false;
        await _ready(config, target, idle: true);
        if (!autoActive()) return;
      }
      final checked = {
        ...current,
        'operatorPaused': false,
        if (selection.isNotEmpty) 'assignedPrinter': target,
        'sheets': [
          for (final (index, sheet) in _sheets(current).indexed)
            if (automatic && Platform.isWindows)
              sheet
            else
              {...sheet, 'state': selection.contains(index) ? 'READY' : 'DONE'},
        ],
      };
      if (automatic) {
        _log('工单 #$id 自动续打 ${selection.length} 张未送照片，跳过已送部分');
      }
      await store.save(checked);
      await _execute(
        job,
        {'cardTail': checked['cardTail'], 'createdAt': checked['createdAt']},
        config,
        token,
        previous: checked,
        autoActive: autoActive,
      );
    } on StateError catch (error) {
      if (!automatic ||
          !validatingOrder ||
          store.error != null ||
          (error is WorkstationResultError &&
              !const {409, 40901}.contains(error.resultCode))) {
        rethrow;
      }
      _log('工单 #$id 暂不续打：${error.message}', 'warn');
    } finally {
      if (selection.isNotEmpty) _reservedPrinters.remove(target);
      if (automatic) {
        _autoRecovering.remove(id);
      } else {
        _manual = false;
      }
      _emit();
      if (!automatic) {
        _refreshLater();
      }
    }
  }

  void _startReconcile() {
    if (readOnly) return;
    final store = _store;
    if (store == null ||
        store.error != null ||
        store.records.isEmpty ||
        _busy ||
        _locked ||
        _closed) {
      return;
    }
    final token = _token;
    final reconcile =
        (() async {
          var issue = '';
          for (final record in store.records.values.toList()) {
            if (_store != store || _locked || _closed) break;
            if (record['markPending'] == true && record['result'] == null) continue;
            try {
              await _reconcile(store, record, token);
            } catch (error) {
              issue = '工单 #${record['id']} 恢复查询失败：$error';
            }
          }
          if (_store == store) _recoveryError = issue;
        })().whenComplete(() {
          _reconciling = null;
          _emit();
        });
    _reconciling = reconcile;
    _track(reconcile);
  }

  Future<(PrintJson, bool)?> _reconcile(
    NativePrintStore store,
    PrintJson record,
    String token, {
    Map? checkedConflict,
    bool markPrinted = false,
  }) async {
    final id = record['id'] as String;
    final job = printObject(
      await _json('/jobs/$id/preview', token: token, seconds: 10),
      '服务端未返回工单恢复状态',
    );
    final status = job['status'];
    if (printId(job['id']) != id ||
        job['attempt'] is! int ||
        !const {
          'QUEUED',
          'CLAIMED',
          'UNKNOWN',
          'FAILED',
          'PRINTED',
        }.contains(status)) {
      throw StateError('服务端未返回工单恢复状态');
    }
    final attempt = job['attempt'] as int;
    if (attempt < (record['attempt'] as int)) {
      throw StateError('工单领取次数早于本机记录，请刷新后核对');
    }
    final sameAttempt = attempt == record['attempt'];
    final terminal = status == 'FAILED' || status == 'PRINTED';
    final result = record['result'] as PrintJson?;
    if (markPrinted) {
      if (!sameAttempt || status == 'QUEUED' || status == 'FAILED') {
        throw StateError('工单 #$id 状态已变化，请刷新后重试');
      }
      if (status == 'PRINTED') {
        if (job['completedSheets'] != _sheets(record).length) {
          throw StateError('工单 #$id 服务端张数与本机不符');
        }
        await store.remove(id);
        return null;
      }
    }
    if (sameAttempt && terminal && result != null) {
      final completed = job['completedSheets'];
      final total = _sheets(record).length;
      if (completed is! int || completed < 0 || completed > total) {
        throw StateError('工单回写张数无效，请核对纸面');
      }
      // 店员已按实物确认整单出齐时，允许覆盖本机先前记录的失败。
      final confirmed = status == 'PRINTED'
          ? completed == total
          : result['status'] == status &&
                result['completedSheets'] == completed;
      if (!confirmed) {
        final conflict = {
          'attempt': attempt,
          'status': status,
          'completedSheets': completed,
        };
        bool matches(Map? value) =>
            value != null &&
            conflict.entries.every((entry) => value[entry.key] == entry.value);
        if (!matches(record['resultConflict'] as Map?)) {
          await store.save({...record, 'resultConflict': conflict});
        } else if (matches(checkedConflict)) {
          await store.archiveConflict(id);
          return null;
        }
        throw StateError('服务端与本机打印结果不符，请核对纸面和系统打印队列');
      }
    }
    if (checkedConflict != null) {
      throw StateError('工单状态已变化，请刷新后重新核对');
    }
    if (!sameAttempt || status == 'QUEUED' || terminal) {
      await store.remove(id);
      return null;
    }
    if (!_matches(record, _expand(job, id))) {
      throw StateError('工单打印清单已变化，请联系运营核对');
    }
    if (markPrinted) {
      // 人工确认整单出齐，沿用下方的结果持久化与回写，不触碰系统队列。
      record = {
        ...record,
        'sheets': [
          for (final sheet in _sheets(record)) {...sheet, 'state': 'DONE'},
        ],
      };
    } else if (result != null) {
      await _report(id, result, token, count: 1);
      await store.remove(id);
      return null;
    }
    var active = false;
    for (var index = 0; index < _sheets(record).length; index++) {
      final sheet = _sheets(record)[index];
      if (sheet['state'] != 'UNCERTAIN') continue;
      final state = await _readOldQueue(sheet);
      if (state == 'ACTIVE') active = true;
      if (state == 'DONE') {
        record = _changedSheet(record, index, {'state': 'DONE'});
        await store.save(record);
      }
    }
    if (_completed(record) == _sheets(record).length) {
      await _reportCompleted(store, record, token);
      return null;
    }
    return (record, active);
  }

  Future<void> _reportCompleted(
    NativePrintStore store, PrintJson record, String token,
  ) async {
    final id = record['id'] as String;
    final result = _result(record, 'PRINTED', _completed(record));
    await store.seal(record, result);
    await _report(id, result, token, count: 1);
    await store.remove(id);
  }

  Future<String> _readOldQueue(PrintJson sheet) async {
    try {
      final status = await devices.probe(
        _config,
        sheet['printer'] as String,
        id: sheet['spoolId'] as int?,
      );
      final jobs = NativePrintDevices.jobs(status)
          .where(
            (job) =>
                job['documentName'] == sheet['documentName'] &&
                (sheet['spoolId'] == null || job['id'] == sheet['spoolId']),
          )
          .toList();
      if (jobs.length != 1) return jobs.isEmpty ? 'UNAVAILABLE' : 'ACTIVE';
      final flags = NativePrintDevices.flags(jobs.single['status']);
      if (flags.any(const {'Deleted', 'Unconfirmed', 'Aborted'}.contains)) {
        return 'UNAVAILABLE';
      }
      if (flags.contains('Transferred')) {
        return flags.any(NativePrintDevices.inProgress.contains)
            ? 'ACTIVE'
            : 'UNAVAILABLE';
      }
      if (flags.any(NativePrintDevices.done.contains)) {
        final blocked =
            flags.any(NativePrintDevices.jobFaults.containsKey) ||
            NativePrintDevices.deviceFaults(status).isNotEmpty ||
            NativePrintDevices.flags(status['printerStatus'])
                .any(NativePrintDevices.busy.contains);
        return blocked ? 'UNAVAILABLE' : 'DONE';
      }
      return 'ACTIVE';
    } catch (_) {
      return 'UNAVAILABLE';
    }
  }

  PrintJson _changedSheet(PrintJson record, int index, PrintJson changes) => {
    ...record,
    'sheets': [
      for (final (i, sheet) in _sheets(record).indexed)
        if (i == index) {...sheet, ...changes} else sheet,
    ],
  };

  PrintJson _result(
    PrintJson record,
    String status,
    int completed, [
    String? reason,
  ]) {
    final used = _sheets(record)
        .where((sheet) => sheet['printer'] is String)
        .toList();
    final detail = used
        .map((sheet) => '${sheet['kind']}=${sheet['printer']}')
        .toSet()
        .join(';');
    final summary = detail.length <= 120
        ? detail
        : '${used.length}p@${used.map((sheet) => sheet['printer']).toSet().join(',')}';
    return {
      'attempt': record['attempt'],
      'status': status,
      'completedSheets': completed,
      'printer': summary.length <= 120 ? summary : summary.substring(0, 120),
      if (reason != null)
        'reason': reason.length <= 480 ? reason : reason.substring(0, 480),
    };
  }

  // 只同步从第一张开始连续确认的进度，避免续打跳过出纸不明的照片。
  Future<void> _syncProgress(PrintJson record, String token, int count) async {
    final id = record['id'];
    final send = sendProgress;
    if (send != null) {
      try {
        final confirmed = await send(
          Uri.parse(api.base).origin,
          token,
          printId(id),
          record['attempt'] as int,
          count,
        );
        if (confirmed) return;
      } catch (_) {
        // 断线或回执超时可能发生在提交之后，以同一领取轮次和累计张数幂等补报。
      }
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final reply = await _json(
          '/jobs/$id/progress',
          token: token,
          post: true,
          body: {'attempt': record['attempt'], 'completedSheets': count},
          seconds: 2,
        );
        if (reply is! int || reply != count) {
          throw StateError('服务端未确认打印进度');
        }
        return;
      } catch (error) {
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        _log('工单 #$id 第 $count 张进度同步失败，已保存在本机，后续累计回写：$error', 'warn');
      }
    }
  }

  Future<void> _report(
    String id,
    PrintJson result,
    String token, {
    int? count,
  }) async {
    final retries = count ?? _ms('resultRetries');
    for (var i = 0; i < retries; i++) {
      try {
        final reply = printObject(
          await _json(
            '/jobs/$id/result',
            token: token,
            post: true,
            body: result,
            seconds: 10,
          ),
          '服务端未确认打印结果',
        );
        if (printId(reply['id']) != id ||
            reply['attempt'] is! int ||
            reply['attempt'] != result['attempt'] ||
            reply['status'] != result['status'] ||
            reply['completedSheets'] is! int ||
            reply['completedSheets'] != result['completedSheets']) {
          throw StateError('服务端未确认本次工单和打印张数，请核对纸面');
        }
        return;
      } catch (_) {
        if (i + 1 == retries) rethrow;
        await Future<void>.delayed(Duration(seconds: i + 1));
      }
    }
  }

  Future<void> _execute(
    PrintJson job,
    PrintJson? row,
    PrintJson config,
    String token, {
    bool ignorePaper = false,
    bool continuing = false,
    bool Function()? autoActive,
    PrintJson? previous,
    _PrintRun? selected,
  }) async {
    final id = printId(job['id']);
    final run = selected ?? _PrintRun(autoActive: autoActive);
    final printer = config['printer'] as String;
    final store = _store!;
    final manifest = _expand(job, id);
    final runId = trace?.nextRun();
    void stage(String event, [int? index]) => trace?.record(
      event,
      run: runId,
      sheet: index == null ? null : index + 1,
      total: manifest.length,
      active: _printing.length,
    );
    stage(autoActive == null ? 'manual' : previous == null ? 'claimed' : 'resuming');
    final start = job['completedSheets'] ?? 0;
    if (start is! int ||
        start < 0 ||
        start > manifest.length ||
        (continuing && (start == 0 || start == manifest.length))) {
      throw StateError('服务端打印进度无效，请核对工单');
    }
    if (previous == null) _assertStorage([id]);
    var record =
        previous ??
        {
          'version': 1,
          'id': id,
          'attempt': job['attempt'],
          'createdAt': row?['createdAt'] ?? job['createdAt'],
          'cardTail': row?['cardTail'] ?? job['cardTail'],
          'assignedPrinter': printer,
          'sheets': [
            for (final (index, sheet) in manifest.indexed)
              {...sheet, 'state': index < start ? 'DONE' : 'READY'},
          ],
        };
    await store.save(record);
    var completed = _completed(record);
    var printing = false;
    void progress() {
      _printing[printer] = {
        ...?row,
        'id': id,
        'createdAt': row?['createdAt'] ?? job['createdAt'],
        'cardTail': row?['cardTail'] ?? job['cardTail'],
        'status': 'PRINTING',
        'canPause': !run.finishing && !run.cancelRequested,
        'pausing': run.pauseRequested,
        'attempt': job['attempt'],
        'printer': printer,
        'printerLocation': config['location'],
        'totalSheets': manifest.length,
        'completedSheets': completed,
        'errorReason': '',
        if (selected != null) ...{
          'canCancel': !selected.cancelRequested && !selected.finishing,
          'printStage': selected.cancelRequested
              ? 'CANCELLING'
              : selected.finishing
              ? 'REPORTING'
              : printing
              ? 'PRINTING'
              : 'PREPARING',
        },
      };
      _emit();
    }

    // 送打前保留暂停标志，防止工作台重启后“全部开始”误收下一单。
    if (job['pauseAfterPrint'] == true) {
      try {
        _merchantHold(printer).writeAsStringSync(id, flush: true);
      } catch (_) {
        _singleFailed = true;
        _stopAutoPrinter(printer);
        throw StateError('无法保存单张打印暂停状态，已停止接单，请检查打印存储');
      }
    }
    _pausedJobs.remove(id);
    _runs[id] = run;
    progress();
    selected?.accepted.complete(snapshot());
    var singleReported = false;
    var confirmedPrefix = true;
    Directory? directory;
    final files = <String, File>{};
    HttpClient? prefetchClient;
    Future<void>? prefetch;
    try {
      PrintJson? failure;
      try {
        final temp = await Directory.systemTemp.createTemp('lvpai-dart-print-');
        directory = temp;
        Future<File> loadFile(String url, {HttpClient? client}) async {
          final cached = files[url];
          if (cached != null) return cached;
          final image = await api.printImage(
            token,
            url,
            client: client ?? selected?.downloads,
          );
          final file = await File(
            p.join(temp.path, '${files.length}${_extension(image.mime)}'),
          ).writeAsBytes(image.bytes);
          files[url] = file;
          return file;
        }

        int? retriedIndex;
        var skippedUncertain = 0;
        for (var index = 0; index < manifest.length; index++) {
          final sheet = _sheets(record)[index];
          if (sheet['state'] == 'DONE') continue;
          // Resume only unsent sheets. Never advance server progress
          // across a gap in the confirmed prefix.
          if (Platform.isWindows && autoActive != null &&
              previous != null && sheet['state'] == 'UNCERTAIN') {
            skippedUncertain++;
            confirmedPrefix = false;
            continue;
          }
          run.checkBeforeSheet();
          if (sheet['state'] != 'READY') throw StateError('有照片待核对，请先核对纸面');
          if (prefetch != null) {
            await prefetch;
            prefetch = null;
            prefetchClient?.close(force: true);
            prefetchClient = null;
          }
          stage('loading', index);
          final file = await loadFile(sheet['fileUrl'] as String);
          stage('checking_queue', index);
          run.checkBeforeSheet();
          final before = await _ready(
            config,
            printer,
            ignorePaper: ignorePaper,
            claimed: true,
            selected: run,
          );
          run.checkBeforeSheet();
          final observation = _SheetTrace((event) => stage(event, index));
          var observeEpson = false;
          if (Platform.isWindows && autoActive != null &&
              before != null && _isL8050(before)) {
            // A lost SNMP response must not disable device observation
            // for the entire sheet.
            for (var attempt = 0; attempt < 3; attempt++) {
              observation.reads++;
              final baseline = await devices.epsonResumeStatus(
                printer, diagnostic: observation.device,
              );
              if (baseline == 'NOT_READY') observation.unknown++;
              run.checkBeforeSheet();
              stage('epson_before_$baseline', index);
              if (baseline == 'READY') {
                observeEpson = NativePrintDevices.describe(before)['status'] == 'ready';
                if (!observeEpson) stage('epson_queue_busy', index);
                break;
              }
              if (baseline != 'NOT_READY') {
                throw StateError(switch (baseline) {
                  'PAPER_OUT' => '打印机缺纸',
                  'PAPER_JAM' => '打印机卡纸',
                  'OFFLINE' => '打印机离线',
                  _ => '打印机仍在打印',
                });
              }
            }
          }
          run.checkBeforeSheet();
          if (_printing[printer]?['paperIssue'] != null) progress();
          final name = 'lvpai-${sheet['kind']}-${printUuid()}';
          record = _changedSheet(record, index, {
            'state': 'UNCERTAIN',
            'printer': printer,
            'location': config['location'] ?? '',
            'spoolId': null,
            'documentName': name,
          });
          await store.save(record);
          final int? spool;
          try {
            // 保存送印意图期间也可能暂停，此时尚未调用系统打印接口。
            run.checkBeforeSheet();
            stage('submitting', index);
            spool = await devices.submit(config, sheet, file, printer, name);
            stage('submitted', index);
          } catch (error) {
            if (error is _AutoPrintPaused ||
                error is _SelectedPrintCancelled ||
                error is PrintSubmissionError && error.beforeSubmission) {
              record = _changedSheet(record, index, {
                'state': 'READY',
                'documentName': null,
              });
              await store.save(record);
            } else if (run.cancelRequested && run.mark?.printed != true) {
              await _cancelSubmittedSheet(config, printer, name, null);
            }
            rethrow;
          }
          if (spool != null) {
            record = _changedSheet(record, index, {'spoolId': spool});
            await store.save(record);
          }
          if (selected != null && !printing) {
            printing = true;
            progress();
          }
          final _SheetOutcome outcome;
          try {
            run.checkCancellation();
            if (config['printerStatusAvailable'] == true) {
              final currentSheets = _sheets(record);
              var next = index + 1;
              while (next < currentSheets.length &&
                  currentSheets[next]['state'] == 'DONE') {
                next++;
              }
              if (next < currentSheets.length &&
                  currentSheets[next]['state'] == 'READY') {
                final url = currentSheets[next]['fileUrl'] as String;
                if (!files.containsKey(url)) {
                  if (selected == null) prefetchClient = HttpClient();
                  // An unsuccessful prefetch leaves the normal download available.
                  prefetch = loadFile(
                    url,
                    client: prefetchClient,
                  ).then<void>((_) {}, onError: (Object _, StackTrace _) {});
                }
              }
            }
            stage('watching', index);
            observation.clock.start();
            outcome = await _watch(
              config,
              printer,
              name,
              spool,
              ignorePaper,
              selected: run,
              observeEpson: observeEpson,
              observation: observation,
            );
            run.checkCancellation();
            if (_printing[printer]?['paperIssue'] != null) progress();
          } catch (error) {
            if (run.cancelRequested) {
              if (run.mark?.printed != true) {
                await _cancelSubmittedSheet(config, printer, name, spool);
              }
              rethrow;
            }
            // A failed observation cannot revoke an accepted job mid-page.
            throw StateError('${_errorText(error)}。请核对纸面和系统队列');
          } finally {
            if (observation.clock.isRunning) observation.finish();
          }
          stage(outcome.name, index);
          if (outcome == _SheetOutcome.retry) {
            if (retriedIndex == index) throw StateError('卡纸后补印再次被取消');
            retriedIndex = index;
            record = _changedSheet(record, index, {
              'state': 'READY',
              'spoolId': null,
              'documentName': null,
            });
            await store.save(record);
            _log('打印机 $printer 卡纸后作业已取消，重新送打第 ${index + 1} 张');
            index--;
            continue;
          }
          if (outcome == _SheetOutcome.verified) {
            record = _changedSheet(record, index, {'state': 'DONE'});
            await store.save(record);
          }
          completed++;
          progress();
          confirmedPrefix &= outcome == _SheetOutcome.verified;
          if (completed < manifest.length && confirmedPrefix) {
            await _syncProgress(record, token, index + 1);
          }
        }
        if (skippedUncertain > 0) {
          final reason = '已续打未送照片，另有 $skippedUncertain 张出纸结果待确认';
          await store.save({...record, 'interruptionReason': reason});
          _log('工单 #$id $reason', 'warn');
          return;
        }
      } on _AutoPrintPaused {
        // 保留领取轮次与逐张进度，恢复时走原有的队列和清单校验。
        stage('paused');
        if (run.pauseRequested) {
          await store.save({...record, 'operatorPaused': true});
          _log('工单 #$id 已手动暂停（$completed/${manifest.length} 张）');
          return;
        }
        _pausedJobs[id] = printer;
        _log('工单 #$id 已暂停（$completed/${manifest.length} 张）');
        rethrow;
      } catch (error) {
        stage('sheet_error');
        final sheets = _sheets(record);
        if (run.mark case final mark?) {
          record = {...record, 'operatorCancelled': true, 'markPending': true};
          await store.save(record);
          await _finishWaitingMark(record, mark.printed, token);
          return;
        } else if (run.cancelRequested) {
          const reason = '操作员取消本单';
          if (sheets.any((sheet) => sheet['state'] == 'UNCERTAIN')) {
            throw StateError('$reason，请核对纸面和系统打印队列');
          }
          failure = _result(record, 'FAILED', completed, reason);
        } else if (sheets.any((sheet) => sheet['state'] == 'UNCERTAIN') ||
            sheets.skip(completed).any((sheet) => sheet['state'] == 'DONE') ||
            (_photoPrinters != null && RegExp('缺纸|卡纸|离线').hasMatch('$error'))) {
          throw StateError('${_errorText(error)}。本机已保留逐张记录，请核对中断工单');
        } else {
          failure = _result(
            record,
            'FAILED',
            completed,
            '$error（已完成 $completed/${manifest.length} 张）',
          );
        }
      } finally {
        run.finishing = true;
        if (selected != null) {
          selected.downloads.close(force: true);
          progress();
        }
        prefetchClient?.close(force: true);
        await prefetch;
      }
      final result = failure ?? _result(record, 'PRINTED', completed);
      await store.seal(record, result);
      stage(failure == null ? 'reporting_success' : 'reporting_failure');
      await _report(id, result, token);
      stage('reported');
      await store.remove(id);
      final report = {
        'jobId': id,
        'state': result['status'],
        ...result,
        'totalSheets': manifest.length,
      };
      _history.add(report);
      if (_history.length > 20) _history.removeAt(0);
      _log('工单 #$id ${result['status']}（$completed/${manifest.length} 张）');
      singleReported = failure == null && confirmedPrefix;
      if (failure == null) _lastError = '';
    } catch (error) {
      stage('interrupted');
      run.mark?.done.completeError(error);
      if (store.records[id] case final saved?
          when run.pauseRequested ||
              selected != null ||
              run.mark != null ||
              (Platform.isWindows && autoActive != null)) {
        // Pause on this attempt only. A restart may take new orders
        // without changing any unverified sheet in the old one.
        if (Platform.isWindows && autoActive != null && !run.cancelRequested &&
            saved['result'] == null && saved['operatorCancelled'] != true &&
            _sheets(saved).any((s) => s['state'] == 'UNCERTAIN' && s['printer'] == printer)) {
          _stopAutoPrinter(printer);
          _autoPaused = !_auto;
        }
        if (saved['result'] == null && store.error == null) {
          await store.save({
            ...saved,
            'interruptionReason': _errorText(error),
            if (run.cancelRequested) 'operatorCancelled': true,
            if (run.pauseRequested) 'operatorPaused': true,
          });
        }
      }
      rethrow;
    } finally {
      if (directory != null) await _cleanTemp(directory);
      // 仅本轮已确认出纸并成功回写的单张可继续领取。异常时保留暂停文件。
      if (job['pauseAfterPrint'] == true && !singleReported) _singleFailed = true;
      if (job['pauseAfterPrint'] == true && _canDispatch(printer) &&
          (!singleReported || _singlePrinter != printer)) {
        _stopAutoPrinter(printer);
        _autoPaused = !_auto;
        _log('单张工单 #$id 结束，打印机 $printer 已暂停接单，请在商户端恢复打印');
      }
      _runs.remove(id);
      _printing.remove(printer);
      _emit();
      if (run.mark case final mark? when !mark.done.isCompleted) {
        mark.done.complete();
      }
    }
  }

  Future<void> _cancelSubmittedSheet(
    PrintJson config,
    String printer,
    String name,
    int? spool,
  ) async {
    try {
      if (spool == null) {
        final status = await devices.probe(config, printer);
        final matches = NativePrintDevices.jobs(status)
            .where((job) => job['documentName'] == name)
            .toList();
        if (matches.length == 1) spool = matches.single['id'] as int?;
      }
      if (spool == null) throw StateError('未取得原系统作业编号');
      await devices.cancel(printer, name, spool);
    } catch (error) {
      _log('无法确认已取消系统作业，请核对系统打印队列：$error', 'warn');
    }
  }

  Future<void> _cleanTemp(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      _log('本机打印临时目录清理失败', 'warn');
    }
  }

  Future<_SheetOutcome> _watch(
    PrintJson config,
    String printer,
    String name,
    int? spool,
    bool ignorePaper, {
    _PrintRun? selected,
    required bool observeEpson,
    required _SheetTrace observation,
  }) async {
    if (config['printerStatusAvailable'] != true) {
      observation.decision = 'status_disabled';
      return _SheetOutcome.transferred;
    }
    final mac = Platform.isMacOS;
    final windowsAuto = Platform.isWindows && selected?.autoActive != null;
    final clock = observation.clock;
    final max = config['printerWatchMaxMs'] as int;
    final poll = config['printerPollMs'] as int;
    var settle = config['printerSheetSettleMs'] as int;
    int? stableSince;
    var verified = false;
    observation.write('watch_config pollMs=$poll settleMs=$settle maxMs=$max '
        'epson=$observeEpson hasSpool=${spool != null}');
    var epsonPrinting = false;
    String? lastHardware;
    String? lastQueue;
    var retryingStatus = false;
    String? paperIssue;
    var outputPossible = false;
    var retry = false;
    while (clock.elapsedMilliseconds < max) {
      selected?.checkCancellation();
      final PrintJson status;
      try {
        observation.probes++;
        status = await devices.probe(config, printer, id: mac ? spool : null);
      } catch (_) {
        observation.probeErrors++;
        observation.queue('read_failed');
        selected?.checkCancellation();
        if (!windowsAuto) rethrow;
        if (!retryingStatus) {
          _log('打印机 $printer 作业 $spool 状态读取失败，保留作业并重试查询', 'warn');
        }
        retryingStatus = true;
        stableSince = null;
        verified = false;
        retry = false;
        await Future<void>.delayed(Duration(milliseconds: poll));
        continue;
      }
      selected?.checkCancellation();
      final all = NativePrintDevices.jobs(status);
      if (spool != null &&
          all.any((job) => job['id'] == spool && job['documentName'] != name)) {
        observation.decision = 'document_mismatch';
        throw StateError('系统作业 $spool 的文档名称不匹配');
      }
      final jobs = all
          .where(
            (job) =>
                job['documentName'] == name &&
                (spool == null || job['id'] == spool),
          )
          .toList();
      final faults = NativePrintDevices.deviceFaults(
        status,
        ignorePaper: ignorePaper,
      );
      final flags = NativePrintDevices.flags(status['printerStatus']);
      final combined = {...flags};
      final cupsJob = mac && spool != null;
      final missingAfterPaper = cupsJob &&
          all.isEmpty &&
          _paperIssue(flags, paperIssue, ignorePaper) != null;
      var terminal = !mac || jobs.length == 1 || missingAfterPaper;
      for (final job in jobs) {
        final flags = NativePrintDevices.flags(job['status']);
        // Terminal IPP history can outlive the fault. A handoff does
        // not certify physical output. Never retry these sheets.
        if (cupsJob) {
          combined.addAll(flags.intersection({'PaperJam', 'PaperOut'}));
          final paper = _paperIssue(combined, paperIssue, ignorePaper);
          final ended = flags.any(const {'Deleted', 'Aborted'}.contains);
          if (ended ? paper == 'PaperJam'
              : paper != null && flags.contains('Unconfirmed')) {
            continue;
          }
        }
        // A disappearing Windows job normally means it was handed off.
        // Only retry an explicitly deleted, unprinted job after a jam.
        outputPossible |= flags.contains('Printing') ||
            flags.contains('Transferred') ||
            flags.any(NativePrintDevices.done.contains) ||
            (job['pagesPrinted'] as int? ?? 0) > 0;
        if (Platform.isWindows &&
            spool != null &&
            (paperIssue == 'PaperJam' ||
                combined.contains('PaperJam') ||
                flags.contains('PaperJam')) &&
            (flags.contains('Deleting') || flags.contains('Deleted'))) {
          if (flags.contains('Deleted')) {
            retry = !outputPossible &&
                job['pagesPrinted'] == 0 &&
                job['totalPages'] == 1;
          }
          flags.removeAll({'Deleting', 'Deleted'});
          terminal = false;
        }
        combined.addAll(flags);
        for (final flag in flags) {
          if (ignorePaper && flag == 'PaperOut') continue;
          if (NativePrintDevices.jobFaults[flag] case final reason?) {
            faults.add('作业$reason');
          }
        }
        final done =
            !flags.any(NativePrintDevices.inProgress.contains) &&
            flags.any(NativePrintDevices.done.contains);
        if (windowsAuto) {
          verified = done && faults.isEmpty;
        } else {
          verified |= done && !flags.contains('Transferred');
        }
        terminal &=
            done ||
            (!mac &&
                flags.contains('Transferred') &&
                !flags.any(NativePrintDevices.inProgress.contains));
      }
      final jobState = jobs.isEmpty ? 'absent' : verified ? 'done'
          : combined.contains('Transferred') ? 'transferred'
          : combined.contains('Printing') ? 'printing' : 'present';
      final issue = _paperIssue(combined, paperIssue, ignorePaper);
      observation.queue('${jobState}_${issue ?? (faults.isNotEmpty ? 'fault' : 'normal')}');
      if (issue != null && issue != paperIssue) {
        settle = _paperResumeMs;
        _showPaperWait(printer, issue);
      }
      paperIssue = issue;
      if (faults.isNotEmpty && issue == null) {
        if (windowsAuto &&
            combined.any(const {
              'Offline',
              'EpsonCommunication',
              'NotAvailable',
              'ServerUnknown',
              'Error',
            }.contains) &&
            !combined.any(const {'Deleted', 'Deleting', 'Aborted'}.contains)) {
          if (!retryingStatus) {
            _log('打印机 $printer 作业 $spool ${faults.toSet().join('、')}，保留作业并重试查询', 'warn');
          }
          retryingStatus = true;
          stableSince = null;
          verified = false;
          await Future<void>.delayed(Duration(milliseconds: poll));
          continue;
        }
        observation.decision = 'queue_fault';
        throw StateError('已送打印机后出现异常：$printer（${faults.toSet().join('、')}）');
      }
      retryingStatus = false;
      var ready = faults.isEmpty &&
          terminal &&
          !flags.any(NativePrintDevices.busy.contains) &&
          flags.any(const {'Normal', 'Ready', 'Idle'}.contains);
      if (ready && (issue == 'PaperJam' || (mac && issue != null))) {
        // Get-Job-Attributes only describes this sheet. Check all active
        // jobs throughout the stable window, excluding terminal history.
        final queue = mac ? await devices.probe(config, printer) : status;
        selected?.checkCancellation();
        ready = NativePrintDevices.describe(queue)['status'] == 'ready';
      }
      // EpsonNet can remove a job before physical output. Require an idle
      // baseline, a printing sample and stable idle for this submission.
      if (observeEpson && spool != null) {
        if (!_isL8050(status) || all.any((job) =>
            job['id'] != spool &&
            !NativePrintDevices.flags(job['status']).any(NativePrintDevices.done.contains))) {
          observation.write(_isL8050(status)
              ? 'epson_other_job' : 'epson_driver_changed');
          observeEpson = false;
          epsonPrinting = false;
        } else {
          observation.reads++;
          final hardware = await devices.epsonResumeStatus(
            printer, diagnostic: observation.device,
          );
          if (hardware == 'NOT_READY') observation.unknown++;
          selected?.checkCancellation();
          final queue = jobs.isEmpty ? 'absent' : verified ? 'done' : 'present';
          if (lastHardware != hardware || lastQueue != queue) {
            observation.write('epson_${hardware}_$queue');
            lastHardware = hardware;
            lastQueue = queue;
          }
          if (hardware == 'PRINTING') {
            epsonPrinting = true;
            outputPossible = true;
            retry = false;
          }
          ready &= hardware == 'READY';
          // The spooler can clear tens of seconds before the printer
          // starts. Allow a late printing signal within the sheet deadline.
          if (ready && !verified && !epsonPrinting && !retry &&
              clock.elapsedMilliseconds < min(max, 90000)) {
            ready = false;
          }
          if (hardware == 'PAPER_OUT' || hardware == 'PAPER_JAM') {
            // Clearing a jam may discard the sheet. Require fresh activity.
            epsonPrinting = false;
            verified = false;
            final fault = hardware == 'PAPER_OUT' ? 'PaperOut' : 'PaperJam';
            if (_printing[printer]?['paperIssue'] != fault) {
              _showPaperWait(printer, fault);
            }
          }
        }
      }
      if (ready) {
        stableSince ??= clock.elapsedMilliseconds;
        if (clock.elapsedMilliseconds - stableSince >= settle) {
          if (epsonPrinting) {
            observation.decision = 'device_cycle';
            return _SheetOutcome.verified;
          }
          if (retry && !outputPossible) {
            observation.decision = 'retry_deleted';
            return _SheetOutcome.retry;
          }
          if (windowsAuto && !verified) {
            observation.decision = 'unconfirmed';
            throw StateError('未确认当前照片打印完成，已暂停自动打印');
          }
          if ((issue == 'PaperJam' || (mac && issue != null)) && !verified) {
            final current = _printing[printer]!;
            final sheet = (current['completedSheets'] as int) + 1;
            _log('工单 #${current['id']} 第 $sheet 张${NativePrintDevices.faults[issue]}后出纸未确认，继续后续照片', 'warn');
          }
          observation.decision = verified ? 'queue_done' : 'transferred';
          return verified ? _SheetOutcome.verified : _SheetOutcome.transferred;
        }
      } else {
        stableSince = null;
      }
      final delay = stableSince == null || issue == null
          ? poll
          : (stableSince + settle - clock.elapsedMilliseconds).clamp(0, poll);
      await Future<void>.delayed(Duration(milliseconds: delay));
    }
    observation.decision = 'timeout';
    throw StateError('等待打印机完成超时：$printer${spool == null ? '' : '，作业 $spool'}');
  }

  Future<void> _mark(
    List ids,
    bool confirm,
    Map? attempts,
    Map? confirmationOrStatuses,
    Map? queuedCounts,
  ) async {
    final statuses = confirm ? null : confirmationOrStatuses;
    final paperCounts = confirm ? confirmationOrStatuses : null;
    final list = ids.map(printId).toSet().toList();
    if (list.isEmpty) throw StateError('请先勾选要操作的任务');
    _assertStorage(list);
    final statusById = {for (final row in _rows) '${row['id']}': row['status']};
    final allowed = confirm
        ? const {'FAILED', 'UNKNOWN'}
        : const {'FAILED', 'PRINTED'};
    if (queuedCounts != null &&
        (!confirm ||
            queuedCounts.entries.any(
              (entry) =>
                  !list.contains(entry.key) ||
                  entry.value is! int ||
                  entry.value < 1,
            ))) {
      throw StateError('待打印工单张数无效，请刷新后重新核对');
    }
    if (list.any(
      (id) =>
          statusById.containsKey(id) &&
          (queuedCounts?.containsKey(id) == true
              ? statusById[id] != 'QUEUED'
              : !allowed.contains(statusById[id])),
    )) {
      throw StateError('工单状态已变化，请刷新后重试');
    }
    if (paperCounts != null &&
        paperCounts.entries.any(
          (entry) =>
              !list.contains(entry.key) ||
              entry.value is! int ||
              entry.value < 1 ||
              entry.value > 2147483647,
        )) {
      throw StateError('实际出纸张数无效，请重新核对纸面');
    }
    if (!confirm &&
        (statuses == null ||
            statuses.length != list.length ||
            list.any((id) => !allowed.contains(statuses[id])))) {
      throw StateError('缺少原打印状态，请刷新后重新核对纸面');
    }
    if (attempts == null ||
        attempts.length != list.length ||
        list.any(
          (id) =>
              attempts[id] is! int ||
              attempts[id] < (queuedCounts?.containsKey(id) == true ? 0 : 1),
        )) {
      throw StateError('缺少本次打印次数，请刷新后重新核对纸面');
    }
    await _submitMark(list, confirm, attempts, statuses, paperCounts, queuedCounts);
  }

  Future<Object?> _submitMark(
    List<String> list, bool confirm, Map attempts, Map? statuses,
    Map? paperCounts, Map? queuedCounts,
  ) async {
    final rows = await _json(
      '/jobs/${confirm ? 'confirm-printed' : 'requeue'}',
      post: true,
      body: {
        'attempts': attempts,
        if (!confirm) 'statuses': statuses,
        'paperCounts': ?paperCounts,
        'queuedCounts': ?queuedCounts,
        'ids': [
          for (final id in list)
            if ((int.tryParse(id) ?? 9007199254740992) <= 9007199254740991)
              int.parse(id)
            else
              id,
        ],
      },
    );
    await _refresh(quiet: true);
    return rows;
  }

  Set<String> get _eligibleAutoPrinters => {
    for (final device in _devices)
      if (device['autoPrint'] == true) device['printer'] as String,
  };

  void _stopAutoPrinter(String printer) {
    if (_singlePrinter == printer) _singlePrinter = null;
    _pauseIds.remove(printer);
    _autoPrinters.remove(printer);
    _autoTimers.remove(printer)?.cancel();
    _pendingWake.remove(printer);
  }

  File _merchantHold(String printer) => File(p.join(runtime.path,
      'merchant-pause-${sha256.convert(utf8.encode(printer))}'));

  void _setAuto(bool enabled, [String? printer, bool remote = false]) {
    final eligible = _eligibleAutoPrinters;
    if (printer != null && !eligible.contains(printer)) {
      throw StateError('该打印机未参与自动派单，请检查打印设置');
    }
    if (enabled && _runs.values.any((run) => run.mark?.printed == false)) {
      throw StateError('请等待工单标记未打印完成');
    }
    if (enabled && _config['legacyExternalCommands'] == true) {
      throw StateError(NativePrintDevices.legacyCommandError);
    }
    if (enabled &&
        (_config['printerStatusAvailable'] != true || eligible.isEmpty)) {
      throw StateError('请先启用至少一台自动派单且可检查状态的打印机');
    }
    if (enabled) _assertStorage([]);
    final targets = printer == null ? eligible : {printer};
    if (enabled) {
      if (remote && printer != null) {
        final marker = _merchantHold(printer);
        if (marker.existsSync()) marker.deleteSync();
        if (_singlePrinter == printer) _singlePrinter = null;
      } else {
        targets.removeWhere((name) => _merchantHold(name).existsSync());
        if (targets.isEmpty) throw StateError('单张打印完成，请到商户端设备管理恢复打印');
      }
      _singleFailed = false;
      targets.forEach(_pauseIds.remove);
      _autoPrinters.addAll(targets);
    } else {
      targets.forEach(_stopAutoPrinter);
    }
    _autoPaused = !_auto;
    trace?.record(enabled ? 'auto_on' : 'auto_off', queues: _autoPrinters.length);
    final scope = printer == null ? '全部设备' : '打印机 $printer';
    _log('$scope 自动打印已${enabled ? '开启' : '暂停'}');
    _scheduleMonitor();
    if (enabled) targets.forEach(_wakePrinter);
    _emit();
  }

  void _schedulePrinter(String printer, int milliseconds) {
    _autoTimers[printer] = Timer(
      Duration(milliseconds: milliseconds),
      () => _wakePrinter(printer),
    );
  }

  void _wakePrinter(String printer) {
    _autoTimers.remove(printer)?.cancel();
    final singleCheck = !_canDispatch(printer);
    if (singleCheck &&
        (!_needsSingleCheck || !_eligibleAutoPrinters.contains(printer))) {
      return;
    }
    if (!_configured ||
        _closed ||
        _locked ||
        _draining) {
      return;
    }
    if (_autoWorkers.contains(printer)) {
      // 通知可能晚于服务端的空查、早于响应到达。合并到下一次检查。
      _pendingWake.add(printer);
      return;
    }
    if (_mutating || _manual || _reconciling != null) {
      _schedulePrinter(printer, 250);
      return;
    }
    _autoWorkers.add(printer);
    _track(_dispatchPrinter(printer, singleCheck: singleCheck));
    _emit();
  }

  Future<void> _dispatchPrinter(String printer, {required bool singleCheck}) async {
    final generation = _dispatchVersion;
    final baseConfig = _config;
    bool active() =>
        (_canDispatch(printer) || (singleCheck && _needsSingleCheck)) &&
        !_locked &&
        !_closed &&
        _dispatchVersion == generation &&
        _config == baseConfig;
    var refresh = false;
    try {
      final token = _token;
      final config = {...baseConfig, ..._device(printer)};
      _assertStorage([]);
      Future<bool> claimAndPrint({required bool priorityOnly}) async {
        _assertStorage([]);
        await _ready(config, printer, idle: true);
        final previous = _claimGate;
        final gate = Completer<void>();
        _claimGate = gate.future;
        await previous;
        var reserved = false;
        try {
          if (!active() || _reservedPrinters.contains(printer)) return false;
          // 在领单锁内决定归属。其他机器仍可领普通单，不分走连续单张。
          final allowSingle = _singlePrinter == null || _singlePrinter == printer;
          final onlySingles = priorityOnly || singleCheck || _singlePrinter == printer;
          if (onlySingles && !allowSingle) return false;
          _reservedPrinters.add(printer);
          reserved = true;
          // 这次请求会覆盖排队期间收到的所有通知。
          _pendingWake.remove(printer);
          final response = await _json(
            onlySingles ? '/jobs/claim-priority' : '/jobs/claim',
            post: true,
            token: token,
            body: {'scenicIds': _profile!['scenicIds'], 'supportsPauseAfterPrint': allowSingle},
          );
          if (response == null) {
            _printerErrors.remove(printer);
            if (_singlePrinter == printer && _autoPrinters.remove(printer)) {
              _autoPaused = !_auto;
              _pauseIds.remove(printer);
              _log('单张已打完，打印机 $printer 暂停接普通单，请在商户端恢复打印');
            }
            return false;
          }
          refresh = true;
          final job = printObject(response, '自动领单响应不完整');
          if (onlySingles && job['pauseAfterPrint'] != true) {
            throw StateError('单张领单返回了普通工单，已停止送印，请核对工单');
          }
          // 只记录单张归属，不改变普通派单开关。
          if (job['pauseAfterPrint'] == true && active()) {
            _singlePrinter = printer;
            _pauseIds.remove(printer);
          }
          _validateClaim(job, printId(job['id']));
          _assertStorage([printId(job['id'])]);
          gate.complete();
          await _execute(
            job,
            _rows.where((row) => '${row['id']}' == '${job['id']}').firstOrNull,
            config,
            token,
            autoActive: active,
          );
          _printerErrors.remove(printer);
          return true;
        } finally {
          if (!gate.isCompleted) gate.complete();
          if (reserved) _reservedPrinters.remove(printer);
        }
      }

      for (final id in _store!.records.keys.toList()) {
        if (singleCheck || _singlePrinter == printer) break;
        if (!active() || _manual || _reservedPrinters.contains(printer)) return;
        final record = _store!.records[id];
        if (record == null || _unsentIndexes(record, printer).isEmpty) continue;
        // 领到单张后进入下方连打循环，普通中断单等商户恢复。
        if (await claimAndPrint(priorityOnly: true)) break;
        if (!active() || _manual || _reservedPrinters.contains(printer)) return;
        final current = _store!.records[id];
        if (current == null) continue;
        final indexes = _unsentIndexes(current, printer);
        if (indexes.isEmpty) continue;
        refresh = true;
        await _recover(id, indexes, printer, null, autoActive: active);
      }
      while (active() && !_reservedPrinters.contains(printer)) {
        if (!await claimAndPrint(priorityOnly: false)) break;
      }
    } on _AutoPrintPaused {
      refresh = true;
    } catch (error) {
      refresh = true;
      if (_singlePrinter == printer) {
        _stopAutoPrinter(printer);
        _autoPaused = !_auto;
        jobsChanged();
      }
      _printerErrors[printer] = (
        message: error is _PrintNotReady
            ? error.faults.join('、')
            : error is StateError
            ? error.message
            : '$error',
        device: error is _PrintNotReady,
      );
      _log('自动派单 $printer：$error', 'warn');
      if (error is WorkstationResultError &&
          const {401, 40101, 40102}.contains(error.resultCode)) {
        _setAuto(false);
      }
      if (error is _PrintNotReady && active()) {
        _track(_probe(printer));
      }
    } finally {
      _autoWorkers.remove(printer);
      if (_pendingWake.remove(printer)) {
        _wakePrinter(printer);
      } else if (active() && _canDispatch(printer)) {
        final interval = _ms('autoPrintMs');
        _schedulePrinter(printer, _jobPush ? max(5000, interval) : interval);
      }
      _emit();
      if (refresh ||
          (_autoWorkers.isEmpty && _store?.records.isNotEmpty == true)) {
        _refreshLater();
      }
    }
  }
}

class _AutoPrintPaused implements Exception {
  const _AutoPrintPaused();
}

class _PrintRun {
  _PrintRun({this.background = false, this.autoActive});
  final bool Function()? autoActive;

  void checkBeforeSheet() {
    checkCancellation();
    if (pauseRequested || autoActive?.call() == false) throw const _AutoPrintPaused();
  }

  final bool background;
  ({bool printed, Completer<void> done})? mark;
  final accepted = Completer<PrintJson>();
  late final downloads = HttpClient();
  bool pauseRequested = false;
  bool cancelRequested = false;
  bool finishing = false;

  void checkCancellation() {
    if (cancelRequested) throw const _SelectedPrintCancelled();
  }
}

class _SelectedPrintCancelled implements Exception {
  const _SelectedPrintCancelled();
}

class _PrintNotReady extends StateError {
  _PrintNotReady(
    super.message, {
    required this.faults,
    required this.canSwitch,
  });
  final List<String> faults;
  final bool canSwitch;
}

final _previewFileRoute = RegExp(
  r'^/print-agents/jobs/[1-9]\d*/preview-files/(PHOTO|WORK|COVER)/[1-9]\d*$',
);

class _TrialPrintImage {
  _TrialPrintImage(NativePrintApi api, String token, this.url) {
    result = api.printImage(token, url, client: client);
  }

  final String url;
  final client = HttpClient();
  late final Future<({Uint8List bytes, String mime, String source})> result;
}
