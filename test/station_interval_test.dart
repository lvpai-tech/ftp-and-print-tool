import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:lvpai_ftp_client/auto_upload/station_photo_batches.dart';
import 'package:lvpai_ftp_client/auto_upload/cos_upload.dart';
import 'package:lvpai_ftp_client/ui/station_interval.dart';

void main() {
  for (final height in [700.0, 420.0]) {
    testWidgets('机位间隔自定义和恢复默认（$height）', (tester) async {
      await tester.binding.setSurfaceSize(Size(760, height));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final writes = <int>[];
      final client = MockClient((req) async {
        expect(
          req.url.path,
          '/api/operation/workstation-upload/stations/17/photo-batches/interval',
        );
        expect(req.headers['Authorization'], 'Bearer staff');
        if (req.method == 'POST') {
          final change = jsonDecode(req.body);
          expect(change['day'], '2026-12-28');
          writes.add(change['seconds'] as int);
        }
        return http.Response(
          jsonEncode({
            'code': 200,
            'data': {
              'day': '2026-12-28',
              'canWrite': true,
              'seconds': writes.lastOrNull ?? 30,
            },
          }),
          200,
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StationInterval(
              api: StationPhotoBatches(
                client,
                CosUploadProfile('https://example.com', '17', 'a' * 64),
                () => 'staff',
              ),
              name: 'A08',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(String text) async {
        final finder = find.text(text).last;
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap('异常间隔  30 秒');

      for (final s in ['0', '1.2', '65536', '1', '180', '181', '65535']) {
        await tester.enterText(find.byType(TextField), s);
        await tester.pumpAndSettle();
        expect(
          tester
                  .widget<FilledButton>(
                    find.widgetWithText(FilledButton, '确认修改'),
                  )
                  .onPressed !=
              null,
          ['1', '180', '181', '65535'].contains(s),
        );
      }
      await tap('确认修改');
      await tap('异常间隔  65535 秒 · 今日');
      await tap('恢复默认 30 秒');
      await tap('确认修改');
      expect(writes, [65535, 30]);
      expect(find.text('异常间隔  30 秒'), findsOneWidget);
    });
  }
}
