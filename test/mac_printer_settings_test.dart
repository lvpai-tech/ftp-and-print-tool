import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/native/print_devices.dart';

const currentSettings =
    'x-apple.systempreferences:com.apple.Print-Scan-Settings.extension';
const legacySettings =
    'x-apple.systempreferences:com.apple.preference.printfax';

void main() {
  test('macOS 新版打印机设置打开成功时不再启动旧地址', () async {
    final opened = <String>[];
    await openMacPrinterSettings(
      run: (executable, arguments) async {
        expect(executable, 'open');
        opened.add(arguments.single);
        return ProcessResult(0, 0, '', '');
      },
    );
    expect(opened, [currentSettings]);
  });

  test('macOS 优先打开新版打印机设置，失败时回退旧地址', () async {
    final opened = <String>[];
    await openMacPrinterSettings(
      run: (executable, arguments) async {
        expect(executable, 'open');
        opened.add(arguments.single);
        if (arguments.single == currentSettings) {
          return ProcessResult(0, 1, '', 'primary failed');
        }
        return ProcessResult(0, 0, '', '');
      },
    );
    expect(opened, [currentSettings, legacySettings]);
  });

  test('两条地址都失败时明确报错', () async {
    await expectLater(
      openMacPrinterSettings(
        run: (executable, arguments) async =>
            ProcessResult(0, 1, '', 'blocked'),
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('无法打开系统打印机设置：blocked'),
        ),
      ),
    );
  });
}
