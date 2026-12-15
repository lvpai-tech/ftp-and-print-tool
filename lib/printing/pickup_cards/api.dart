import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../workstation_account.dart';
import '../../workstation_time.dart';
import 'layout.dart';

enum PickupFormat {
  pdf('PDF', 'pdf'),
  excel('EXCEL', 'xlsx');

  const PickupFormat(this.code, this.extension);
  final String code, extension;
}

class PickupExportRequest {
  PickupExportRequest(this.quantity, this.codesOnly, this.format, {this.layout})
    : id = List.generate(
        16,
        (_) => _random.nextInt(256),
      ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  PickupExportRequest.restore(String saved)
    : this._fromJson(jsonDecode(saved) as Map<String, dynamic>);

  PickupExportRequest._fromJson(Map<String, dynamic> json)
    : quantity = json['quantity'] as int,
      codesOnly = json['codesOnly'] as bool,
      format = _format(json['format']),
      layout = json['layout'] == null
          ? null
          : PickupLayout.fromJson(json['layout'] as Map<String, dynamic>),
      id = json['requestId'] as String;

  static const maxQuantity = 5000;
  static final _random = Random.secure();
  final int quantity;
  final bool codesOnly;
  final PickupFormat format;
  final PickupLayout? layout;
  final String id;

  Map<String, Object> get exportFields => {
    'quantity': quantity,
    'codesOnly': codesOnly,
    'format': format.code,
    'requestId': id,
  };

  Map<String, Object> get fields => {
    ...exportFields,
    if (layout != null) 'layout': layout!.fields,
  };
}

PickupFormat _format(Object? value) =>
    PickupFormat.values.firstWhere((format) => format.code == value);

class PickupExport {
  PickupExport.fromJson(Map<String, dynamic> json)
    : this._fromSummary(json, json['export'] as Map<String, dynamic>);

  PickupExport._fromSummary(
    Map<String, dynamic> batch,
    Map<String, dynamic> summary,
  ) : batchNo = batch['batchNo'] as String,
      createdAt = batch['createdAt'] == null
          ? null
          : parseBatchCreatedAt(batch['createdAt'] as String),
      quantity = batch['quantity'] as int,
      paper = batch['paper'] == null
          ? PickupPaper.legacy
          : PickupPaper.fromJson(batch['paper'] as Map<String, dynamic>),
      format = _format(summary['format']),
      status = summary['status'] as String,
      prepared = summary['prepared'] as int,
      completedParts = summary['completedParts'] as int,
      partCount = summary['partCount'] as int,
      error = summary['errorMessage'] as String?;

  final String batchNo, status;
  final DateTime? createdAt;

  // 旧版批次由上海时区数据库生成，新版接口显式带偏移。
  static DateTime parseBatchCreatedAt(String value) {
    final hasZone = RegExp(r'(Z|[+-]\d{2}:?\d{2})$').hasMatch(value);
    return DateTime.parse(hasZone ? value : '$value+08:00').toUtc();
  }

  String get timestamp => createdAt == null
      ? '时间未提供'
      : formatWallClock(shanghaiWallClock(createdAt!));

  static int newestFirst(PickupExport a, PickupExport b) {
    final byTime = (b.createdAt?.millisecondsSinceEpoch ?? 0).compareTo(
      a.createdAt?.millisecondsSinceEpoch ?? 0,
    );
    return byTime != 0 ? byTime : b.batchNo.compareTo(a.batchNo);
  }

  final PickupFormat format;
  final PickupPaper paper;
  final int quantity, prepared, completedParts, partCount;
  final String? error;

  String get route => '/${Uri.encodeComponent(batchNo)}/${format.code}';
  bool get ready => status == 'READY';
  bool get retryable => status == 'FAILED' || status == 'EXPIRED';
  bool get active => const {'QUEUED', 'RUNNING', 'RETRY_WAIT'}.contains(status);

  String get statusLabel => switch (status) {
    'QUEUED' => '排队中',
    'RUNNING' => '处理中 · $prepared/$quantity 张 · $completedParts/$partCount 卷',
    'RETRY_WAIT' => '后台等待重试',
    'READY' => '可下载',
    'FAILED' => '生成失败',
    'EXPIRED' => '文件已过期',
    _ => '无法识别导出状态',
  };
}

class PickupFile {
  PickupFile.fromJson(Map<String, dynamic> json)
    : part = json['partNo'] as int,
      name = json['fileName'] as String,
      size = json['sizeBytes'] as int {
    if (part < 0 ||
        size <= 0 ||
        name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains(RegExp(r'[\\/:*?"<>|\x00-\x1f]'))) {
      throw const FormatException('后台返回了无效的取片卡文件信息');
    }
  }

  final int part, size;
  final String name;
}

class PickupCardsApi {
  PickupCardsApi(this.account, this.userId, this.scenicId);

  final WorkstationAccount account;
  final String userId, scenicId;

  Future<Map<String, Set<int>>> printHistory() async {
    final saved = await account.pickupPrintHistory(userId, scenicId);
    if (saved == null) return {};
    final records = jsonDecode(saved) as Map<String, dynamic>;
    return records.map(
      (key, value) => MapEntry(key, (value as List).cast<int>().toSet()),
    );
  }

