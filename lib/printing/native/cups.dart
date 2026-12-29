import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'print_api.dart';

const cupsSocket = '/private/var/run/cupsd';
typedef _Transport = ({String label, String? host});
typedef _Attribute = (int, String, List<Object>);
typedef _Group = (int, Map<String, List<Object>>);

final class CupsPrintRejected extends StateError {
  CupsPrintRejected(super.message);
}

class PrintCups {
  PrintCups({this.connectionFactory, this.checkPort = _checkPort});

  static const communicationCode = 'com.epson.COM_001-error';
  final Future<bool> Function(String) checkPort;
  final _firstWarning = <String, int>{};
  final _lastSubmitted = <String, int>{};

  static Future<bool> _checkPort(String host) async {
    final socket = await Socket.connect(
      host,
      9100,
      timeout: const Duration(seconds: 2),
    );
    socket.destroy();
    return true;
  }

  final Future<ConnectionTask<Socket>> Function(Uri, String?, int?)?
  connectionFactory;

  static const _deviceFaults = {
    'media-empty': 'PaperOut',
    'media-needed': 'PaperOut',
    'media-jam': 'PaperJam',
    'paused': 'Paused',
    'moving-to-paused': 'Paused',
    'offline': 'Offline',
    'shutdown': 'Offline',
    'service-off-line': 'Offline',
    'printer-unreachable': 'Offline',
    'door-open': 'DoorOpen',
    'cover-open': 'DoorOpen',
    'toner-empty': 'NoToner',
    'marker-supply-empty': 'NoToner',
    'output-area-full': 'OutputBinFull',
    'interlock-open': 'DoorOpen',
  };

