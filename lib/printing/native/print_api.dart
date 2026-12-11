import 'dart:async';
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
    bool timeoutOnInactivity = false,
    bool signedCos = false,
  }) async {
    final path = Uri.tryParse(route);
    final valid = signedCos
        ? validPrintCosUrl(path)
        : !(path == null ||
              path.hasAuthority ||
              path.hasScheme ||
              !path.path.startsWith('/print-agents/') ||
              path.pathSegments.any(
                (part) =>
                    part == '..' || part.contains('/') || part.contains('\\'),
              ));
    if (!valid || path == null) {
      throw StateError('打印请求地址无效');
    }
    final connection = client ?? HttpClient();
    Timer? idleTimer;
    var stalled = false;
    void refreshIdleTimer() {
      if (!timeoutOnInactivity) return;
      idleTimer?.cancel();
      idleTimer = Timer(timeout, () {
        stalled = true;
        connection.close(force: true);
      });
    }

    try {
      refreshIdleTimer();
      final result = () async {
        final request = await connection.openUrl(
          method,
          signedCos ? path : Uri.parse('$base$route'),
        );
        request.followRedirects = false;
        if (!signedCos) {
          request.headers.set('X-Print-Agent-Token', token);
          final bearer = personnelFor(route, token);
          if (bearer != null) {
            request.headers.set('Authorization', 'Bearer $bearer');
          }
        }
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode(body));
        }
        final response = await request.close();
        refreshIdleTimer();
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response) {
          refreshIdleTimer();
          bytes.add(chunk);
          if (bytes.length > 128 * 1024 * 1024) throw StateError('打印响应超过大小限制');
        }
        return read(response, bytes.takeBytes());
      }();
      return await (timeoutOnInactivity ? result : result.timeout(timeout));
    } catch (_) {
      if (stalled) throw TimeoutException('下载打印图片期间未收到数据', timeout);
      rethrow;
    } finally {
      idleTimer?.cancel();
      if (client == null) connection.close(force: true);
    }
  }

  Future<dynamic> json(
    String token,
    String route, {
    String method = 'GET',
    Object? body,
    Duration timeout = const Duration(seconds: 30),
    HttpClient? client,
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
    client: client,
  );

  Future<({Uint8List bytes, String mime})> image(
    String token,
    String route, {
    HttpClient? client,
    bool timeoutOnInactivity = false,
    bool signedCos = false,
  }) {
    return _request(
      token,
      route,
      (response, bytes) {
        if (response.statusCode != 200) {
          if (timeoutOnInactivity) {
            throw WorkstationResultError(
              '下载打印图片失败（HTTP ${response.statusCode}）',
              response.statusCode,
            );
          }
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
      timeoutOnInactivity: timeoutOnInactivity,
      signedCos: signedCos,
    );
  }

  Future<({Uint8List bytes, String mime, String source})> printImage(
    String token,
    String route, {
    HttpClient? client,
  }) async {
    if (!_printFileRoute.hasMatch(route)) {
      throw StateError('打印原图地址无效');
    }
    final link = printObject(
      await json(
        token,
        '$route/url',
        timeout: const Duration(seconds: 10),
        client: client,
      ),
      '打印原图链接响应无效',
    );
    final source = link['source'];
    final url = link['url'];
    if (source == 'GATEWAY' && url == route) {
      final original = await image(token, route, client: client);
      return (bytes: original.bytes, mime: original.mime, source: 'GATEWAY');
    }
    final expiry = DateTime.tryParse('${link['expiresAt']}');
    if (source != 'COS' ||
        url is! String ||
        !validPrintCosUrl(Uri.tryParse(url)) ||
        expiry == null ||
        !expiry.isAfter(DateTime.now())) {
      throw StateError('打印原图链接无效或已过期');
    }
    try {
      final original = await image(token, url, client: client, signedCos: true);
      return (bytes: original.bytes, mime: original.mime, source: 'COS');
    } on TimeoutException {
      throw StateError('从 COS 下载打印原图超时');
    } catch (_) {
      // Transport exceptions may include the private signed URL.
      throw StateError('从 COS 下载打印原图失败');
    }
  }
}

final _printFileRoute = RegExp(
  r'^/print-agents/jobs/[1-9]\d*/(?:files|preview-files)/(PHOTO|WORK|COVER)/[1-9]\d*$',
);

bool validPrintCosUrl(Uri? url) =>
    url != null &&
    url.scheme == 'https' &&
    url.host.isNotEmpty &&
    url.userInfo.isEmpty &&
    !url.hasFragment;
