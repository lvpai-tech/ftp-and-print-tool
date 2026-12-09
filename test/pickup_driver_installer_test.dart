import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lvpai_ftp_client/printing/pickup_cards/driver_installer.dart';
import 'package:lvpai_ftp_client/release/update_service.dart';

Map<String, dynamic> _manifest(String platform) => {
  'model': 'Zenpert 4T530',
  'platform': platform,
  'channel': updateChannel,
  'version': '1.0',
  'sizeBytes': 123,
  'sha256': 'a' * 64,
  'signer': platform == 'windows-x64'
      ? 'A' * 40
      : 'Developer ID Installer: Vendor (123456ABCD)',
};

void main() {
  for (final platform in ['windows-x64', 'macos-arm64', 'macos-x64']) {
    test('对应架构使用专属 COS 驱动清单和安装包 $platform', () async {
      final directory =
          '$releaseOrigin/ftp-client/printer-drivers/'
          '$updateChannel/zenpert/4t530/$platform';
      final installer = PickupDriverInstaller(
        platform: platform,
        client: MockClient((request) async {
          expect(request.url.toString(), '$directory/latest.json');
          expect(request.followRedirects, isFalse);
          return http.Response(jsonEncode(_manifest(platform)), 200);
        }),
      );
      addTearDown(installer.close);
      final result = (await installer.find())!;
      final extension = platform == 'windows-x64' ? 'exe' : 'pkg';
      expect(result.url.toString(), '$directory/1.0/zenpert-4t530.$extension');
      expect(result.platform, platform);
    });
  }

  test('拒绝错误机型、架构、路径和签名信息', () {
    for (final invalid in [
      {'model': 'Zenpert 4T530P'},
      {'platform': 'macos-x64'},
      {'version': '../1.0'},
      {'signer': 'Unverified vendor'},
      {'sizeBytes': maxReleaseBytes + 1},
    ]) {
      expect(
        () => PickupDriverPackage.parse(
          {..._manifest('windows-x64'), ...invalid},
          'windows-x64',
          updateChannel,
        ),
        throwsStateError,
      );
    }
  });

  test('未发布包和服务异常分别返回', () async {
    var status = 404;
    final installer = PickupDriverInstaller(
      platform: 'macos-arm64',
      client: MockClient((_) async => http.Response('', status)),
    );
    addTearDown(installer.close);
    expect(await installer.find(), isNull);
    status = 503;
    await expectLater(installer.find(), throwsStateError);
  });
}
