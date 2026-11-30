import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'print_api.dart';

const cupsSocket = '/private/var/run/cupsd';
typedef _Attribute = (int, String, List<Object>);
typedef _Group = (int, Map<String, List<Object>>);

class PrintCups {
  static const environment = {'CUPS_SERVER': cupsSocket, 'LC_ALL': 'C'};
  static const _deviceFaults = {
    'media-empty': 'PaperOut',
    'media-needed': 'PaperOut',
    'media-jam': 'PaperJam',
    'paused': 'Paused',
    'moving-to-paused': 'Paused',
    'offline': 'Offline',
    'shutdown': 'Offline',
    'service-off-line': 'Offline',
    'door-open': 'DoorOpen',
    'cover-open': 'DoorOpen',
    'toner-empty': 'NoToner',
    'marker-supply-empty': 'NoToner',
    'output-area-full': 'OutputBinFull',
    'interlock-open': 'DoorOpen',
  };

  static int jobId(String output, String printer) {
    final pattern = RegExp(
      r'(?:^|[^\w.-])' + RegExp.escape(printer) + r'-([1-9]\d*)\b',
      caseSensitive: false,
    );
    final ids = pattern
        .allMatches(output)
        .map((match) => int.tryParse(match[1]!))
        .toSet();
    if (ids.length == 1 && ids.single != null && ids.single! <= 0x7fffffff) {
      return ids.single!;
    }
    throw StateError('系统未返回可核对的 CUPS 作业编号');
  }

  Future<(int, List<_Group>)> _call(
    int operation,
    String printer, {
    int? id,
    List<String> fields = const [],
    bool list = false,
  }) async {
    if (printer.isEmpty ||
        RegExp(r'[\s/#?]').hasMatch(printer) ||
        printer == '.' ||
        printer == '..') {
      throw StateError('缺少有效的 CUPS 打印队列');
    }
    if (id != null && (id < 1 || id > 0x7fffffff)) {
      throw StateError('无效的 CUPS 作业编号');
    }
    final resource = '/printers/${Uri.encodeComponent(printer)}';
    final attributes = <_Attribute>[
      (0x47, 'attributes-charset', ['utf-8']),
      (0x48, 'attributes-natural-language', ['en']),
      (0x45, 'printer-uri', ['ipp://localhost$resource']),
      if (id != null) (0x21, 'job-id', [id]),
      (0x42, 'requesting-user-name', [Platform.environment['USER'] ?? '']),
      if (list) (0x21, 'limit', [50]),
      if (fields.isNotEmpty) (0x44, 'requested-attributes', fields),
    ];
    final data = BytesBuilder()..add([1, 1, 0, operation, 0, 0, 0, 1, 1]);
    for (final (tag, key, values) in attributes) {
      for (var i = 0; i < values.length; i++) {
        final name = i == 0 ? utf8.encode(key) : const <int>[];
        final item = values[i];
        final value = item is int
            ? (ByteData(4)..setInt32(0, item)).buffer.asUint8List()
            : utf8.encode(item as String);
        data.add([tag, name.length >> 8, name.length & 255]);
        data.add(name);
        data.add([value.length >> 8, value.length & 255]);
        data.add(value);
      }
    }
    data.addByte(3);
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionFactory = (_, _, _) => Socket.startConnect(
      InternetAddress(cupsSocket, type: InternetAddressType.unix),
      0,
    );
    try {
      return await (() async {
        final request = await client.postUrl(
          Uri.parse('http://localhost$resource'),
        );
        request.followRedirects = false;
        request.headers.set('Content-Type', 'application/ipp');
        request.contentLength = data.length;
        request.add(data.takeBytes());
        final response = await request.close();
        if (response.statusCode != 200) {
          throw StateError('无法读取 CUPS（HTTP ${response.statusCode}）');
        }
        final bytes = BytesBuilder();
        await for (final chunk in response) {
          bytes.add(chunk);
          if (bytes.length > 1024 * 1024) throw StateError('CUPS 响应超出大小限制');
        }
        return _decode(bytes.takeBytes());
      })().timeout(const Duration(seconds: 5));
    } finally {
      client.close(force: true);
    }
  }

  (int, List<_Group>) _decode(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    if (bytes.length < 9 || data.getInt32(4) != 1) {
      throw StateError('CUPS 返回无效 IPP 响应');
    }
    var offset = 8;
    final groups = <_Group>[];
    String? name;
    Uint8List field() {
      if (offset + 2 > bytes.length) throw StateError('CUPS IPP 属性不完整');
      final length = data.getUint16(offset);
      offset += 2;
      if (offset + length > bytes.length) throw StateError('CUPS IPP 属性不完整');
      final value = Uint8List.sublistView(bytes, offset, offset + length);
      offset += length;
      return value;
    }

    while (offset < bytes.length) {
      final tag = bytes[offset++];
      if (tag == 3) return (data.getUint16(2), groups);
      if (tag <= 15) {
        groups.add((tag, {}));
        name = null;
        continue;
      }
      final key = field();
      final value = field();
      if (key.isNotEmpty) name = utf8.decode(key);
      if (name == null || groups.isEmpty) throw StateError('CUPS IPP 属性无效');
      final Object? decoded = switch (tag) {
        0x21 ||
        0x23 when value.length == 4 => ByteData.sublistView(value).getInt32(0),
        0x22 when value.length == 1 && value[0] <= 1 => value[0] == 1,
        0x41 || 0x42 || 0x44 => utf8.decode(value),
        _ => null,
      };
      if (decoded != null) {
        groups.last.$2.putIfAbsent(name, () => []).add(decoded);
      }
    }
    throw StateError('CUPS IPP 响应缺少结束标记');
  }

