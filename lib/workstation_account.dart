import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'auto_upload/cos_upload.dart';
import 'profile_store.dart';
import 'workstation_storage.dart';

typedef WorkstationScenic = ({String id, String name, String code});

class WorkstationIdentity {
  const WorkstationIdentity(this.id, this.name, this.role, this.scenics);
  final String id, name, role;
  final List<WorkstationScenic> scenics;

  bool permits(String? scenicId) =>
      scenics.any((scenic) => scenic.id == scenicId);
}

class WorkstationAccountError implements Exception {
  const WorkstationAccountError(
    this.message, {
    this.invalidSession = false,
    this.deniedDevice = false,
    this.temporarilyUnavailable = false,
    this.notFound = false,
    this.stateConflict = false,
  });
  final String message;
  final bool invalidSession;
  final bool deniedDevice;
  final bool temporarilyUnavailable;
  final bool notFound;
  final bool stateConflict;

  @override
  String toString() => message;
}

/// 以授权编号隔离同一资源的撤销与重新分配。
class AssignedResource {
  AssignedResource(this.site, Map row)
    : id = row['id'] as String,
      grant = row['grantId'] as String,
      photographer = row['photographer'] as String?,
      name = row['name'] as String,
      kind = row['kind'] as String,
      code = row['code'] as String,
      printPointId = row['printPointId'] as String?,
      occupied = row['occupied'] as bool;
  final String site, id, grant, kind, name, code;
  final bool occupied;
  final String? printPointId;
  final String? photographer;
  bool get unassigned => kind == 'UPLOAD' && grant == '0';
  String get title =>
      kind == 'PRINT' ? 'D${id.padLeft(2, '0')} · $name' : '$code · $name';
}

