part of 'print_runtime.dart';

Future<void> _writePrintZip(Archive archive, String target) =>
    Isolate.run(() async {
      final bytes = ZipEncoder().encode(archive, level: 0);
      final temp = File('$target.${printUuid()}.tmp');
      try {
        await temp.writeAsBytes(bytes, flush: true);
        await temp.rename(target);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    });

extension _PrintOperations on NativePrintRuntime {
  List<PrintJson> get _devices =>
      _photoPrinters ??
      [
        if (_printer.isNotEmpty)
          {
            'printer': _printer,
            'location': '',
            'autoPrint': true,
            if (!Platform.isMacOS) 'printDpi': _config['printDpi'],
            'highPrintQuality': _config['highPrintQuality'],
            'epsonPhotoPreset': _config['epsonPhotoPreset'],
            'macPhotoOptions': _config['macPhotoOptions'],
          },
      ];

  bool _matchesDates(PrintJson row) {
    if (_query['printStatus'] != 'UNPRINTED') return false;
    final from = DateTime.tryParse('${_query['createdFrom']}');
    final to = DateTime.tryParse('${_query['createdTo']}');
    if (from == null && to == null) return true;
    final date = DateTime.tryParse('${row['createdAt']}');
    return date != null &&
        (from == null || !date.isBefore(from)) &&
        (to == null || !date.isAfter(to));
  }

  void _clearPage() {
    _hasListResult = false;
    _page = {
      'list': [],
      'total': 0,
      'pageNum': _query['pageNum'],
      'pageSize': _query['pageSize'],
    };
    if (_query['printStatus'] == 'UNPRINTED' && _pointsCache != null) {
      _page['printPoints'] = _pointsCache;
    }
    _issues = null;
    _listError = _issuesError = '';
  }

  void _track(Future<dynamic> future) {
    _reads.add(future);
    unawaited(
      future
          .then<void>((_) {}, onError: (Object _) {})
          .whenComplete(() => _reads.remove(future)),
    );
  }

  void _refreshLater() {
    if (_configured && !_locked && !_closed) _track(_refresh(quiet: true));
  }

  void _schedule() {
    _singleTimer?.cancel();
    _listTimer?.cancel();
    if (!_configured || _locked || _closed) return;
    _listTimer = Timer.periodic(Duration(milliseconds: _ms('listRefreshMs')), (
      _,
    ) {
      if (!_listing) _refreshLater();
    });
    if (readOnly) return;
    _singleTimer = Timer.periodic(
      Duration(milliseconds: _ms('autoPrintMs')),
      (_) {
        if (!_busy && !_mutating) _checkSingles();
      },
    );
    _scheduleMonitor();
  }

  Map<String, String> _pageParams(PrintJson query) => {
    'pageNum': '${query['pageNum']}',
    'pageSize': '${query['pageSize']}',
    if ('${query['createdFrom']}'.isNotEmpty)
      'createdFrom': '${query['createdFrom']}',
    if ('${query['createdTo']}'.isNotEmpty)
      'createdTo': '${query['createdTo']}',
  };

  Future<void> _queryJobs(PrintJson patch) async {
    final status = '${patch['printStatus'] ?? _query['printStatus']}'
        .toUpperCase();
    if (!const {
      'ALL',
      'PRINTED',
      'UNPRINTED',
      'FAILED',
      'GENERATING',
    }.contains(status)) {
      throw StateError('打印状态筛选无效');
    }
    int number(String key, int upper) =>
        (int.tryParse('${patch[key] ?? _query[key]}') ?? 1).clamp(1, upper);
    final next = {
      ..._query,
      'printStatus': status,
      'pageNum': number('pageNum', 0x7fffffff),
      'pageSize': number('pageSize', 100),
      'issuePage': number('issuePage', 0x7fffffff),
      for (final key in ['createdFrom', 'createdTo', 'printPointId', 'search'])
        if (patch.containsKey(key)) key: '${patch[key] ?? ''}',
    };
    final changed = next.entries.any(
      (entry) => _query[entry.key] != entry.value,
    );
    _query = next;
    if (changed) _clearPage();
    await _refresh();
  }

  Future<PrintJson> _fetchPage(
    PrintJson query,
    String status,
    String token,
  ) async {
    final params = _pageParams(query);
    final generating = status == 'GENERATING';
    if (!generating) params['printStatus'] = status;
    if (status == 'UNPRINTED' || status == 'EXCEPTIONS') {
      for (final key in ['printPointId', 'search']) {
        if ((query[key] ?? '') != '') params[key] = query[key].toString();
      }
    }
    final route = generating ? '/generating' : '/jobs';
    final page = printObject(
      await _json('$route?${Uri(queryParameters: params).query}', token: token),
      '打印任务列表响应不完整',
    );
    if (page['list'] is! List ||
        page['total'] is! int ||
        page['pageNum'] is! int ||
        page['pageSize'] is! int ||
        (page['list'] as List).any(
          (row) =>
              row is! PrintJson ||
              (generating &&
                  (row['receiptId'] is! String ||
                      DateTime.tryParse('${row['submittedAt']}') == null)),
        )) {
      throw StateError('打印任务列表响应不完整');
    }
    return page;
  }

  Future<void> _refresh({bool quiet = false}) async {
    if (!_configured || _locked || _closed) return;
    final version = ++_queryVersion;
    final query = _query;
    final token = _token;
    final store = _store;
    final status = query['printStatus'] as String;
    _listing = true;
    _emit();
    final exceptions = _refreshIssues(version, query, token);
    try {
      final page = await _fetchPage(query, status, token);
      if (version != _queryVersion) return;
      final rows = <PrintJson>[];
      for (final entry in (page['list'] as List).cast<PrintJson>()) {
        final locations = entry['status'] == 'PRINTED'
            ? await store?.locations(printId(entry['id']), entry['attempt'])
            : null;
        rows.add({
          ...entry,
          if (locations != null && locations.isNotEmpty)
            'pickupLocations': locations,
        });
      }
      if (version != _queryVersion) return;
      if (status == 'UNPRINTED') _pointsCache = page['printPoints'] as List?;
      _page = {...page, 'list': rows};
      _listError = '';
    } catch (error) {
      if (version != _queryVersion) return;
      _listError = '$error';
      _log(_listError, 'error');
      if (!quiet) rethrow;
    } finally {
      await exceptions;
      if (version == _queryVersion) {
        _hasListResult = true;
        _listing = false;
        _startReconcile();
        _emit();
      }
    }
  }

  Future<void> _refreshIssues(
    int version,
    PrintJson query,
    String token,
  ) async {
    if (query['printStatus'] != 'UNPRINTED') return;
    try {
      final params = {...query, 'pageNum': query['issuePage'], 'pageSize': 10};
      var page = await _fetchPage(params, 'EXCEPTIONS', token);
      final last = max(1, ((page['total'] as int) / 10).ceil());
      if (version != _queryVersion) return;
      if ((params['pageNum'] as int) > last) {
        page = await _fetchPage(
          {...params, 'pageNum': last},
          'EXCEPTIONS',
          token,
        );
      }
      if (version != _queryVersion) return;
      _query['issuePage'] = page['pageNum'];
      _issues = page;
      _issuesError = '';
    } catch (error) {
      if (version == _queryVersion) _issuesError = '$error';
    }
  }

  Future<PrintJson> _preview(String id, {bool reprint = false}) async {
    final raw = printObject(
      await _json(
        '/jobs/$id/preview${reprint ? '?reprint=true&versioned=true' : ''}',
      ),
      '任务预览响应不完整',
    );
    if (printId(raw['id']) != id || raw['items'] is! List) {
      throw StateError('任务预览响应不完整');
    }
    return {
      'id': id,
      'selectionRevision': raw['selectionRevision'],
      'totalSheets': raw['totalSheets'],
      'items': [
        for (final (index, item)
            in (raw['items'] as List).cast<PrintJson>().indexed)
          {
            ...item,
            'index': index + 1,
            'copies': item['copies'] ?? 1,
            'label': item['label'] ?? item['kind'],
          },
      ],
    };
  }

  static final _thumbnailRoute = RegExp(
    r'^/print-agents/generating/[1-9]\d*/original-thumbnails/[1-9]\d*$',
  );

  Future<PrintJson> _previewImage(String url) async {
    final uri = Uri.parse(url);
    final job = _previewFileRoute.hasMatch(uri.path);
    if (uri.hasAuthority || (!job && !_thumbnailRoute.hasMatch(uri.path))) {
      throw StateError('预览地址无效');
    }
    final revision = uri.queryParameters['reprintRevision'];
    if (revision != null &&
        (!job || !RegExp(r'^[a-f0-9]{64}$').hasMatch(revision))) {
      throw StateError('重打清单版本无效，请重新打开选片');
    }
    final thumb = uri.queryParameters['thumbnail'] == 'true';
    final route = _thumbnailRoute.hasMatch(uri.path)
        ? '${uri.path}/url'
        : "${uri.path.replaceFirst('/preview-files/', '/preview-thumbnails/')}/url?width=${thumb ? 160 : 1200}"
              "${revision == null ? '' : '&reprintRevision=$revision'}";
    final token = _token;
    for (var attempt = 0; attempt < 8; attempt++) {
      final data = await api.json(token, route);
      if (data is! PrintJson) throw StateError('预览链接响应无效');
      final url = Uri.tryParse('${data['url'] ?? ''}');
      final expiresAt = DateTime.tryParse('${data['expiresAt'] ?? ''}');
      if (data['status'] == 'READY' &&
          url != null &&
          url.scheme == 'https' &&
          url.hasAuthority &&
          url.userInfo.isEmpty &&
          !url.hasFragment &&
          expiresAt != null &&
          expiresAt.isAfter(DateTime.now())) {
        return {'url': url.toString(), 'expiresAt': data['expiresAt']};
      }
      final retry = data['retryAfterMs'];
      if (data['status'] != 'PREPARING' ||
          retry is! int ||
          retry < 800 ||
          retry > 5000) {
        throw StateError('预览链接响应无效');
      }
      if (attempt < 7) {
        await Future<void>.delayed(Duration(milliseconds: retry));
      }
    }
    throw StateError('图片正在准备，请稍后重试');
  }

  Future<PrintJson> _zip(String id, String target) async {
    if (!p.isAbsolute(target) || p.extension(target).toLowerCase() != '.zip') {
      throw StateError('请选择 ZIP 保存路径');
    }
    final token = _token;
    final PrintJson manifest;
    try {
      manifest = printObject(
        await _json('/jobs/$id/zip-manifest', token: token),
        '工单下载清单不完整',
      );
    } on TimeoutException {
      throw StateError('读取工单下载清单超时，请重试');
    }
    final raw = manifest['items'];
    if (manifest['id'] != id || raw is! List || raw.isEmpty) {
      throw StateError('工单下载清单不完整');
    }
    final gatewayPath = RegExp(
      '^/print-agents/jobs/$id/preview-files/(COVER|PHOTO|WORK)/[1-9][0-9]*\$',
    );
    final items = <({String url, String kind, bool signedCos})>[];
    for (final (index, value) in raw.indexed) {
      final item = printObject(value, '工单下载条目不完整');
      final url = item['url'];
      final kind = item['kind'];
      final signedCos = item['source'] == 'COS';
      final expiresAt = DateTime.tryParse('${item['expiresAt']}');
      if (url is! String ||
          kind is! String ||
          kind.isEmpty ||
          !(signedCos
              ? validPrintCosUrl(Uri.tryParse(url)) &&
                    expiresAt != null &&
                    expiresAt.isAfter(DateTime.now())
              : item['source'] == 'GATEWAY' && gatewayPath.hasMatch(url))) {
        throw StateError('第 ${index + 1} 张图片的下载链接无效或已过期');
      }
      items.add((url: url, kind: kind, signedCos: signedCos));
    }
    const concurrency = 6;
    final files = List<ArchiveFile?>.filled(items.length, null);
    final active = <HttpClient>{};
    var next = 0;
    var completed = 0;
    var stopped = false;
    onZipProgress(0, items.length, false);

    Future<ArchiveFile> download(int index) async {
      final item = items[index];
      for (var attempt = 0; ; attempt++) {
        final client = HttpClient();
        active.add(client);
        try {
          final image = await api.image(
            token,
            item.url,
            client: client,
            timeoutOnInactivity: true,
            signedCos: item.signedCos,
          );
          final kind = item.kind.replaceAll(
            RegExp(r'[^\w\u4e00-\u9fff-]+'),
            '_',
          );
          return ArchiveFile.noCompress(
            '${'${index + 1}'.padLeft(2, '0')}-$kind${_extension(image.mime)}',
            image.bytes.length,
            image.bytes,
          );
        } catch (error) {
          final status = error is WorkstationResultError
              ? error.resultCode
              : null;
          final stalled = error is TimeoutException;
          final retryable =
              stalled ||
              error is SocketException ||
              error is HttpException ||
              const {408, 500, 502, 503, 504}.contains(status);
          if (!stopped && attempt == 0 && retryable) continue;
          final detail = stalled
              ? '连续 45 秒未收到数据'
              : '下载失败${status == null ? '' : '（HTTP $status）'}';
          throw StateError('第 ${index + 1} 张图片$detail，请重试');
        } finally {
          client.close(force: true);
          active.remove(client);
        }
      }
    }

    Future<void> downloadNext() async {
      while (!stopped && next < items.length) {
        final index = next++;
        final file = await download(index);
        if (stopped) return;
        files[index] = file;
        onZipProgress(++completed, items.length, false);
      }
    }

    try {
      await Future.wait(
        List.generate(min(concurrency, items.length), (_) => downloadNext()),
        eagerError: true,
      ).timeout(
        const Duration(minutes: 10),
        onTimeout: () => throw StateError(
          '下载 ZIP 超时（已下载 $completed / ${items.length} 张），请重试',
        ),
      );
    } finally {
      stopped = true;
      for (final client in active) {
        client.close(force: true);
      }
    }
    final archive = Archive();
    for (final file in files) {
      archive.addFile(file!);
    }
    onZipProgress(completed, items.length, true);
    await _writePrintZip(archive, target);
    return {'jobId': id, 'count': items.length, 'path': target};
  }

  String _extension(String mime) => switch (mime) {
    'image/png' => '.png',
    'image/webp' => '.webp',
    _ => '.jpg',
  };

  Future<dynamic> _batch(String method, List<dynamic> args) {
    const routes = {
      'listBatchStations': ('', '', 0, 0, -1),
      'listPhotoBatches': ('', 'query', 1, 0, -1),
      'correctPhotoBatch': ('/corrections', 'station', 2, 0, 1),
      'previewPhotoBatchSplit': ('/split-preview', 'query', 1, 0, -1),
      'savePhotoBatchSplit': ('/splits', 'query', 2, 0, 1),
      'movePhotoBatchPhoto': ('/moves', 'query', 2, 0, 1),
      'regroupPhotoBatches': ('/regroup', 'query', 2, 0, 1),
      'removePhotoBatch': ('/removals', 'query', 2, 0, 1),
      'getBatchCreativeSets': ('/creative-sets', 'photo', 3, 0, -1),
      'getBatchPhotoCapture': ('/capture', 'photo', 2, 0, -1),
      'removeBatchPhoto': ('/removals', 'photo', 3, 0, 2),
    };
    final route = routes[method];
    if (route == null) throw StateError('不支持的打印操作');
    final (suffix, type, scopeIndex, stationIndex, bodyIndex) = route;
    final scope = args.elementAtOrNull(scopeIndex);
    var token = _token;
    if (scope != null) {
      final requested = printObject(scope, '打印档案无效');
      if (_personnel != null &&
          requested['scenicId'] != _personnel!['scenicId']) {
        throw StateError('拍摄点不属于当前工作景区');
      }
      final profile = _allowed(_profiles)
          .where((row) => row['id'] == requested['profileId'])
          .firstOrNull;
      if (profile == null ||
          (requested['scenicId'] != null &&
              !(profile['scenicIds'] as List).contains(
                requested['scenicId'],
              ))) {
        throw StateError('拍摄点所属景区的打印档案已变更，请重新打开取片批次');
      }
      token = _tokens[profile['id']]!;
    }
    const prefix = '/photo-batches/stations';
    if (type.isEmpty) return _json(prefix, token: token);
    final station = args[stationIndex];
    final query = type == 'query' ? printObject(station, '批次时间范围无效') : null;
    final id = printId(query == null ? station : query['stationId']);
    final photo = type == 'photo' ? '/photos/${printId(args[1])}' : '';
    final parameters = method == 'getBatchCreativeSets'
        ? '?cardId=${printId(args[2])}'
        : query == null
        ? ''
        : '?${Uri(queryParameters: {
            for (final key in [
              'from',
              'to',
              if (method == 'previewPhotoBatchSplit') ...['beforePhotoId', 'afterPhotoId'],
            ]) key: query[key] as String,
          }).query}';
    return _json(
      '$prefix/$id$photo$suffix$parameters',
      token: token,
      post: bodyIndex >= 0,
      body: bodyIndex >= 0 ? args[bodyIndex] : null,
      seconds:
          const {
            'correctPhotoBatch',
            'savePhotoBatchSplit',
            'removePhotoBatch',
          }.contains(method)
          ? 120
          : 30,
    );
  }

  void _cancelQuickChecks() {
    for (final timer in _quickChecks.values) {
      timer.cancel();
    }
    _quickChecks.clear();
  }

  // One extra read per Windows incident. Never release a held queue,
  // override status flags, or interrupt observation of an existing job.
  void _quickCheck(String printer, PrintJson reading, PrintJson? before) {
    bool eligible(PrintJson? value) =>
        value?['workOffline'] == false &&
        const {0x02, 0x80, 0x82}.contains(value?['windowsStatus']);
    bool monitoring() => _visible || _autoPrinters.contains(printer);
    if (!eligible(reading) || !monitoring()) {
      _quickChecks.remove(printer)?.cancel();
      return;
    }
    if (eligible(before) || _quickChecks.containsKey(printer)) return;
    final config = _config;
    _quickChecks[printer] = Timer(const Duration(seconds: 2), () {
      _quickChecks.remove(printer);
      if (_closed ||
          _locked ||
          _draining ||
          _mutating ||
          _config != config ||
          !_configured ||
          _printing.containsKey(printer) ||
          _reservedPrinters.contains(printer) ||
          !monitoring()) {
        return;
      }
      _track(_probe(printer));
    });
  }

  void _scheduleMonitor() {
    _monitorTimer?.cancel();
    if (_closed ||
        _locked ||
        !_configured ||
        _config['printerStatusAvailable'] != true ||
        (!_auto && !_visible && !_reporting)) {
      return;
    }
    void refresh() {
      if (_mutating || _locked || _closed) return;
      for (final device in _devices) {
        final printer = device['printer'] as String;
        if (_printing.containsKey(printer) ||
            (!_visible && !_reporting && !_autoPrinters.contains(printer))) {
          continue;
        }
        _track(_probe(printer));
      }
    }

    _monitorTimer = Timer.periodic(
      Duration(seconds: _visible ? 5 : (_auto ? 15 : 30)),
      (_) => refresh(),
    );
    refresh();
  }

  Future<List<PrintJson>> _listReadyTrialPrinters(String previous) async {
    if (previous != _printer) throw StateError('默认打印机已变更，请重新试印');
    final config = _config;
    final queues = (await devices.list(true)).whereType<Map>();
    final ready = await Future.wait([
      for (final queue in queues)
        if (queue['Name'] case final String name when name != previous)
          (() async {
            try {
              if (await devices.photoQueueReady(config, name)) {
                return PrintJson.from(queue);
              }
            } catch (_) {
              // A queue without usable status or photo paper cannot be offered.
            }
            return null;
          })(),
    ]);
    if (_config != config || _locked || _closed) {
      throw StateError('打印配置已变更，请重新试印');
    }
    return ready.nonNulls.toList();
  }

  Future<PrintJson> _switchTrialPrinter(String previous, String next) async {
    _assertCanSwitch();
    if (previous != _printer) throw StateError('默认打印机已变更，请重新试印');
    if (next == previous ||
        !(await devices.list(false)).contains(next) ||
        !await devices.photoQueueReady(_config, next)) {
      throw StateError('所选打印机已不可用，请重新检测');
    }
    if (_draining || _locked || _closed) throw StateError('工作台正在退出或已锁定');
    final configured = _photoPrinters;
    await _persist({
      ..._raw,
      'printer': next,
      if (configured == null) ...{
        'highPrintQuality': false,
        'epsonPhotoPreset': false,
        'macPhotoOptions': null,
      } else if (!configured.any((row) => row['printer'] == next))
        'photoPrinters': [
          ...configured,
          {
            'printer': next,
            'location': '',
            'highPrintQuality': false,
            'autoPrint': false,
          },
        ],
    });
    return snapshot();
  }

  // Viewing the OS queue must not wake dispatch or change the recovery state.
  Future<PrintJson> _readSystemPrintQueue(
    String printer,
    Object? profile,
  ) async {
    final config = _config;
    final device = _devices.where((d) => d['printer'] == printer).firstOrNull;
    if (device == null ||
        profile == null ||
        profile != _profile?['id'] ||
        config['printerStatusAvailable'] != true ||
        _draining) {
      throw StateError('当前打印档案无法读取该队列');
    }
    final clock = Stopwatch()..start();
    final raw = await devices.probe(config, printer);
    if (_locked || _closed || _draining || _config != config) {
      throw StateError('打印配置已变更，请重新打开队列');
    }
    final jobs = NativePrintDevices.jobs(raw);
    // Only correlate against this profile's persisted per-sheet submission.
    // The spooler can reuse job IDs. Never expose document names to the UI.
    final matches = <String, List<PrintJson>>{};
    for (final record in _store!.records.values) {
      final sheets = _sheets(record);
      for (final (index, sheet) in sheets.indexed) {
        final name = sheet['documentName'];
        if (sheet['printer'] != printer || name is! String || name.isEmpty) {
          continue;
        }
        (matches[name] ??= []).add({
          'spoolId': sheet['spoolId'],
          'order': record['id'],
          'sheet': index + 1,
          'total': sheets.length,
        });
      }
    }
    final nameCounts = <String, int>{};
    for (final job in jobs) {
      if (job['documentName'] case final String name) {
        nameCounts[name] = (nameCounts[name] ?? 0) + 1;
      }
    }
    final queue = <PrintJson>[];
    for (final job in jobs) {
      final flags = NativePrintDevices.flags(job['status']);
      final active = flags.any(NativePrintDevices.inProgress.contains);
      if (!active &&
          !flags.any(NativePrintDevices.jobFaults.containsKey) &&
          (flags.any(NativePrintDevices.done.contains) ||
              flags.contains('Transferred'))) {
        continue;
      }
      if (flags.contains('Deleted') && !active) continue;
      final name = job['documentName'];
      final candidates = matches[name];
      final match = candidates?.length == 1 && nameCounts[name] == 1
          ? candidates!.single
          : null;
      final faults = flags
          .map((f) => NativePrintDevices.jobFaults[f])
          .whereType<String>();
      final status = switch (flags) {
        _ when flags.contains('Deleting') => '正在删除',
        _ when faults.isNotEmpty => faults.join('、'),
        _ when flags.contains('Printing') => '打印中',
        _ when flags.contains('Processing') => '处理中',
        _ when flags.contains('Spooling') => '正在送入队列',
        _ when flags.isEmpty || flags.contains('Pending') => '等待中',
        _ => '状态未知',
      };
      queue.add({
        'id': job['id'] as int,
        'status': status,
        'issue': faults.isNotEmpty,
        if (job['submittedAt'] case final String time
            when DateTime.tryParse(time) != null)
          'submittedAt': time,
        if (match != null &&
            (match['spoolId'] == null || match['spoolId'] == job['id'])) ...{
          'order': match['order'],
          'sheet': match['sheet'],
          'total': match['total'],
        },
      });
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    return {
      'printer': printer,
      'location': device['location'],
      'autoPrint': device['autoPrint'],
      ...NativePrintDevices.describe(raw),
      'checkedAt': now,
      'lastReadAt': now,
      'elapsedMs': clock.elapsedMilliseconds,
      'driver': raw['driver'],
      'portType': raw['portType'],
      'reportedFlags': raw['printerStatus'],
      if (raw['windowsStatus'] is int) ...{
        'windowsStatus': raw['windowsStatus'],
        'workOffline': raw['workOffline'],
      },
      'jobs': queue,
    };
  }

  Future<PrintJson> _probe(String printer, {bool manual = false}) {
    if (!_devices.any((device) => device['printer'] == printer) ||
        _config['printerStatusAvailable'] != true) {
      throw StateError('当前打印档案未配置该队列的状态检查');
    }
    final existing = _probing[printer];
    if (existing != null) return existing;
    final config = _config;
    final watch = Stopwatch()..start();
    final future =
        (() async {
          PrintJson? raw;
          String? failure;
          try {
            raw = await devices.probe(config, printer);
          } catch (error) {
            // Never store exception text: it may include paths, credentials or command output.
            final code = RegExp(r'\(Win32 (\d{1,10})\)').firstMatch('$error');
            failure = switch (error) {
              _ when code != null => 'Win32 ${code[1]}',
              TimeoutException() => 'Timeout',
              OSError() => 'OS ${error.errorCode}',
              FileSystemException(osError: final os?) => 'OS ${os.errorCode}',
              StateError() when error.message.contains('超时') => 'Timeout',
              FormatException() => 'InvalidResponse',
              _ => 'ReadFailed',
            };
          }
          if (_config != config || _closed || _locked) {
            throw StateError('打印配置已变更，请重新检测');
          }
          final before = _printerStates[printer];
          final description = NativePrintDevices.describe(raw);
          final now = DateTime.now().millisecondsSinceEpoch;
          final changed =
              before?['status'] != description['status'] ||
              before?['reasonCode'] != description['reasonCode'] ||
              before?['failure'] != failure ||
              before?['reason'] != description['reason'] ||
              before?['workOffline'] != raw?['workOffline'];
          final issue = const {
            'offline',
            'fault',
            'unavailable',
          }.contains(description['status']);
          final device = _devices.firstWhere((d) => d['printer'] == printer);
          final reading = {
            'printer': printer,
            'autoPrint': device['autoPrint'],
            'failure': ?failure,
            if (issue) ...{
              'since': changed ? now : before?['since'] ?? now,
              'occurrences': changed
                  ? 1
                  : (before?['occurrences'] as int? ?? 0) + 1,
            },
            'eventAt': changed || manual ? now : before?['eventAt'],
            'location': device['location'],
            'profileId': _profile?['id'],
            ...description,
            'checkedAt': now,
            'lastReadAt': raw != null ? now : before?['lastReadAt'],
            'elapsedMs': watch.elapsedMilliseconds,
            'reportedFlags': raw?['printerStatus'] ?? '',
            // 驱动可能在空闲队列中保留已完成的作业历史。
            if (raw != null)
              'queued': description['status'] == 'ready' ? 0 : NativePrintDevices.jobs(raw).length,
            if (raw?['windowsStatus'] is int) ...{
              'windowsStatus': raw?['windowsStatus'],
              'workOffline': raw?['workOffline'],
            },
            'driver': raw?['driver'] ?? before?['driver'],
            'portType': raw?['portType'] ?? before?['portType'],
          };
          if (raw != null &&
              raw['windowsStatus'] is int &&
              NativePrintDevices.jobs(raw).isEmpty) {
            _quickCheck(printer, reading, before);
          } else {
            _quickChecks.remove(printer)?.cancel();
          }
          _printerStates[printer] = reading;
          if (_printerErrors[printer]?.device == true) {
            if (reading['status'] == 'ready') {
              _printerErrors.remove(printer);
            } else {
              _printerErrors[printer] = (
                message: description['reason'] as String,
                device: true,
              );
            }
          }
          if (changed || manual) {
            final recovered =
                before?['since'] != null && reading['status'] == 'ready';
            await _writeDiagnostic(
              {
                ...reading,
                if (changed && before?['since'] != null) ...{
                  'previousSince': before!['since'],
                  'previousCount': before['occurrences'],
                },
              },
              recovered
                  ? (manual ? '手动重检恢复' : '恢复就绪')
                  : manual
                  ? '手动重检'
                  : '状态变化',
            );
          }
          if (_autoPrinters.contains(printer) &&
              reading['status'] == 'ready' &&
              const {'offline', 'fault'}.contains(before?['status'])) {
            _wakePrinter(printer);
            await _writeDiagnostic(reading, '恢复派单检查');
          }
          _emit();
          return reading;
        })().whenComplete(() {
          _probing.remove(printer);
        });
    _probing[printer] = future;
    return future;
  }

  Directory get _diagnosticDirectory =>
      Directory(p.join(runtime.path, 'printer-diagnostics'));
  List<File> _diagnosticFiles() => !_diagnosticDirectory.existsSync()
      ? []
      : (_diagnosticDirectory
            .listSync(followLinks: false)
            .whereType<File>()
            .where(
              (file) =>
                  RegExp(r'^\d{4}-\d{2}-\d{2}-\d{16}\.ndjson$')
                      .hasMatch(p.basename(file.path)),
            )
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path)));

  String get _diagnosticScope => sha256
      .convert(utf8.encode(jsonEncode([api.base, _profile?['id']])))
      .toString();

  Future<void> _writeDiagnostic(PrintJson reading, String action) async {
    try {
      final now = DateTime.now().toUtc();
      final day = now.toIso8601String().substring(0, 10);
      final cutoff = now
          .subtract(const Duration(days: 7))
          .toIso8601String()
          .substring(0, 10);
      final directory = _diagnosticDirectory..createSync(recursive: true);
      final files = _diagnosticFiles();
      final line =
          '\n${jsonEncode({
            'at': now.toIso8601String(),
            'action': action,
            'adapter': 'Dart',
            if (reading['windowsStatus'] is int) ...{'windowsStatus': reading['windowsStatus'], 'workOffline': reading['workOffline'] == true},
            'scope': _diagnosticScope,
            for (final key in ['since', 'occurrences', 'previousSince', 'previousCount'])
              if (reading[key] is int) key: reading[key],
            for (final key in ['printer', 'status', 'reasonCode', 'failure', 'reason', 'reportedFlags', 'driver', 'portType']) key: '${reading[key] ?? ''}'.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').split('').take(160).join(),
            'elapsedMs': reading['elapsedMs'],
          })}\n';
      final size = utf8.encode(line).length;
      var total = files.fold(size, (sum, file) => sum + file.lengthSync());
      while (files.isNotEmpty &&
          (p.basename(files.first.path).substring(0, 10).compareTo(cutoff) <
                  0 ||
              total > 5 * 1024 * 1024)) {
        final old = files.removeAt(0);
        total -= old.lengthSync();
        old.deleteSync();
      }
      final latest = files.lastOrNull;
      final file =
          latest != null &&
              p.basename(latest.path).startsWith(day) &&
              latest.lengthSync() + size <= 256 * 1024
          ? latest
          : File(
              p.join(
                directory.path,
                '$day-${now.microsecondsSinceEpoch.toString().padLeft(16, '0')}.ndjson',
              ),
            );
      file.writeAsStringSync(line, mode: FileMode.append);
    } catch (_) {
      _log('写入打印机诊断失败', 'warn');
    }
  }

  String _diagnostics() {
    final lines = <String>[
      '生成于 ${DateTime.now().toUtc().toIso8601String()} · 自动打印${_auto ? '开启' : '关闭'}',
    ];
    String format(PrintJson row) =>
        '${row['at'] ?? ''} 打印机「${row['printer']}」${row['action'] ?? '当前状态'}：${row['status']} ${row['reportedFlags'] ?? ''}';
    lines.addAll(_printerStates.values.map(format));
    final names = _devices.map((row) => row['printer'] as String).toSet();
    try {
      lines.addAll(_diagnosticEvents(names).reversed.map(format));
    } catch (_) {
      lines.add('历史诊断读取失败');
    }
    return lines.join('\n');
  }

  List<PrintJson> _diagnosticEvents(Set<String> names) {
    final cutoff = DateTime.now().subtract(const Duration(days: 7));
    final scope = _diagnosticScope;
    final recent = <PrintJson>[];
    try {
      for (final file in _diagnosticFiles().reversed) {
        for (final line in file.readAsLinesSync().reversed.where(
          (line) => line.isNotEmpty && line.length < 4096,
        )) {
          try {
            final row = jsonDecode(line);
            if (row is PrintJson &&
                row['scope'] == scope &&
                names.contains(row['printer']) &&
                (DateTime.tryParse('${row['at']}')?.isAfter(cutoff) ?? false)) {
              recent.add(row);
            }
          } on FormatException {
            continue;
          }
          if (recent.length >= 100) break;
        }
        if (recent.length >= 100) break;
      }
    } on FileSystemException {
      throw StateError('历史诊断读取失败');
    }
    return recent;
  }
}
