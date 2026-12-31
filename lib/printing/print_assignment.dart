import 'dart:convert';
import 'dart:io';

import '../auto_upload/cos_upload.dart' show workstationUploadApiBase;
import '../profile_store.dart';
import '../workstation_storage.dart';

import '../workstation_account.dart';

class PrintAssignment {
  static const storage = workstationCredentials;
  static final origin = _origin();
  static final prefix = 'printing.device.${ProfileStore.uploadScope(origin)}.';

  static Uri _origin() {
    final override = Platform.environment['PRINT_AGENT_BASE'];
    final base = Uri.tryParse((override ?? workstationUploadApiBase).trim());
    if (base == null ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment ||
        !{'', '/', '/api/operation', '/api/operation/'}.contains(base.path) ||
        !(base.scheme == 'https' ||
            (base.scheme == 'http' &&
                {'localhost', '127.0.0.1', '::1'}.contains(base.host)))) {
      throw StateError('打印服务地址无效');
    }
    return Uri.parse(base.origin);
  }

  static Future<Map<String, dynamic>> connect(
    WorkstationAccount account,
    AssignedResource r,
  ) async {
    if (account.origin?.origin != origin.origin || r.kind != 'PRINT') {
      throw StateError('打印服务与当前工作台不一致');
    }
    final key = '$prefix${r.grant}';
    final saved = await storage.read(key: key);
    final row = saved == null
        ? <String, dynamic>{
            'id': newInstallationId(),
            'deviceToken': deviceProof(),
          }
        : Map<String, dynamic>.from(jsonDecode(saved) as Map);
    if (saved == null) await storage.write(key: key, value: jsonEncode(row));
    await account.connection(
      r,
      'OPEN',
      row['deviceToken'] as String,
      device: row['id'] as String,
    );
    row['active'] = true;
    await storage.write(key: key, value: jsonEncode(row));
    return row;
  }

  static Future<Map<String, Map<String, dynamic>>> records(
    Set<String> grants,
  ) async {
    final entries = await storage.readEntries(prefix: prefix);
    final result = <String, Map<String, dynamic>>{};
    for (final grant in grants) {
      final saved = entries['$prefix$grant'];
      if (saved == null) continue;
      final row = jsonDecode(saved) as Map<String, dynamic>;
      if (row['active'] == true) result[grant] = row;
    }
    return result;
  }

  static Future<Map<String, String>> credentials(Set<String> grants) async => {
    for (final row in (await records(grants)).values)
      row['id'] as String: row['deviceToken'] as String,
  };
}
