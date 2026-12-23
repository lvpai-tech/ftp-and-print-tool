import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/print_assignment.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';

import 'package:lvpai_ftp_client/printing/ui/print_locations_page.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';

import 'printing_workstation_test.dart' show ControlledBridge;
import 'support/mock_workstation_credentials.dart';

class _Account extends WorkstationAccount {
  _Account() : super(PrintAssignment.origin);
  bool rejected = true;
  final points = <AssignedResource>[];
  @override
  Future<List<AssignedResource>> assigned(String site, String kind) async =>
      points.toList();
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

class _Bridge extends ControlledBridge {
  @override
  Future<dynamic> call(String method, [List<dynamic> args = const []]) async {
    if (method == 'installPrintAuthorization') {
      final id = args.first['id'] as String;
      snapshot['config'] = {
        'activeScenicProfileId': id,
        'scenicProfiles': [
          {'id': id},
        ],
      };
      notifyListeners();
      return snapshot;
    }
    return super.call(method, args);
  }
}

void main() {
  testWidgets('仅列出当前分配，首次点击授权，失败可重试，撤销后隐藏', (tester) async {
    setMockWorkstationCredentials({});
    final account = _Account();
    for (final id in ['4', '5']) {
      account.points.add(
        AssignedResource('5', {
          'id': id,
          'grantId': id,
          'kind': 'PRINT',
          'code': '',
          'name': '出口$id',
          'occupied': false,
        }),
      );
    }
    final bridge = _Bridge();
    final session = WorkstationSession(bridge, account: account)
      ..scenic = (id: '5', code: 'T', name: '测试');
    final opened = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: bridge,
            builder: (_, _) => PrintLocationsPage(
              session: session,
              bridge: bridge,
              settingsButton: const SizedBox(),
              onOpen: opened.add,
              perform: (_, [args = const []]) async => true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final row = find.text('D04 · 出口4');
    expect(row, findsOneWidget);
    expect(find.text('D05 · 出口5'), findsOneWidget);
    expect(find.textContaining('连接'), findsNothing);
    expect(find.text('隔离测试景区'), findsNothing);
    expect(account.devices, isEmpty);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    expect(find.textContaining('已撤销'), findsOneWidget);
    account.rejected = false;
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(opened, [account.devices.last]);
    expect(find.text('当前使用'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('print-location-${opened.first}')));
    await tester.pumpAndSettle();
    expect(opened, hasLength(2));
    expect(account.devices, hasLength(2));
    account.points.clear();
    await tester.tap(find.text('刷新打印点'));
    await tester.pumpAndSettle();
    expect(find.text('暂未分配打印点'), findsOneWidget);
    expect(row, findsNothing);
  });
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
