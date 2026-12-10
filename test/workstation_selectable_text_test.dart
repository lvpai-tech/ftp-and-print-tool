import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/ui/workstation_selectable_text.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('工作台只读文案不直接使用 SelectableText', () {
    final rawSelectableText = RegExp(r'\bSelectableText(?:\s*\.\s*rich)?\s*\(');
    final violations =
        Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .where(
              (file) => rawSelectableText.hasMatch(file.readAsStringSync()),
            )
            .map((file) => file.path)
            .toList()
          ..sort();
    expect(violations, isEmpty, reason: '请用 WorkstationSelectableText');
  });

  testWidgets('可复制状态更新保留语义且不会创建编辑框', (tester) async {
    final semantics = tester.ensureSemantics();

    Future<void> showStatus(String status) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkstationSelectableText(
            status,
            semanticsLabel: '打印状态：$status',
          ),
        ),
      ),
    );

    try {
      await showStatus('正在读取');
      expect(find.bySemanticsLabel('打印状态：正在读取'), findsOneWidget);
      await showStatus('准备就绪');
      expect(find.bySemanticsLabel('打印状态：准备就绪'), findsOneWidget);
      expect(find.byType(SelectionArea), findsOneWidget);
      expect(find.byType(EditableText), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });
}
