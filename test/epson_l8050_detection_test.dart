import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/ui/settings_panel.dart';

void main() {
  test('macOS 识别 Epson L8050 队列名或驱动标签', () {
    expect(
      isEpsonL8050Printer(
        name: '前台照片机',
        driverName: 'Epson L8050 Series - AirPrint',
        isWindows: false,
      ),
      isTrue,
    );
    expect(
      isEpsonL8050Printer(name: 'L8050-A01', driverName: '', isWindows: false),
      isTrue,
    );
    expect(
      isEpsonL8050Printer(
        name: 'Zenpert_4T530',
        driverName: 'Zenpert 4T530',
        isWindows: false,
      ),
      isFalse,
    );
  });

  test('Windows 只按 Epson L8050 驱动名识别', () {
    expect(
      isEpsonL8050Printer(
        name: 'L8050-A01',
        driverName: 'Some Other Driver',
        isWindows: true,
      ),
      isFalse,
    );
    expect(
      isEpsonL8050Printer(
        name: '前台照片机',
        driverName: 'EPSON L8050 Series',
        isWindows: true,
      ),
      isTrue,
    );
  });
}
