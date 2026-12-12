import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/manual_batch/card_decoder.dart';

import 'support/card_photo.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('真实Code128识别，普通游客照无条码仍保留', () async {
    final root = await Directory.systemTemp.createTemp('card-decoder-');
    addTearDown(() => root.delete(recursive: true));
    final end = await photo(root, 'end', secret: 'TEST00002522');
    expect(await decodeCard(end), 'TEST00002522');
    expect(await decodeCard(await photo(root, 'visitor')), isNull);
    expect(cardSecret('2522'), isNull);
    expect(
      cardSecret('https://test.invalid/?qrSecret=TEST00002522'),
      'TEST00002522',
    );
  });
}
