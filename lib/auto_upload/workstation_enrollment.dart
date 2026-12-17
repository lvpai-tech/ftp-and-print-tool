import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../profile_store.dart';
import '../workstation_session.dart';
import 'cos_upload.dart';

class EnrollmentError implements Exception {
  const EnrollmentError(this.message);
  final String message;
}

class EnrollmentStatus {
  const EnrollmentStatus(this.id, this.status, {this.reason, this.binding});

  final String id;
  final String status;
  final String? reason;
  final Map<String, dynamic>? binding;

  bool get terminal =>
      const {'BOUND', 'REJECTED', 'CANCELLED', 'EXPIRED'}.contains(status);
}

class EnrollmentScenic {
  const EnrollmentScenic(this.id, this.name);

  final String id;
  final String name;
}

/// Owns the persisted request and claim so retries use the original credentials.
class WorkstationEnrollment {
  WorkstationEnrollment(this.api, this.store, this.client, {this.session});

  final WorkstationSession? session;

  final Uri api;
  final ProfileStore store;
  final http.Client client;

  Future<List<EnrollmentScenic>> loadPoints(String scenicId) async {
    final data = await _request(
      'GET',
      '/print-points',
      '',
      query: {'scenicId': scenicId},
    );
    return (data['points'] as List)
        .map(
          (row) =>
              EnrollmentScenic(row['id'] as String, row['location'] as String),
        )
        .toList();
  }