String deviceProof() {
  final random = Random.secure();
  return List.generate(
    32,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String newInstallationId() {
  final hex = deviceProof().substring(0, 32);
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-4${hex.substring(13, 16)}'
      '-8${hex.substring(17, 20)}-${hex.substring(20)}';
}

class WorkstationAccount {
  WorkstationAccount(this.origin, {FlutterSecureStorage? storage})
    : _storage = storage ?? workstationCredentials;

  factory WorkstationAccount.configured() => WorkstationAccount(
    CosUploadProfile.tryParseApiBase(workstationUploadApiBase),
  );

  final Uri? origin;
  final FlutterSecureStorage _storage;
  String? _token;
  String? get token => _token;
  String get _key => 'workstation-personnel-v1:${origin?.origin ?? ''}';

  void _checkOrigin() {
    if (origin == null) {
      throw const WorkstationAccountError('工作台服务地址无效，请联系管理员');
    }
  }

  Future<int> sendCode(String phone) async {
    final data = await _request(
      'POST',
      '/api/auth/workstation/sms/send',
      body: {'phone': phone},
    );
    final retry = data?['retryAfterSeconds'];
    if (retry is! int || retry <= 0) throw _invalidResponse;
    return retry;
  }

  Future<WorkstationIdentity> login(String phone, String code) =>
      _login('/api/auth/workstation/login', {'phone': phone, 'code': code});

  Future<WorkstationIdentity> loginWithPassword(
    String phone,
    String password,
  ) => _login('/api/auth/workstation/login/password', {
    'phone': phone,
    'password': password,
  });

  Future<WorkstationIdentity> _login(
    String path,
    Map<String, String> body,
  ) async {
    final data = await _request('POST', path, body: body);
    final next = data?['accessToken'];
    final expires = data?['expiresIn'];
    if (next is! String || next.isEmpty || expires is! int || expires <= 0) {
      throw _invalidResponse;
    }
    try {
      final identity = await _identity(next);
      await _withStorage(() => _storage.write(key: _key, value: next));
      _token = next;
      return identity;
    } catch (_) {
      try {
        await _revoke(next);
      } on WorkstationAccountError {
        // 本机未采用此令牌，服务端按有效期清理。
      }
      rethrow;
    }
  }

  Future<WorkstationIdentity?> restore() async {
    _checkOrigin();
    _token ??= await _withStorage(() => _storage.read(key: _key));
    final current = _token;
    if (current == null) return null;
    try {
      return await _identity(current);
    } on WorkstationAccountError catch (error) {
      if (!error.invalidSession) rethrow;
      await forget();
      return null;
    }
  }

  Future<WorkstationIdentity> _identity(String token) async {
    final data = await _request(
      'GET',
      '/api/operation/workstation-session/me',
      bearer: token,
    );
    final id = data?['opUserId'];
    final name = data?['name'];
    final role = data?['role'];
    final rows = data?['scenics'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.trim().isEmpty ||
        role is! String ||
        !const {'admin', 'operator'}.contains(role) ||
        rows is! List) {
      throw _invalidResponse;
    }
    return WorkstationIdentity(
      id,
      name,
      role,
      rows.map(_scenic).toList(growable: false),
    );
  }

  Future<({WorkstationScenic scenic, String name, String code})> stationDetails(
    CosUploadProfile profile,
  ) async {
    if (profile.api.origin != origin?.origin || _token == null) {
      throw const WorkstationAccountError('拍摄点与当前工作台环境不一致');
    }
    final data = await _request(
      'GET',
      '/api/operation/workstation-session/stations/${profile.stationId}',
      bearer: _token,
      deviceToken: profile.token,
    );
    final name = data?['stationName'];
    final code = data?['stationCode'];
    if (name is! String ||
        name.trim().isEmpty ||
        code is! String ||
        code.trim().isEmpty) {
      throw const WorkstationAccountError('工作台服务未返回有效的拍摄点名称或编号');
    }
    return (scenic: _scenic(data), name: name, code: code);
  }

  WorkstationScenic _scenic(Object? row) {
    if (row is! Map ||
        row['id'] is! String ||
        (row['id'] as String).isEmpty ||
        row['name'] is! String ||
        row['code'] is! String) {
      throw _invalidResponse;
    }
    return (
      id: row['id'] as String,
      name: row['name'] as String,
      code: row['code'] as String,
    );
  }

  Future<String?> lastScenic(WorkstationIdentity user) =>
      _storage.read(key: '$_key:scenic:${user.id}');

  Future<Map<String, dynamic>> requestPickupCards(
    String scenicId,
    String suffix, {
    Map<String, Object>? body,
    bool post = false,
  }) async {
    final token = _token;
    if (token == null) {
      throw const WorkstationAccountError('请重新登录工作台');
    }
    final result = await _request(
      post ? 'POST' : 'GET',
      '/api/operation/workstation-session/scenics/$scenicId/pickup-cards/exports$suffix',
      bearer: token,
      body: body,
    );
    if (result == null) throw const WorkstationAccountError('取片卡响应缺少数据');
    return result;
  }

  Future<String?> pendingPickupExport(String userId, String scenicId) =>
      _withStorage(() => _storage.read(key: '$_key:cards:$userId:$scenicId'));

  Future<String?> pickupCardLayout(String userId, String scenicId) =>
      _withStorage(
        () => _storage.read(key: '$_key:pickup-layout:$userId:$scenicId'),
      );

  Future<void> rememberPickupCardLayout(
    String userId,
    String scenicId,
    String layout,
  ) => _withStorage(
    () => _storage.write(
      key: '$_key:pickup-layout:$userId:$scenicId',
      value: layout,
    ),
  );

  Future<String?> pickupPrintHistory(String userId, String scenicId) =>
      _withStorage(
        () => _storage.read(key: '$_key:pickup-prints:$userId:$scenicId'),
      );

  Future<void> savePickupPrintHistory(
    String userId,
    String scenicId,
    String value,
  ) => _withStorage(
    () => _storage.write(
      key: '$_key:pickup-prints:$userId:$scenicId',
      value: value,
    ),
  );

  Future<String?> preferredPickupPrinter() =>
      _withStorage(() => _storage.read(key: '$_key:pickup-printer'));

  Future<void> rememberPickupPrinter(String printer) => _withStorage(
    () => _storage.write(key: '$_key:pickup-printer', value: printer),
  );

  Future<String?> preferredPickupA4Printer() =>
      _withStorage(() => _storage.read(key: '$_key:pickup-a4-printer'));

  Future<void> rememberPickupA4Printer(String printer) => _withStorage(
    () => _storage.write(key: '$_key:pickup-a4-printer', value: printer),
  );

  Future<void> rememberPickupExport(
    String userId,
    String scenicId,
    String? request,
  ) => _withStorage(() {
    final key = '$_key:cards:$userId:$scenicId';
    return request == null
        ? _storage.delete(key: key)
        : _storage.write(key: key, value: request);
  });

  Future<void> rememberScenic(
    WorkstationIdentity user,
    WorkstationScenic scenic,
  ) => _storage.write(key: '$_key:scenic:${user.id}', value: scenic.id);

  Future<void> forget() async {
    await _withStorage(() => _storage.delete(key: _key));
    _token = null;
  }

  Future<T> _withStorage<T>(Future<T> Function() operation) async {
    try {
      return await operation();
    } on PlatformException catch (error) {
      if (!Platform.isMacOS) rethrow;
      throw WorkstationAccountError(macWorkstationStorageError(error).message);
    }
  }

  Future<void> logout() async {
    final token = _token;
    await forget();
    if (token != null) await _revoke(token);
  }

  Future<void> _revoke(String token) async {
    try {
      await _request('POST', '/api/auth/workstation/logout', bearer: token);
    } on WorkstationAccountError catch (error) {
      if (!error.invalidSession) rethrow;
    }
  }

  static const _invalidResponse = WorkstationAccountError('工作台服务返回了无效的登录数据');

  Future<List<AssignedResource>> assigned(String site, String kind) async =>
      (await assignments(site)).where((r) => r.kind == kind).toList();

  Future<List<AssignedResource>> assignments(String site) async {
    final data = await _request(
      'GET',
      '/api/operation/workstation-session/scenics/$site/allocations',
      bearer: token,
    );
    if (data?['items'] is! List) throw _invalidResponse;
    return (data!['items'] as List)
        .map((r) => AssignedResource(site, r as Map))
        .toList();
  }

  String _leaseKey(AssignedResource r) =>
      'upload.lease.${ProfileStore.uploadScope(origin!)}.${r.site}.${r.id}.${r.grant}';

  Future<String?> readPrintReceipt(String scope) =>
      _storage.read(key: 'print.resume.$scope');

  Future<void> storePrintReceipt(String scope, String? value) => value == null
      ? _storage.delete(key: 'print.resume.$scope')
      : _storage.write(key: 'print.resume.$scope', value: value);

  Future<void> saveUploadProof(AssignedResource r, String proof) =>
      _storage.write(key: _leaseKey(r), value: proof);

  Future<void> forgetUploadProof(AssignedResource r, String proof) async {
    final key = _leaseKey(r);
    if (await _storage.read(key: key) == proof) {
      await _storage.delete(key: key);
    }
  }

  // 只续期仍有效的本机连接。已释放的拍摄点须由用户主动重新连接。
  Future<String?> restoreUploadProof(AssignedResource r) async {
    final proof = await _storage.read(key: _leaseKey(r));
    if (proof == null) return null;
    if (r.occupied && RegExp(r'^[0-9a-f]{64}$').hasMatch(proof)) {
      try {
        await connection(r, 'RENEW', proof);
        return proof;
      } on WorkstationAccountError catch (error) {
        if (!error.stateConflict) rethrow;
      }
    }
    await forgetUploadProof(r, proof);
    return null;
  }

  Future<String>? _uploadInstallation;

  // 同一安装实例在各拍摄点复用一个编号。租约凭据另按拍摄点保存和释放。
  Future<String> _installation() async {
    final key = 'upload.installation.v1:${origin!.origin}';
    final saved = await _storage.read(key: key);
    if (saved != null) return saved;
    final id = newInstallationId();
    await _storage.write(key: key, value: id);
    return id;
  }

  Future<void> connection(
    AssignedResource r,
    String action,
    String proof, {
    String? device,
  }) async {
    if (token == null) throw const WorkstationAccountError('请先登录工作台');
    if (r.kind == 'UPLOAD' && action == 'OPEN') {
      try {
        device = await (_uploadInstallation ??= _installation());
      } catch (_) {
        _uploadInstallation = null;
        throw const WorkstationAccountError('无法读写本机上传标识，请检查系统安全存储。');
      }
    }
    final result = await _request(
      'POST',
      '/api/operation/workstation-session/scenics/${r.site}/allocations',
      bearer: token,
      body: {
        'action': action,
        'kind': r.kind,
        'id': r.id,
        'grantId': r.grant,
        'proof': proof,
        'device': ?device,
        if (device != null)
          'name': String.fromCharCodes(Platform.localHostname.runes.take(90)),
      },
    );
    if (result?['ok'] != true) throw _invalidResponse;
  }

  Future<Map<String, dynamic>> pulse(
    String site,
    Map<String, Object> body,
  ) async {
    final bearer = token;
    if (bearer == null) throw const WorkstationAccountError('工作台未登录');
    return await _request(
          'POST',
          '/api/operation/workstation-session/scenics/$site/pulse',
          bearer: bearer,
          body: body,
        ) ??
        (throw _invalidResponse);
  }

  Future<void> reportRuntime(Map<String, Object> body) async {
    final bearer = token;
    if (bearer == null) throw const WorkstationAccountError('工作台未登录');
    final receipt = await _request(
      'POST',
      '/api/operation/workstation-session/runtime/report',
      bearer: bearer,
      body: body,
    );
    if (receipt?['accepted'] is! int || receipt?['rejected'] != 0) {
      throw const WorkstationAccountError('部分设备未通过监控授权');
    }
  }

  Future<Map<String, dynamic>?> _request(
    String method,
    String route, {
    Map<String, Object>? body,
    String? bearer,
    String? deviceToken,
  }) async {
    _checkOrigin();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client.openUrl(
        method,
        origin!.replace(path: route),
      );
      request.followRedirects = false;
      if (bearer != null) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
      }
      if (deviceToken != null) {
        request.headers.set('X-Workstation-Token', deviceToken);
      }
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      final invalid = response.statusCode == 401 || response.statusCode == 403;
      if (response.statusCode != 200) {
        throw WorkstationAccountError(
          invalid ? '当前账号或设备授权无法使用' : '工作台服务暂不可用（HTTP ${response.statusCode}）',
          invalidSession: invalid && deviceToken == null,
          deniedDevice: invalid && deviceToken != null,
          temporarilyUnavailable: response.statusCode >= 500,
          notFound: response.statusCode == 404 || response.statusCode == 405,
        );
      }
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 10));
      final result = jsonDecode(text);
      if (result is! Map) throw _invalidResponse;
      final code = result['code'];
      if (code != 200) {
        final message = result['message'];
        throw WorkstationAccountError(
          message is String && message.isNotEmpty ? message : '工作台请求未成功，请重试',
          invalidSession:
              deviceToken == null && const {40101, 40102, 40301}.contains(code),
          deniedDevice:
              deviceToken != null &&
              const {40101, 40102, 40301, 40401}.contains(code),
          temporarilyUnavailable: code is int && code >= 50000 && code < 50100,
          stateConflict: code == 40901,
        );
      }
      final data = result['data'];
      if (data == null) return null;
      if (data is! Map<String, dynamic>) throw _invalidResponse;
      return data;
    } on IOException {
      throw const WorkstationAccountError(
        '无法连接工作台服务，请检查网络后重试',
        temporarilyUnavailable: true,
      );
    } on TimeoutException {
      throw const WorkstationAccountError(
        '连接工作台服务超时，请重试',
        temporarilyUnavailable: true,
      );
    } on FormatException {
      throw _invalidResponse;
    } finally {
      client.close(force: true);
    }
  }
}
