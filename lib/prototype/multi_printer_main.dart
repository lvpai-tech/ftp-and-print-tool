import 'package:material_ui/material_ui.dart';

import 'multi_printer_prototype.dart';

void main() {
  runApp(
    MaterialApp(
      title: '打印照片 · 多打印机原型',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff167769)),
        scaffoldBackgroundColor: const Color(0xfff3f6f7),
        fontFamily: const String.fromEnvironment(
          'MULTI_PRINTER_PREVIEW_FONT',
          defaultValue: 'Microsoft YaHei UI',
        ),
        fontFamilyFallback: const [
          'Microsoft YaHei',
          'PingFang SC',
          'sans-serif',
        ],
      ),
      home: const MultiPrinterPrototype(),
    ),
  );
}