  Future<void> recordPrint(
    PickupExport batch,
    int part,
    Map<String, Set<int>> history,
  ) async {
    final parts = history.remove(batch.batchNo) ?? <int>{};
    history[batch.batchNo] = parts..add(part);
    // The server exposes only the latest 30 batches per scenic area.
    while (history.length > 30) {
      history.remove(history.keys.first);
    }
    await account.savePickupPrintHistory(
      userId,
      scenicId,
      jsonEncode(history.map((key, value) => MapEntry(key, value.toList()))),
    );
  }

  Future<PickupExportRequest?> restorePending() async {
    final saved = await account.pendingPickupExport(userId, scenicId);
    return saved == null ? null : PickupExportRequest.restore(saved);
  }

  Future<PickupLayout> restoreLayout() async {
    final saved = await account.pickupCardLayout(userId, scenicId);
    return saved == null
        ? PickupLayout.standard
        : PickupLayout.fromJson(jsonDecode(saved) as Map<String, dynamic>);
  }

  Future<void> rememberLayout(PickupLayout layout) => account
      .rememberPickupCardLayout(userId, scenicId, jsonEncode(layout.fields));

  Future<void> remember(PickupExportRequest? request) =>
      account.rememberPickupExport(
        userId,
        scenicId,
        request == null ? null : jsonEncode(request.fields),
      );

  Future<List<PickupExport>> recent() async {
    final result = await account.requestPickupCards(scenicId, '');
    return (result['exports'] as List)
        .cast<Map<String, dynamic>>()
        .map(PickupExport.fromJson)
        .toList();
  }

  Future<PickupExport> submit(PickupExportRequest request) async {
    final layout = request.layout;
    final export = {'scenicId': scenicId, ...request.exportFields};
    final batch = PickupExport.fromJson(
      await account.requestPickupCards(
        scenicId,
        layout == null
            ? ''
            : layout.grid == null
            ? '/layout'
            : '/a4',
        body: layout == null
            ? export
            : {'export': export, 'layout': layout.fields},
        post: true,
      ),
    );
    if (layout != null && !batch.paper.matches(layout.outputPaper)) {
      throw const FormatException('后台返回的批次纸型与提交的排版不符');
    }
    return batch;
  }

  Future<Uint8List> sample(PickupLayout layout, {bool codesOnly = true}) async {
    final response = await account.requestPickupCards(
      scenicId,
      layout.grid == null ? '/layout/preview' : '/a4/preview',
      body: {'layout': layout.fields, 'codesOnly': codesOnly},
      post: true,
    );
    final paper = PickupPaper.fromJson(
      response['paper'] as Map<String, dynamic>,
    );
    if (!paper.matches(layout.outputPaper)) {
      throw const FormatException('试打样张纸型与当前排版不符');
    }
    final bytes = base64Decode(response['pdf'] as String);
    if (bytes.length < 5 ||
        ascii.decode(bytes.sublist(0, 5), allowInvalid: true) != '%PDF-') {
      throw const FormatException('后台未返回有效的试打 PDF');
    }
    return bytes;
  }

  Future<PickupExport> retry(PickupExport batch) async => PickupExport.fromJson(
    await account.requestPickupCards(scenicId, batch.route, post: true),
  );

  Future<List<PickupFile>> files(PickupExport batch) async {
    final result = await account.requestPickupCards(scenicId, batch.route);
    final details = PickupExport.fromJson(result);
    if (!details.paper.matches(batch.paper)) {
      throw const FormatException('批次纸型信息已变化，请刷新导出记录');
    }
    if (!details.ready) {
      throw StateError('文件仍在生成或已过期，请刷新导出记录');
    }
    final files = (result['files'] as List)
        .cast<Map<String, dynamic>>()
        .map(PickupFile.fromJson)
        .toList();
    if (files.isEmpty) throw StateError('后台未返回取片卡文件');
    return files;
  }

  Future<void> download(
    PickupExport batch,
    PickupFile file,
    File target,
  ) async {
    final signed = await account.requestPickupCards(
      scenicId,
      '${batch.route}/files/${file.part}',
    );
    final uri = Uri.tryParse(signed['url'] as String? ?? '');
    if (uri == null ||
        uri.scheme != 'https' ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw StateError('后台未返回有效的取片卡下载地址');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw StateError('文件下载失败（HTTP ${response.statusCode}），请重试');
      }
      final sink = target.openWrite();
      var received = 0;
      try {
        await sink.addStream(
          response.timeout(const Duration(seconds: 30)).map((chunk) {
            received += chunk.length;
            if (received > file.size) throw StateError('下载的文件超过预期大小');
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      if (received != file.size) throw StateError('文件下载不完整，请重试');
    } on IOException {
      throw StateError('无法下载或保存取片卡文件，请检查网络和保存位置');
    } on TimeoutException {
      throw StateError('下载取片卡文件超时，请重试');
    } finally {
      client.close(force: true);
    }
  }
}
