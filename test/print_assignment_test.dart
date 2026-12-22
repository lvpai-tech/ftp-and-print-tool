import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/print_assignment.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';

import 'support/mock_workstation_credentials.dart';

class _Account extends WorkstationAccount {
  _Account() : super(PrintAssignment.origin);
  bool rejected = true;
  final devices = <String>[];
  @override
  Future<void> connection(
    AssignedResource r,
    String action,
    String proof, {
    String? device,
  }) async {
    expect(action, 'OPEN');
    expect(proof, hasLength(64));
    devices.add(device!);
    if (rejected) throw StateError('已撤销');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('拒绝连接时不启用打印，重试沿用同一设备，仅恢复当前分配', () async {
    setMockWorkstationCredentials({});
    final account = _Account();
    AssignedResource point(String grant) => AssignedResource('5', {
      'id': '2',
      'kind': 'PRINT',
      'grantId': grant,
      'code': '',
      'name': '出口',
      'occupied': false,
    });
    await expectLater(
      PrintAssignment.connect(account, point('7')),
      throwsStateError,
    );
    expect(await PrintAssignment.credentials({'7'}), isEmpty);
    account.rejected = false;
    await PrintAssignment.connect(account, point('7'));
    await PrintAssignment.connect(account, point('8'));
    expect(account.devices[0], account.devices[1]);
    expect(account.devices[2], isNot(account.devices[0]));
    expect((await PrintAssignment.credentials({'8'})).keys, [
      account.devices[2],
    ]);
    expect(await PrintAssignment.credentials({}), isEmpty);
  });
}