  Set<String> _faults(List<Object> reasons) => {
    for (final reason in reasons.cast<String>())
      if (_deviceFaults[reason.replaceFirst(
            RegExp(r'-(error|warning|report)$'),
            '',
          )]
          case final flag?)
        flag
      else if (reason.endsWith('-error'))
        'Error',
  };

  Future<PrintJson> probe(String printer, int? id) async {
    final replies = await Future.wait([
      _call(
        0x0b,
        printer,
        fields: [
          'printer-state',
          'printer-state-reasons',
          'printer-is-accepting-jobs',
        ],
      ),
      _call(
        id == null ? 0x0a : 0x09,
        printer,
        id: id,
        list: id == null,
        fields: ['job-id', 'job-state', 'job-state-reasons', 'job-name'],
      ),
    ]);
    final (deviceCode, deviceGroups) = replies[0];
    final (jobCode, jobGroups) = replies[1];
    if (deviceCode >= 0x100 ||
        (jobCode >= 0x100 && !(id != null && jobCode == 0x406))) {
      throw StateError('无法读取 CUPS 打印机或作业状态');
    }
    final device = deviceGroups.where((group) => group.$1 == 4).firstOrNull?.$2;
    final state = device?['printer-state']?.firstOrNull;
    final reasons = device?['printer-state-reasons'];
    final accept = device?['printer-is-accepting-jobs']?.firstOrNull;
    if (![3, 4, 5].contains(state) ||
        reasons == null ||
        reasons.isEmpty ||
        accept is! bool) {
      throw StateError('CUPS 未返回完整的打印机状态');
    }
    final flags = _faults(reasons);
    if (!accept) flags.add('NotAvailable');
    if (state == 5 && flags.isEmpty) flags.add('Paused');
    if (state == 4) flags.add('Printing');
    if (flags.isEmpty) flags.add('Idle');
    return {
      'printer': printer,
      'printerStatus': flags.join(', '),
      'jobs': [
        if (jobCode != 0x406)
          for (final (tag, attrs) in jobGroups)
            if (tag == 2) _job(attrs, flags),
      ],
    };
  }

  PrintJson _job(Map<String, List<Object>> attrs, Set<String> printer) {
    final id = attrs['job-id']?.firstOrNull;
    final state = attrs['job-state']?.firstOrNull;
    final reasons = attrs['job-state-reasons'];
    if (id is! int ||
        id < 1 ||
        state is! int ||
        state < 3 ||
        state > 9 ||
        reasons == null ||
        reasons.isEmpty) {
      throw StateError('CUPS 未返回有效的作业状态');
    }
    final flags = _faults(reasons);
    if (state == 9 && reasons.contains('queued-in-device')) {
      flags.add('Unconfirmed');
    }
    if (state == 4) flags.add('Paused');
    if (state == 6 && flags.isEmpty && !printer.contains('PaperOut')) {
      flags.add('Blocked');
    }
    if (state == 7) flags.add('Deleted');
    if (state == 8 || reasons.contains('job-completed-with-errors')) {
      flags.add('Error');
    }
    if (state == 9 &&
        !flags.contains('Unconfirmed') &&
        !flags.contains('Error')) {
      flags.add('Complete');
    }
    return {
      'id': id,
      'documentName': attrs['job-name']?.firstOrNull ?? '',
      'status': flags.isEmpty
          ? (state == 3 ? 'Pending' : 'Processing')
          : flags.join(', '),
    };
  }

  Future<bool> cancel(String printer, int id) async =>
      (await _call(8, printer, id: id)).$1 < 0x100;

  Future<String> media(String printer) async {
    final (status, groups) = await _call(
      0x0b,
      printer,
      fields: ['media-supported'],
    );
    if (status >= 0x100) throw StateError('无法读取 CUPS 纸型');
    final supported =
        groups
            .where((group) => group.$1 == 4)
            .firstOrNull
            ?.$2['media-supported']
            ?.cast<String>() ??
        [];
    const standard = 'na_index-4x6_4x6in';
    if (supported.contains(standard)) return standard;
    final match = supported
        .where(
          RegExp(
            r'^(?:4x6|(?:[a-z][a-z0-9.-]*_)+(?:4x6in|101\.6x152\.4mm|102x152mm))$',
            caseSensitive: false,
          ).hasMatch,
        )
        .firstOrNull;
    if (match == null) throw StateError('CUPS 未报告支持 6 寸纸（4×6 英寸）');
    return match;
  }
}
