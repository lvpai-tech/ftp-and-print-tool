import 'dart:convert';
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
  final passwords = <(String, String)>[];

  @override
  Future<WorkstationIdentity> loginWithPassword(
    String phone,
    String password,
  ) async {
    passwords.add((phone, password));
    if (passwords.length == 1) {
      throw const WorkstationAccountError('手机号或密码不正确，请重试或使用短信登录');
    }
    return const WorkstationIdentity('1', '测试员工', 'operator', []);
  }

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

  testWidgets('切换保留手机号和冷却，密码遮挡、原样提交，错误可重试', (tester) async {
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
    final fields = find.byType(TextField);
    await tester.enterText(fields.first, '13800138000');
    await tester.tap(find.text('获取验证码'));
    await tester.pump();
    await tester.enterText(fields.last, '123456');
    await tester.tap(find.text('密码登录'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(fields.first).controller!.text,
      '13800138000',
    );
    expect(tester.widget<TextField>(fields.last).obscureText, isTrue);
    expect(tester.widget<TextField>(fields.last).controller!.text, isEmpty);
    expect(find.text('获取验证码'), findsNothing);
    await tester.tap(find.text('登录'));
    await tester.pump();
    expect(account.passwords, isEmpty);
    const secret = '  我 的 Desk 1234!  ';
    await tester.enterText(fields.last, secret);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.textContaining('手机号或密码不正确'), findsOneWidget);
    expect(signedIn, isNull);
    await tester.tap(find.text('登录'));
    await tester.pump();
    expect(account.passwords, List.filled(2, ('13800138000', secret)));
    expect(signedIn?.name, '测试员工');
    expect(account.attempts, isEmpty);
    await tester.tap(find.text('短信登录'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(fields.last).controller!.text, isEmpty);
    expect(find.textContaining('秒后重发'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('密码登录在桌面、窄屏和放大字号下均可操作', (tester) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final size in [
      const Size(1280, 720),
      const Size(1440, 900),
      const Size(1920, 1080),
      const Size(320, 440),
    ]) {
      for (final ratio in [1.0, 1.25, 1.5, 1.75]) {
        tester.view.devicePixelRatio = ratio;
        tester.view.physicalSize = size.width == 320 ? size * ratio : size;
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                textScaler: TextScaler.linear(size.width == 320 ? 1.5 : 1),
              ),
              child: WorkstationLogin(
                key: UniqueKey(),
                account: ControlledAccount(),
                onLogin: (_) async {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('密码登录'));
        await tester.tap(find.text('密码登录'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(find.byType(TextField).last).obscureText,
          isTrue,
        );
        await tester.ensureVisible(find.text('登录'));
        expect(find.text('登录').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
  });

  test('同一安装实例并发连接多个拍摄点共用设备号，重启沿用，凭据分开', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = Uri.http('${server.address.address}:${server.port}');
    FlutterSecureStorage.setMockInitialValues({
      'workstation-personnel-v1:${origin.origin}': 'desk-only',
    });
    final opens = <Map>[];
    server.listen((request) async {
      Object data;
      if (request.method == 'GET') {
        data = {
          'opUserId': '1',
          'name': '测试员工',
          'role': 'operator',
          'scenics': [],
        };
      } else {
        opens.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
        data = {'ok': true};
      }
      request.response.write(jsonEncode({'code': 200, 'data': data}));
      await request.response.close();
    });
    Future<WorkstationAccount> start() async {
      final account = WorkstationAccount(
        origin,
        storage: const FlutterSecureStorage(),
      );
      await account.restore();
      return account;
    }

    Future<void> open(WorkstationAccount account, String id) =>
        account.connection(
          AssignedResource('5', {
            'id': id,
            'grantId': id,
            'name': '拍摄点',
            'kind': 'UPLOAD',
            'code': id,
            'occupied': true,
          }),
          'OPEN',
          deviceProof(),
        );
    await HttpOverrides.runWithHttpOverrides(() async {
      final first = await start();
      await Future.wait([open(first, '317'), open(first, '318')]);
      await open(await start(), '317');
    }, _LoopbackHttpOverrides());
    expect(
      opens.map((row) => row['device']).toSet().single,
      matches(RegExp(r'^[a-f0-9-]{36}$')),
    );
    expect(opens.map((row) => row['proof']).toSet(), hasLength(3));
    expect(opens.map((row) => row['id']).toSet(), {'317', '318'});
  });

  test('密码仅提交工作台接口，核验身份后只保存工作台令牌', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = Uri.http('${server.address.address}:${server.port}');
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    final account = WorkstationAccount(origin, storage: storage);
    final paths = <String>[];
    const password = ' test 口令 for workstation ';
    server.listen((request) async {
      paths.add(request.uri.path);
      expect(request.uri.query, isEmpty);
      Object? data;
      if (request.uri.path == '/api/auth/workstation/login/password') {
        expect(request.method, 'POST');
        expect(jsonDecode(await utf8.decoder.bind(request).join()), {
          'phone': '13800138000',
          'password': password,
        });
        data = {
          'accessToken': 'desk-only',
          'expiresIn': 2147483647,
          'tokenType': 'bearer',
        };
      } else {
        expect(request.headers.value('authorization'), 'Bearer desk-only');
        if (request.method == 'GET') {
          data = {
            'opUserId': '1',
            'name': '测试员工',
            'role': 'operator',
            'scenics': [
              {'id': '7', 'code': 'A', 'name': '测试景区'},
            ],
          };
        }
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'code': 200, 'data': data}));
      await request.response.close();
    });
    await HttpOverrides.runWithHttpOverrides(() async {
      final user = await account.loginWithPassword('13800138000', password);
      expect(user.permits('7'), isTrue);
      expect(await storage.readAll(), {
        'workstation-personnel-v1:${origin.origin}': 'desk-only',
      });
      final restored = WorkstationAccount(origin, storage: storage);
      expect((await restored.restore())?.id, '1');
      await restored.logout();
      expect(await storage.readAll(), isEmpty);
    }, _LoopbackHttpOverrides());
    expect(paths, [
      '/api/auth/workstation/login/password',
      '/api/operation/workstation-session/me',
      '/api/operation/workstation-session/me',
      '/api/auth/workstation/logout',
    ]);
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
    expect(session.signOutBlockers, [contains('A08、A99'), contains('暂停自动打印')]);
    session.transferActive = false;
    session.activeStations = [];
    bridge.snapshot = {};
    expect(session.signOutBlockers, isEmpty);
    session.dispose();
    bridge.dispose();
  });
}
