import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'branding.dart';
import 'ui/design.dart';
import 'ui/transfer_page.dart';
import 'ui/workstation_entry.dart';
import 'ui/workstation_shell.dart';
import 'workstation_session.dart';

final _desktop = Platform.isWindows || Platform.isMacOS;

class PhotoFtpApp extends StatelessWidget {
  const PhotoFtpApp({super.key, this.session, this.navigatorKey});
  final WorkstationSession? session;
  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: navigatorKey,
    debugShowCheckedModeBanner: false,
    title: session == null ? '$appBrandName · 照片上传' : workstationTitle,
    theme: ThemeData(
      useMaterial3: true,
      fontFamily: _desktop ? WorkText.family : null,
      textTheme: _desktop ? WorkText.theme : null,
      primaryTextTheme: _desktop ? WorkText.theme : null,
      fontFamilyFallback: const [
        'Microsoft YaHei',
        'PingFang SC',
        'sans-serif',
      ],
      colorScheme:
          ColorScheme.fromSeed(
            seedColor: WorkstationStyle.accent,
            surface: WorkstationStyle.card,
          ).copyWith(
            primary: WorkstationStyle.accent,
            onPrimary: Colors.white,
            onSurface: WorkstationStyle.ink,
            error: WorkstationStyle.bad,
            outlineVariant: WorkstationStyle.line,
          ),
      scaffoldBackgroundColor: WorkstationStyle.bg,
      filledButtonTheme: FilledButtonThemeData(
        style:
            FilledButton.styleFrom(
              shape: WorkstationStyle.controlShape,
              minimumSize: const Size(64, 40),
            ).copyWith(
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.disabled)) return null;
                if (states.contains(WidgetState.pressed)) {
                  return const Color(0xff973b0b);
                }
                if (states.contains(WidgetState.hovered)) {
                  return WorkstationStyle.brandText;
                }
                return WorkstationStyle.accent;
              }),
            ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: WorkstationStyle.controlShape,
          minimumSize: const Size(64, 40),
          foregroundColor: WorkstationStyle.ink,
          backgroundColor: Colors.white,
          side: const BorderSide(color: WorkstationStyle.controlBorder),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: WorkstationStyle.brandText,
          shape: WorkstationStyle.controlShape,
        ),
      ),
      dividerColor: WorkstationStyle.line,
      appBarTheme: const AppBarTheme(
        backgroundColor: WorkstationStyle.card,
        foregroundColor: WorkstationStyle.ink,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: WorkstationStyle.card,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 14,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: WorkstationStyle.line),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: WorkstationStyle.line),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(
            color: WorkstationStyle.accent,
            width: 1.4,
          ),
        ),
        labelStyle: WorkText.detail.copyWith(color: WorkstationStyle.muted),
      ),
    ),
    home: session == null
        ? const TransferPage()
        : session!.account == null
        ? WorkstationShell(session: session!)
        : WorkstationEntry(session: session!),
  );
}
