import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/ui/workstation_login.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';

class ControlledAccount extends WorkstationAccount {
  ControlledAccount() : super(Uri.https('workstation.example.test'));

  final sent = <String>[];
  final attempts = <(String, String)>[];

  @override
  Future<int> sendCode(String phone) async {
    sent.add(phone);
    return 60;
  }

  @override
  Future<WorkstationIdentity> login(String phone, String code) async {
    attempts.add((phone, code));
    return const WorkstationIdentity('1', '测试员工', 'operator', []);
  }
}

class _LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  test('网关错误页保留工作台会话，服务端拒绝后清除会话', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = Uri.http('${server.address.address}:${server.port}');
    FlutterSecureStorage.setMockInitialValues({
      'workstation-personnel-v1:${origin.origin}': 'test-workstation-session',
    });
    final account = WorkstationAccount(
      origin,
      storage: const FlutterSecureStorage(),
    );
    var status = HttpStatus.badGateway;
    server.listen((request) async {
      request.response.statusCode = status;
      if (status == HttpStatus.ok) {
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"code":50001,"message":"系统繁忙"}');
      } else {
        request.response.add([0xff]);
      }
      await request.response.close();
    });

    Future<WorkstationIdentity?> restore() =>
        HttpOverrides.runWithHttpOverrides(
          account.restore,
          _LoopbackHttpOverrides(),
        );

    await expectLater(
      restore(),
      throwsA(
        isA<WorkstationAccountError>()
            .having((error) => error.temporarilyUnavailable, '可重试', isTrue)
            .having((error) => error.message, 'HTTP 状态', contains('502')),
      ),
    );
    expect(account.token, 'test-workstation-session');

    status = HttpStatus.ok;
    await expectLater(
      restore(),
      throwsA(
        isA<WorkstationAccountError>()
            .having((error) => error.temporarilyUnavailable, '可重试', isTrue)
            .having((error) => error.message, '业务状态', '系统繁忙'),
      ),
    );
    expect(account.token, 'test-workstation-session');

    status = HttpStatus.unauthorized;
    expect(await restore(), isNull);
    expect(account.token, isNull);
  });

  testWidgets('窄窗手机号校验、获取验证码、倒计时和回车提交', (tester) async {
    tester.view.physicalSize = const Size(320, 440);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final account = ControlledAccount();
    WorkstationIdentity? signedIn;
    await tester.pumpWidget(
      MaterialApp(
        home: WorkstationLogin(
          account: account,
          onLogin: (user) async => signedIn = user,
        ),
      ),
    );
    await tester.pump();
    expect(
      find.image(const AssetImage('assets/branding/wordmark.png')),
      findsOneWidget,
    );
    final fields = find.byType(TextField);
    final send = find.widgetWithText(OutlinedButton, '获取验证码');
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pump();
    expect(find.text('请输入有效的 11 位手机号'), findsOneWidget);
    expect(account.sent, isEmpty);
    await tester.enterText(fields.first, '13800138000');
    await tester.ensureVisible(send);
    await tester.tap(send);
    await tester.pump();
    expect(account.sent, ['13800138000']);
    expect(find.textContaining('秒后重发'), findsOneWidget);
    expect(tester.widget<TextField>(fields.last).focusNode!.hasFocus, isTrue);
    await tester.enterText(fields.last, '012345');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(account.attempts, [('13800138000', '012345')]);
    expect(signedIn?.name, '测试员工');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('退出拦截包含空闲监听和已开启的自动打印', () {
    final bridge = PrintBridge()
      ..snapshot = {
        'state': {'autoPrint': true},
      };
    final session = WorkstationSession(bridge)
      ..transferConfigured = true
      ..transferActive = true
      ..activeStations = ['A08', 'A99'];
    expect(session.signOutBlockers, [contains('A08、A99'), contains('关闭自动打印')]);
    session.transferActive = false;
    session.activeStations = [];
    bridge.snapshot = {};
    expect(session.signOutBlockers, isEmpty);
    session.dispose();
    bridge.dispose();
  });
}
