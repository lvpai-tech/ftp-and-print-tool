// Isolated Flutter Windows target. Never initialize accounts or native printing.
import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:lvpai_ftp_client/diagnostics/windows_semantics.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/printing/ui/printer_status.dart';
import 'package:lvpai_ftp_client/ui/workstation_selectable_text.dart';

void main() {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final session = Platform.environment['LVPAI_DEBUG_DIR'];
  if (session == null || !Platform.isWindows) {
    throw StateError('Use graphics_stress.py');
  }
  final reset = resetWindowsSemantics();
  final bridge = PrintBridge();
  var tick = 0;
  final status = ValueNotifier<int>(0);
  Timer.periodic(const Duration(milliseconds: 250), (_) {
    if (File('$session/stop').existsSync()) exit(0);
    tick++;
    bridge.snapshot = {
      'state': {'printBusy': tick.isOdd, 'pollingForJobs': true},
    };
    status.value = tick;
  });
  runApp(
    MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('隔离图形测试 · 不连接打印机')),
        body: ValueListenableBuilder<int>(
          valueListenable: status,
          builder: (context, value, _) => Column(
            children: [
              AutoPrintControl(bridge: bridge, onChange: (_, _) {}),
              WorkstationSelectableText('轮询 $value · ${bridge.printing}'),
              Expanded(
                child: GridView.count(
                  crossAxisCount: 6,
                  children: List.generate(
                    24,
                    (i) => Card(
                      color: Colors
                          .primaries[(i + value) % Colors.primaries.length],
                      child: Center(child: Text('预览 $i · $value')),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  var recorded = false;
  void recordFrame(Duration _) {
    if (recorded || !binding.platformDispatcher.semanticsEnabled) return;
    recorded = true;
    File('$session/frames.log').writeAsStringSync(
      '$pid ${DateTime.now().toIso8601String()} semantics=true reset=$reset\n',
      mode: FileMode.append,
    );
  }

  binding.addPersistentFrameCallback(recordFrame);
}
