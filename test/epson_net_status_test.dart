import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/native/epson_net_status.dart';
import 'package:lvpai_ftp_client/printing/native/windows_spooler.dart';

void main() {
  const id = [0x12, 0x34, 0x56, 0x78];
  const mac = [2, 1, 2, 3, 4, 5];
  Uint8List bytes(String hex) => Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
  // Observed idle response with synthetic request and network identifiers.
  const idle =
      '305502010004067075626c6963a248020412345678020100020100303a'
      '3014060a2b0601020102020106010406020102030405'
      '3010060b2b06010201190305010101020103'
      '3010060b2b06010201190305010201040100';
  String result(String hex) => epsonStatusResult(bytes(hex), id, mac);

  test('EpsonNet port with a hexadecimal suffix and read-only GET', () {
    expect(
      windowsQueueFields(0, 0, 'EPAA9C28:L8050 SERIES')['portType'],
      'EpsonNet',
    );
    expect(
      epsonStatusRequest(id),
      bytes(
        '304d02010004067075626c6963a0400204123456780201000201003032'
        '300e060a2b0601020102020106010500'
        '300f060b2b060102011903050101010500'
        '300f060b2b060102011903050102010500',
      ),
    );
    expect(result(idle), 'READY');
    final details = <String>[];
    expect(epsonStatusResult(bytes(idle.replaceFirst('02010330', '02010530')),
        id, mac, diagnostic: details.add), 'NOT_READY');
    expect(epsonStatusResult(bytes('00'), id, mac, diagnostic: details.add), 'NOT_READY');
    expect(details, ['status_5_flags_0', 'invalid_reply']);
  });

  test('paper-out, empty tray and other faults block resume', () {
    String flags(String value) =>
        result(idle.substring(0, idle.length - 2) + value);
    expect(flags('40'), 'PAPER_OUT');
    expect(flags('41'), 'PAPER_OUT');
    expect(
      result(
        '305602010004067075626c6963a249020412345678020100020100303b'
        '3014060a2b0601020102020106010406020102030405'
        '3010060b2b06010201190305010101020103'
        '3011060b2b0601020119030501020104020004',
      ),
      'PAPER_OUT',
    );
    expect(flags('04'), 'PAPER_JAM');
    expect(flags('02'), 'OFFLINE');
    expect(flags('01'), 'NOT_READY');
    expect(result(idle.replaceFirst('02010330', '02010430')), 'PRINTING');
  });

  test(
    'unexpected endpoint, malformed, stale or mismatched reply fails closed',
    () async {
      expect(await readEpsonStatus('localhost', '020102030405'), 'NOT_READY');
      expect(await readEpsonStatus('127.0.0.1', '020102030405'), 'NOT_READY');
      expect(result(idle.replaceFirst('12345678', '12345679')), 'NOT_READY');
      expect(
        result(idle.replaceFirst('020102030405', '020102030406')),
        'NOT_READY',
      );
      expect(result(idle.replaceFirst('05010201', '05010301')), 'NOT_READY');
      for (var n = 0; n < idle.length; n += 2) {
        expect(result(idle.substring(0, n)), 'NOT_READY');
      }
    },
  );
}
