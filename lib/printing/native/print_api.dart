import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../workstation_result_error.dart';

typedef PrintJson = Map<String, dynamic>;

PrintJson printObject(Object? value, String error) {
  if (value is! PrintJson) throw StateError(error);
  return value;
}

String printId(Object? value) {
  final id = '$value';
  if (!RegExp(r'^[1-9][0-9]*$').hasMatch(id)) throw StateError('打印资源编号无效');
  return id;
}

class NativePrintApi {
  NativePrintApi(this.base, this.personnelFor);
  final String base;
  final String? Function(String route, String token) personnelFor;

  Future<T> _request<T>(
    String token,
    String route,
    T Function(HttpClientResponse, Uint8List) read, {
    Object? body,
    String method = 'GET',
    Duration timeout = const Duration(seconds: 30),
    HttpClient? client,
  }) async {
    final path = Uri.tryParse(route);
    if (path == null ||
        path.hasAuthority ||
        path.hasScheme ||
        !path.path.startsWith('/print-agents/') ||
        path.pathSegments.any(
          (part) => part == '..' || part.contains('/') || part.contains('\\'),
        )) {
      throw StateError('打印请求地址无效');
    }
    final connection = client ?? HttpClient();
    try {
      return await (() async {
        final bearer = personnelFor(route, token);
        final request = await connection.openUrl(
          method,
          Uri.parse('$base$route'),
        );
        request.followRedirects = false;
        request.headers.set('X-Print-Agent-Token', token);
        if (bearer != null) {
          request.headers.set('Authorization', 'Bearer $bearer');
        }
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode(body));
        }
        final response = await request.close();
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response) {
          bytes.add(chunk);
          if (bytes.length > 128 * 1024 * 1024) throw StateError('打印响应超过大小限制');
        }
        return read(response, bytes.takeBytes());
      })().timeout(timeout);
    } finally {
      connection.close(force: true);
    }
  }

  Future<dynamic> json(
    String token,
    String route, {
    String method = 'GET',
    Object? body,
    Duration timeout = const Duration(seconds: 30),
  }) => _request(
    token,
    route,
    (response, bytes) {
      final status = response.statusCode;
      if (status == 401) {
        throw WorkstationResultError('人员会话或打印设备授权无法使用，请返回工作台核对', 401);
      }
      Object? data;
      try {
        data = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        throw StateError('打印服务返回无效响应（HTTP $status）');
      }
      final code = data is PrintJson ? data['code'] : null;
      if (code == 40101 || code == 40102) {
        throw WorkstationResultError('人员会话或打印设备授权无法使用，请返回工作台核对', code as int);
      }
      if (status != 200 ||
          code != 200 ||
          data is! PrintJson ||
          !data.containsKey('data')) {
        final detail = data is PrintJson ? data['message'] : '';
        final message = '打印服务请求失败（${code ?? status}）${detail ?? ''}';
        if (code is int) throw WorkstationResultError(message, code);
        throw StateError(message);
      }
      return data['data'];
    },
    method: method,
    body: body,
    timeout: timeout,
  );

  Future<({Uint8List bytes, String mime})> image(
    String token,
    String route, {
    HttpClient? client,
  }) {
    return _request(
      token,
      route,
      (response, bytes) {
        if (response.statusCode != 200) {
          throw HttpException('下载打印图片失败（HTTP ${response.statusCode}）');
        }
        final mime = response.headers.contentType?.mimeType ?? '';
        final jpeg =
            bytes.length > 2 &&
            bytes[0] == 255 &&
            bytes[1] == 216 &&
            bytes[2] == 255;
        final png =
            bytes.length > 8 &&
            const [
              137,
              80,
              78,
              71,
              13,
              10,
              26,
              10,
            ].asMap().entries.every((entry) => bytes[entry.key] == entry.value);
        final webp =
            bytes.length >= 20 &&
            ascii.decode(bytes.sublist(0, 4), allowInvalid: true) == 'RIFF' &&
            ascii.decode(bytes.sublist(8, 12), allowInvalid: true) == 'WEBP';
        if (!(jpeg && mime == 'image/jpeg' ||
            png && mime == 'image/png' ||
            webp && mime == 'image/webp')) {
          throw StateError('打印服务未返回有效图片');
        }
        return (bytes: bytes, mime: mime);
      },
      timeout: const Duration(seconds: 45),
      client: client,
    );
  }
}