  Future<List<EnrollmentScenic>> loadScenics() async {
    if (session?.account != null) {
      if (session?.uploadsOnly == true) {
        final current = session?.scenic;
        return current == null
            ? []
            : [EnrollmentScenic(current.id, current.name)];
      }
      return [
        for (final scenic in session?.identity?.scenics ?? const [])
          EnrollmentScenic(scenic.id, scenic.name),
      ];
    }
    final uri = api.replace(path: '/api/miniprogram/scenics');
    final request = http.Request('GET', uri)..followRedirects = false;
    final response = await client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 12));
    if (response.statusCode != 200) {
      throw const EnrollmentError('无法获取景区列表');
    }
    final payload = jsonDecode(utf8.decode(response.bodyBytes));
    if (payload case {'code': 200, 'data': final List<dynamic> rows}) {
      final scenics = <EnrollmentScenic>[];
      final ids = <String>{};
      for (final row in rows) {
        if (row case {'id': final String id, 'name': final String name}
            when id.trim().isNotEmpty &&
                name.trim().isNotEmpty &&
                ids.add(id)) {
          scenics.add(EnrollmentScenic(id, name));
        } else {
          throw const EnrollmentError('景区列表包含无效景区');
        }
      }
      return scenics;
    }
    throw const EnrollmentError('景区列表响应无效');
  }

  Future<String> begin(
    String scenicName,
    String location, {
    String? printPointId,
    String? scenicId,
  }) async {
    final owner = session?.identity;
    if (session?.account != null &&
        (owner == null || !owner.permits(scenicId))) {
      throw const EnrollmentError('未获该申请景区的授权');
    }
    final random = Random.secure();
    final idBytes = List.generate(16, (_) => random.nextInt(256));
    idBytes[6] = (idBytes[6] & 0x0f) | 0x40;
    idBytes[8] = (idBytes[8] & 0x3f) | 0x80;
    final id = _hex(idBytes);
    final requestId =
        '${id.substring(0, 8)}-${id.substring(8, 12)}-'
        '${id.substring(12, 16)}-${id.substring(16, 20)}-${id.substring(20)}';
    await store.saveEnrollment(api, requestId, {
      'api': api.origin,
      if (owner != null) 'applicantId': owner.id,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'secret': _hex(List.generate(32, (_) => random.nextInt(256))),
      'draft': {
        'requestId': requestId,
        'printPointId': ?printPointId,
        'scenicName': scenicName,
        if (session?.account != null) 'scenicId': scenicId,
        'location': location,
      },
    });
    return requestId;
  }

  /// New records follow their applicant across authorized workspaces. Older
  /// records have no local applicant ID and keep their original scenic scope.
  bool canRead(Map<String, dynamic> local) {
    final applicantId = local['applicantId'];
    final active = session;
    if (active == null || active.account == null) return applicantId == null;
    final identity = active.identity;
    final current = active.scenic;
    if (identity == null || current == null) return false;

    final draft = local['draft'] as Map<String, dynamic>;
    final scenicId = draft['scenicId'] as String?;
    if (applicantId != null) {
      return applicantId == identity.id &&
          identity.permits(scenicId) &&
          (!active.uploadsOnly || scenicId == current.id);
    }
    return identity.permits(current.id) &&
        (scenicId == null
            ? draft['scenicName'] == current.name
            : current.id == scenicId);
  }

  EnrollmentStatus? savedResult(Map<String, dynamic> local, String id) {
    final result = local['result'];
    return result is Map<String, dynamic> ? _status(result, id) : null;
  }

  Future<void> _saveResult(
    Map<String, dynamic> local,
    EnrollmentStatus result,
  ) => store.saveEnrollment(api, result.id, {
    'draft': local['draft'],
    'applicantId': ?local['applicantId'],
    'createdAt': ?local['createdAt'],
    'result': {
      'id': result.id,
      'status': result.status,
      'reason': ?result.reason,
      'binding': ?result.binding,
    },
  });

  Future<EnrollmentStatus?> refresh(
    String id, {
    void Function(EnrollmentStatus)? onApproved,
  }) async {
    final local = await store.loadEnrollment(api, id);
    if (local == null) return null;
    if (!canRead(local)) throw const EnrollmentError('无权访问该机位申请');
    final previous = savedResult(local, id);
    if (previous != null) return previous;
    final draft = local['draft'] as Map<String, dynamic>;
    final secret = local['secret'] as String;
    final path = '/applications/$id';
    final snapshot = local['submitted'] == true
        ? await _request('GET', path, secret)
        : await _request('POST', '/applications', secret, body: draft);
    final status = _status(snapshot, id);
    final requestedScenicId = draft['scenicId'];
    if (status.terminal && status.status != 'BOUND') {
      await _saveResult(local, status);
      return status;
    }
    if (local['submitted'] != true) {
      local['submitted'] = true;
      await store.saveEnrollment(api, id, local);
    }
    if (status.status != 'APPROVED' && status.status != 'BOUND') return status;
    if (status.status == 'APPROVED') onApproved?.call(status);

    var pending = local['pending'] as Map<String, dynamic>?;
    if (pending == null) {
      if (status.status == 'BOUND') {
        throw const EnrollmentError('机位已激活，但本机配置缺失，请联系运营重新绑定');
      }
      final claimed = await _request('POST', '$path/claim', secret);
      final binding = claimed['binding'] as Map<String, dynamic>?;
      final stationId = binding?['stationId'];
      final token = claimed['stationToken'];
      if (stationId is! String ||
          stationId != status.binding?['stationId'] ||
          (requestedScenicId != null &&
              binding?['scenicId'] != requestedScenicId) ||
          token is! String) {
        throw const EnrollmentError('领取的机位配置不完整');
      }
      pending = CosUploadProfile(
        api.origin,
        stationId,
        token,
        stationName: binding?['stationName'] as String?,
        stationCode: binding?['stationCode'] as String?,
        scenicName: binding?['scenicName'] as String?,
        scenicId: binding?['scenicId'] as String?,
      ).toJson();
      local['pending'] = pending;
      await store.saveEnrollment(api, id, local);
    }

    final profile = CosUploadProfile.fromJson(pending);
    if (profile.api.origin != api.origin ||
        profile.stationId != status.binding?['stationId'] ||
        (requestedScenicId != null && profile.scenicId != requestedScenicId)) {
      throw const EnrollmentError('待激活配置与当前机位不一致，请联系运营');
    }
    final activated = _status(
      await _request(
        'POST',
        '$path/activate',
        secret,
        stationToken: profile.token,
      ),
      id,
    );
    if (activated.status != 'BOUND' ||
        activated.binding?['stationId'] != profile.stationId ||
        (requestedScenicId != null &&
            activated.binding?['scenicId'] != requestedScenicId)) {
      throw const EnrollmentError('服务端未确认机位激活');
    }
    await store.saveCos(profile);
    await _saveResult(local, activated);
    return activated;
  }

  static String _hex(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  EnrollmentStatus _status(Map<String, dynamic> data, String id) {
    final status = data['status'];
    const states = {
      'PENDING',
      'APPROVED',
      'BOUND',
      'REJECTED',
      'CANCELLED',
      'EXPIRED',
    };
    if (data['id'] != id || !states.contains(status)) {
      throw const EnrollmentError('机位申请状态无效');
    }
    return EnrollmentStatus(
      id,
      status as String,
      reason: data['reason'] as String?,
      binding: data['binding'] as Map<String, dynamic>?,
    );
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path,
    String secret, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    String? stationToken,
  }) async {
    final uri = api.replace(
      path: query == null
          ? '/api/operation/workstation-enrollment$path'
          : '/api/operation/workstation-session$path',
      queryParameters: query,
    );
    final request = http.Request(method, uri)..followRedirects = false;
    if (secret.isNotEmpty) {
      request.headers['X-Workstation-Enrollment-Token'] = secret;
    }
    if (session?.account != null) {
      final token = session?.personnelToken;
      if (token == null || session?.account?.origin?.origin != api.origin) {
        throw const EnrollmentError('请登录当前环境的工作台后重试');
      }
      request.headers['Authorization'] = 'Bearer $token';
      if (body != null && body['scenicId'] == null) {
        final scenic = session?.scenic;
        if (scenic == null || scenic.name != body['scenicName']) {
          throw const EnrollmentError('该申请不属于当前工作景区');
        }
        body = {...body, 'scenicId': scenic.id};
      }
    }
    if (stationToken != null) {
      request.headers['X-Workstation-Token'] = stationToken;
    }
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 12));
    if (response.statusCode != 200) {
      throw EnrollmentError('机位申请请求失败（HTTP ${response.statusCode}）');
    }
    final payload = jsonDecode(utf8.decode(response.bodyBytes));
    if (payload is! Map<String, dynamic>) {
      throw const EnrollmentError('机位申请响应无效');
    }
    if (payload['code'] != 200) {
      final message = payload['message'];
      throw EnrollmentError(
        message is String && message.isNotEmpty ? message : '机位申请请求失败',
      );
    }
    final data = payload['data'];
    if (data is! Map<String, dynamic>) {
      throw const EnrollmentError('机位申请响应缺少数据');
    }
    return data;
  }
}
