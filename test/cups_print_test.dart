import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/printing/native/cups.dart';

void main() {
  test('CUPS 枚举本机队列，通过 IPP 送打并读取真实响应的作业号', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final scratch = await Directory.systemTemp.createTemp('lvpai-cups-test-');
    addTearDown(() => scratch.delete(recursive: true));
    final file = await File('${scratch.path}/page.pdf')
        .writeAsString('%PDF-fixture');
    final requests = <(String, Uint8List)>[];
    var rejected = false;
    server.listen((request) async {
      final bytes = BytesBuilder();
      await for (final chunk in request) {
        bytes.add(chunk);
      }
      final data = bytes.takeBytes();
      requests.add((request.uri.path, data));
      final operation = ByteData.sublistView(data).getUint16(2);
      final reply = switch (operation) {
        0x4002 => _reply(0, 4, 0x42, 'printer-name', utf8.encode('cards')),
        0x000b => _reply(
          0,
          4,
          0x44,
          'media-supported',
          utf8.encode('om_card_54x90mm'),
        ),
        2 when rejected => _reply(0x040b, 2, 0x21, 'job-id', [0, 0, 0, 0]),
        2 => _reply(0, 2, 0x21, 'job-id', [0, 0, 0, 47]),
        _ => throw StateError('意外 IPP 操作 $operation'),
      };
      request.response.add(reply);
      await request.response.close();
    });
    final cups = PrintCups(
      connectionFactory: (_, _, _) =>
          Socket.startConnect(server.address, server.port),
    );
    expect(await cups.list(), ['cards']);
    final media = await cups.pickupMedia('cards', 54, 90);
    Future<int> send() => cups.submit(
      'cards',
      file,
      '取片卡样张',
      media: media,
      format: 'application/pdf',
    );
    expect(await send(), 47);
    expect(requests.map((request) => request.$1), [
      '/',
      '/printers/cards',
      '/printers/cards',
    ]);
    final submitted = utf8.decode(requests.last.$2, allowMalformed: true);
    expect(submitted, contains('ipp-attribute-fidelity'));
    expect(submitted, contains('om_card_54x90mm'));
    expect(submitted, contains('取片卡样张'));
    expect(submitted, endsWith('%PDF-fixture'));
    rejected = true;
    await expectLater(send(), throwsA(isA<CupsPrintRejected>()));
    expect(requests, hasLength(4));
  });
}

List<int> _reply(
  int code,
  int group,
  int valueTag,
  String name,
  List<int> value,
) => [
  1,
  1,
  code >> 8,
  code & 255,
  0,
  0,
  0,
  1,
  group,
  valueTag,
  0,
  name.length,
  ...ascii.encode(name),
  0,
  value.length,
  ...value,
  3,
];