  Future<(int, List<_Group>)> _call(
    int operation,
    String? printer, {
    int? id,
    bool completed = false,
    List<String> fields = const [],
    List<_Attribute> operationAttributes = const [],
    List<_Attribute> jobAttributes = const [],
    File? document,
  }) async {
    if (printer != null &&
        (printer.isEmpty ||
            RegExp(r'[\s/#?]').hasMatch(printer) ||
            printer == '.' ||
            printer == '..')) {
      throw StateError('缺少有效的 CUPS 打印队列');
    }
    if (id != null && (id < 1 || id > 0x7fffffff)) {
      throw StateError('无效的 CUPS 作业编号');
    }
    final resource = printer == null
        ? '/'
        : '/printers/${Uri.encodeComponent(printer)}';
    final attributes = <_Attribute>[
      (0x47, 'attributes-charset', ['utf-8']),
      (0x48, 'attributes-natural-language', ['en']),
      if (printer != null) (0x45, 'printer-uri', ['ipp://localhost$resource']),
      if (id != null) (0x21, 'job-id', [id]),
      (0x42, 'requesting-user-name', [Platform.environment['USER'] ?? '']),
      if (operation == 0x0a)
        (0x44, 'which-jobs', [completed ? 'completed' : 'not-completed']),
      if (completed) (0x21, 'limit', [1]),
      if (fields.isNotEmpty) (0x44, 'requested-attributes', fields),
      ...operationAttributes,
    ];
    final data = BytesBuilder()
      ..add([1, 1, operation >> 8, operation & 255, 0, 0, 0, 1, 1]);
    void addAttributes(List<_Attribute> fields) {
      for (final (tag, key, values) in fields) {
        for (var i = 0; i < values.length; i++) {
          final name = i == 0 ? utf8.encode(key) : const <int>[];
          final value = switch (values[i]) {
            final int number => (ByteData(
              4,
            )..setInt32(0, number)).buffer.asUint8List(),
            final bool flag => [flag ? 1 : 0],
            final List<int> bytes => bytes,
            final String string => utf8.encode(string),
            _ => throw StateError('无效的 IPP 请求属性'),
          };
          data.add([tag, name.length >> 8, name.length & 255]);
          data.add(name);
          data.add([value.length >> 8, value.length & 255]);
          data.add(value);
        }
      }
    }

    addAttributes(attributes);
    if (jobAttributes.isNotEmpty) {
      data.addByte(2);
      addAttributes(jobAttributes);
    }
    data.addByte(3);
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionFactory =
        connectionFactory ??
        (_, _, _) => Socket.startConnect(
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
        request.contentLength = data.length + (await document?.length() ?? 0);
        request.add(data.takeBytes());
        if (document != null) await request.addStream(document.openRead());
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
      })().timeout(
        document == null
            ? const Duration(seconds: 5)
            : const Duration(minutes: 2),
      );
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
        0x32 when value.length == 9 => _resolutionLabel(value),
        0x45 when name == 'device-uri' => _transport(
          utf8.decode(value, allowMalformed: true),
        ),
        _ when name == 'device-uri' => null,
        0x41 || 0x42 || 0x44 => utf8.decode(value),
        _ => null,
      };
      if (decoded != null) {
        groups.last.$2.putIfAbsent(name, () => []).add(decoded);
      }
    }
    throw StateError('CUPS IPP 响应缺少结束标记');
  }

  static String? _resolutionLabel(Uint8List value) {
    final data = ByteData.sublistView(value);
    final horizontal = data.getInt32(0);
    final vertical = data.getInt32(4);
    if (horizontal < 1 || vertical < 1) return null;
    return switch (value[8]) {
      3 => '$horizontal x $vertical',
      4 => '$horizontal x $vertical dpcm',
      _ => null,
    };
  }

  Future<PrintJson> photoCapabilities(String printer) async {
    final (status, groups) = await _call(
      0x0b,
      printer,
      fields: [
        'printer-resolution-default',
        'printer-resolution-supported',
        'print-quality-supported',
        'printer-make-and-model',
        'media-type-supported',
      ],
    );
    final attributes = groups.where((group) => group.$1 == 4).firstOrNull?.$2;
    if (status >= 0x100 || attributes == null) {
      throw StateError('无法读取 CUPS 打印能力');
    }
    final high = attributes['print-quality-supported']?.contains(5) == true;
    final driver = attributes['printer-make-and-model']?.firstOrNull;
    final epson = driver == 'EPSON L8050 Series';
    final media = attributes['media-type-supported'] ?? [];
    final resolutions = attributes['printer-resolution-supported'] ?? [];
    return {
      'photoOptions': {
        'media': [
          if (epson) ...['0', '13'].where(media.contains),
        ],
        'quality': [
          for (final value in [4, 5])
            if (attributes['print-quality-supported']?.contains(value) == true)
              '$value',
        ],
        'bidirectional': [
          if (epson) ...['0', '1'],
        ],
        'resolution': resolutions
            .whereType<String>()
            .where(RegExp(r'^\d+ x \d+$').hasMatch)
            .toList(),
      },
      if (attributes['printer-resolution-default']?.firstOrNull
          case final String resolution)
        'defaultResolution': resolution,
      'resolutions': resolutions,
      'high': high,
      if (driver is String && driver.isNotEmpty) 'driverName': driver,
      'epsonPhotoPreset': high && epson && media.contains('13'),
    };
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

  // Never expose the URI or credentials in diagnostics.
  static _Transport? _transport(String address) {
    final uri = Uri.tryParse(address);
    final label = switch (uri?.scheme) {
      'usb' => 'USB',
      'ipp' => 'IPP',
      'ipps' => 'IPPS',
      'dnssd' || 'mdns' => 'Bonjour',
      'socket' => 'TCP/IP',
      'lpd' => 'LPD',
      'smb' => 'SMB',
      _ => null,
    };

    if (label == null || uri == null) return null;
    final direct =
        uri.scheme == 'socket' &&
        uri.userInfo.isEmpty &&
        (!uri.hasPort || uri.port == 9100) &&
        uri.host.isNotEmpty;
    return (label: label, host: direct ? uri.host : null);
  }

  static bool _cleanCompletion(Map<String, List<Object>> job) {
    final reasons = job['job-state-reasons'];
    return job['job-state']?.firstOrNull == 9 &&
        reasons != null &&
        reasons.isNotEmpty &&
        reasons.every(const {'none', 'job-completed-successfully'}.contains);
  }

  // Only inspect the newest terminal job. Never skip past a cancellation,
  // failed job or unconfirmed handoff to find an older success.
  Future<bool> _canResume(String printer, _Transport port) async {
    final host = port.host;
    final started = _firstWarning[printer]!;
    try {
      final (code, groups) = await _call(
        0x0a,
        printer,
        completed: true,
        fields: [
          'job-id',
          'job-state',
          'job-state-reasons',
          'time-at-completed',
        ],
      );
      final jobs = groups.where((g) => g.$1 == 2);
      if (code != 0 || jobs.length != 1) return false;
      final job = jobs.single.$2;
      final id = job['job-id']?.firstOrNull;
      final time = job['time-at-completed']?.firstOrNull;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      if (id is! int ||
          id < 1 ||
          id < (_lastSubmitted[printer] ?? 1) ||
          !_cleanCompletion(job) ||
          time is! int ||
          time > now ||
          now - time > 300) {
        return false;
      }
      // A Bonjour service name isn't a TCP host. Require a fresh transfer
      // after the warning rather than guessing a network address.
      if (_lastSubmitted[printer] == 0 && time <= started) return false;
      if (host == null) return time > started || id == _lastSubmitted[printer];
      return await checkPort(host);
    } on Exception {
      return false;
    } on StateError {
      return false;
    }
  }

  Future<PrintJson> probe(String printer, int? id) async {
    final replies = await Future.wait([
      _call(
        0x0b,
        printer,
        fields: [
          'printer-state',
          'printer-state-reasons',
          'printer-is-accepting-jobs',
          'printer-make-and-model',
          'device-uri',
        ],
      ),
      _call(
        id == null ? 0x0a : 0x09,
        printer,
        id: id,
        fields: [
          'job-id',
          'job-state',
          'job-state-reasons',
          'job-name',
          'time-at-creation',
          'printer-resolution',
        ],
      ),
    ]);
    final (deviceCode, deviceGroups) = replies[0];
    final (jobCode, jobGroups) = replies[1];
    // Get-Job-Attributes may report not-found or gone after history expiry.
    final missing = id != null && (jobCode == 0x406 || jobCode == 0x407);
    if (deviceCode >= 0x100 || (jobCode >= 0x100 && !missing)) {
      throw StateError('无法读取 CUPS 打印机或作业状态');
    }
    if (id != null && !missing) {
      final jobs = jobGroups.where((group) => group.$1 == 2);
      if (jobs.length != 1 || jobs.single.$2['job-id']?.firstOrNull != id) {
        throw StateError('CUPS 未返回匹配的作业状态');
      }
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
    final port = device?['device-uri']?.firstOrNull;
    final flags = _faults(reasons);
    final jobs = [
      if (!missing)
        for (final (tag, attrs) in jobGroups)
          if (tag == 2) _job(attrs, flags),
    ];
    final communication =
        reasons.length == 1 &&
        reasons.single == communicationCode &&
        device?['printer-make-and-model']?.firstOrNull ==
            'EPSON L8050 Series' &&
        port is _Transport &&
        (port.host != null || port.label == 'Bonjour') &&
        accept &&
        state != 5;
    if (communication) {
      _firstWarning.putIfAbsent(
        printer,
        () => DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      // A targeted lookup can only observe an existing sheet. It cannot
      // authorise a new submission, or treat a missing job as complete.
      final observed = id == null || missing ? null : jobs.single['status'];
      final pending = observed == 'Pending' || observed == 'Processing';
      final completed =
          observed == 'Complete' &&
          _cleanCompletion(jobGroups.firstWhere((group) => group.$1 == 2).$2);
      final resume =
          id == null &&
          state == 3 &&
          jobs.isEmpty &&
          await _canResume(printer, port);
      flags.remove('Error');
      if (pending) flags.add('Printing');
      if (!pending && !completed && !resume) flags.add('EpsonCommunication');
    } else if (id == null) {
      _firstWarning.remove(printer);
      _lastSubmitted.remove(printer);
    }
    if (state == 5 && flags.isEmpty) flags.add('Paused');
    if (!accept) flags.add('RejectingJobs');
    if (state == 4) flags.add('Printing');
    if (flags.isEmpty) flags.add('Idle');
    return {
      'printer': printer,
      'printerStatus': flags.join(', '),
      if (device?['printer-make-and-model']?.firstOrNull case final String model
          when model.trim().isNotEmpty)
        'driver': model.trim(),
      if (port is _Transport) 'portType': port.label,
      if (communication) 'communicationCode': communicationCode,
      'jobs': jobs,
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
      if (state == 8 || state == 9) flags.add('Aborted');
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
      // This client talks to local cupsd, which records Unix seconds here.
      if (attrs['time-at-creation']?.firstOrNull case final int seconds
          when seconds > 0)
        'submittedAt': DateTime.fromMillisecondsSinceEpoch(
          seconds * 1000,
          isUtc: true,
        ).toIso8601String(),
      if (attrs['printer-resolution']?.firstOrNull case final String resolution)
        'resolution': resolution,
      'status': flags.isEmpty
          ? (state == 3 ? 'Pending' : 'Processing')
          : flags.join(', '),
    };
  }

  Future<bool> cancel(String printer, int id) async =>
      (await _call(8, printer, id: id)).$1 < 0x100;

  Future<List<String>> list() async => [
    for (final row in await listDetailed()) row['Name']!,
  ];

  Future<List<Map<String, String>>> listDetailed() async {
    final (status, groups) = await _call(
      0x4002,
      null,
      fields: [
        'printer-name',
        'printer-info',
        'printer-make-and-model',
        'printer-location',
      ],
    );
    // CUPS reports not-found when no local destinations are installed.
    if (status == 0x406) return [];
    if (status >= 0x100) throw StateError('无法读取 CUPS 打印队列');
    return [
      for (final (tag, attributes) in groups)
        if (tag == 4)
          if (attributes['printer-name']?.firstOrNull case final String name)
            {
              'Name': name,
              if (attributes['printer-info']?.firstOrNull
                  case final String info)
                'Description': info,
              if (attributes['printer-location']?.firstOrNull
                  case final String location)
                'Location': location,
              'DriverName':
                  switch (attributes['printer-make-and-model']?.firstOrNull) {
                    final String model => model,
                    _ => '',
                  },
            },
    ];
  }

  Future<int> submit(
    String printer,
    File file,
    String title, {
    required String media,
    required String format,
    int? orientation,
    bool epsonPhotoPreset = false,
    Map<String, String> photoOptions = const {},
    bool epsonDriver = false,
  }) async {
    final quality = photoOptions['quality'];
    final photoMedia = photoOptions['media'];
    final bidirectional = photoOptions['bidirectional'];
    final resolution = photoOptions['resolution'];
    final dimensions = resolution?.split(' x ').map(int.parse).toList();
    final ippResolution = dimensions == null
        ? null
        : (ByteData(9)
                ..setInt32(0, dimensions[0])
                ..setInt32(4, dimensions[1])
                ..setUint8(8, 3))
              .buffer
              .asUint8List();
    // A failed / indeterminate submission cannot reuse an older success.
    if (_firstWarning.containsKey(printer)) {
      _firstWarning[printer] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      _lastSubmitted[printer] = 0;
    }
    final (status, groups) = await _call(
      2,
      printer,
      operationAttributes: [
        (0x42, 'job-name', [title]),
        (0x49, 'document-format', [format]),
        if (orientation == null || epsonPhotoPreset || photoOptions.isNotEmpty)
          (0x22, 'ipp-attribute-fidelity', [true]),
      ],
      jobAttributes: [
        (0x21, 'copies', [1]),
        (0x44, 'media', [media]),
        (0x44, 'sides', ['one-sided']),
        (0x44, 'print-scaling', [orientation == null ? 'none' : 'fit']),
        if (orientation != null) (0x23, 'orientation-requested', [orientation]),
        if (epsonPhotoPreset) ...[
          (0x23, 'print-quality', [5]),
          // Epson L8050 PPD's Premium Glossy photo preset.
          (0x42, 'MediaType', ['13']),
          (0x42, 'EPIJ_Medi', ['13']),
          (0x42, 'EPIJ_Mode', ['3']),
          (0x42, 'EPIJ_Qual', ['306']),
          (0x42, 'EPIJ_OPT_Bi_D', ['1']),
        ],
        if (quality != null) ...[
          (0x23, 'print-quality', [int.parse(quality)]),
          if (epsonDriver) ...[
            (0x42, 'EPIJ_Mode', ['3']),
            (0x42, 'EPIJ_Qual', [quality == '5' ? '306' : '303']),
          ],
        ],
        if (photoMedia != null) ...[
          (0x42, 'MediaType', [photoMedia]),
          (0x42, 'EPIJ_Medi', [photoMedia]),
        ],
        if (bidirectional != null) (0x42, 'EPIJ_OPT_Bi_D', [bidirectional]),
        if (ippResolution != null)
          (0x32, 'printer-resolution', [ippResolution]),
        if (dimensions != null && epsonDriver)
          (0x42, 'Resolution', ['${dimensions[0]}x${dimensions[1]}dpi']),
      ],
      document: file,
    );
    if (status == 0x506) throw CupsPrintRejected('CUPS 队列拒收作业');
    if (status >= 0x400 && status < 0x500) {
      throw CupsPrintRejected('CUPS 拒绝送打（IPP $status）');
    }
    final id = groups
        .where((group) => group.$1 == 2)
        .firstOrNull
        ?.$2['job-id']
        ?.firstOrNull;
    // Do not arm a cut if CUPS substituted an original-size PDF attribute.
    if (orientation == null && status != 0) {
      throw StateError('无法确认 CUPS 已按原尺寸送打，请核对系统队列和出纸');
    }
    if (status >= 0x100 || id is! int || id < 1) {
      throw StateError('CUPS 未返回可核对的作业编号，请核对系统队列');
    }
    if (_firstWarning.containsKey(printer)) _lastSubmitted[printer] = id;
    return id;
  }

  Future<List<String>> _mediaSupported(String printer) async {
    final (status, groups) = await _call(
      0x0b,
      printer,
      fields: ['media-supported'],
    );
    if (status >= 0x100) throw StateError('无法读取 CUPS 纸型');
    return groups
            .where((group) => group.$1 == 4)
            .firstOrNull
            ?.$2['media-supported']
            ?.cast<String>() ??
        [];
  }

  Future<String> media(String printer) async {
    final supported = await _mediaSupported(printer);
    const standard = 'na_index-4x6_4x6in';
    if (supported.contains(standard)) return standard;
    final match =
        supported
            .where(
              RegExp(
                r'^(?:4x6|4x6in|Photo4x6|w288h432|101\.6x152\.4mm|102x152mm|(?:[a-z][a-z0-9.-]*_)+(?:4x6in|101\.6x152\.4mm|102x152mm))$',
                caseSensitive: false,
              ).hasMatch,
            )
            .firstOrNull ??
        supported
            .where(
              RegExp(
                r'^(?:4x6|Photo4x6|w288h432)\.(?:Borderless|FullBleed)(?:\..+)?$',
                caseSensitive: false,
              ).hasMatch,
            )
            .firstOrNull;
    if (match == null) throw StateError('CUPS 未报告支持 6 寸纸（4×6 英寸）');
    return match;
  }

  Future<String?> pickupMedia(
    String printer,
    double width,
    double height,
  ) async {
    final supported = await _mediaSupported(printer);
    // Prefer ordinary A4 over borderless variants that may enlarge the image.
    if (width == 210 && height == 297) {
      for (final standard in ['iso_a4_210x297mm', 'A4', 'iso_a4']) {
        final match = supported
            .where((name) => name.toLowerCase() == standard.toLowerCase())
            .firstOrNull;
        if (match != null) return match;
      }
    }
    final pattern = RegExp(
      r'(?:^|_)(\d+(?:\.\d+)?)x(\d+(?:\.\d+)?)(mm|in)?$',
      caseSensitive: false,
    );
    (double, double)? dimensions(String name) {
      final match = pattern.firstMatch(name);
      if (match == null) return null;
      final factor = match[3]?.toLowerCase() == 'in' ? 25.4 : 1.0;
      return (
        double.parse(match[1]!) * factor,
        double.parse(match[2]!) * factor,
      );
    }

    (double, double)? minimum, maximum;
    for (final name in supported) {
      if (width == 210 &&
          height == 297 &&
          RegExp(
            r'borderless|fullbleed|nmgn',
            caseSensitive: false,
          ).hasMatch(name)) {
        continue;
      }
      final size = dimensions(name);
      if (size == null) continue;
      if (name.startsWith('custom_min_')) {
        minimum = size;
      } else if (name.startsWith('custom_max_')) {
        maximum = size;
      } else if ((size.$1 - width).abs() < .1 &&
          (size.$2 - height).abs() < .1) {
        return name;
      }
    }
    if (minimum != null &&
        maximum != null &&
        width >= minimum.$1 &&
        width <= maximum.$1 &&
        height >= minimum.$2 &&
        height <= maximum.$2) {
      return 'Custom.${width}x${height}mm';
    }
    return null;
  }
}
