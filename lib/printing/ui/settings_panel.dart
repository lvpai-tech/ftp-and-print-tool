import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/dropdown_field.dart';
import '../../ui/design.dart';
import '../../ui/workstation_form_dialog.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_session.dart';
import '../native/macos_epson_setup.dart';
import '../print_bridge.dart';
import 'design.dart';
import 'print_enrollment_panel.dart';

/// Detects Epson L8050 from a queue name and CUPS/Windows driver label.
bool isEpsonL8050Printer({
  required String name,
  required String driverName,
  required bool isWindows,
}) {
  final driver = driverName.toLowerCase();
  if (isWindows) return driver == 'epson l8050 series';
  return name.toLowerCase().contains('l8050') || driver.contains('l8050');
}

const _epsonL8050DriverPage =
    'https://www.epson.com.cn/drive/6994de01ecb54572bf7b3e37dabe5e5f.html';

enum _PhotoPaper {
  photo('相纸'),
  plain('普通纸');

  const _PhotoPaper(this.label);

  final String label;

  static _PhotoPaper? fromWindowsMedia(String? id, String label) {
    // DEVMODE reserves media IDs 1 and 3 for plain and glossy paper.
    if (id == '1') return plain;
    if (id == '3') return photo;
    final name = label.trim().toLowerCase();
    return switch (name) {
      '普通纸' || 'plain' || 'plain paper' => plain,
      _
          when name.contains('相纸') ||
              name.contains('照片纸') ||
              name.contains('光泽纸') ||
              name.contains('photo paper') ||
              name.contains('glossy paper') ||
              name == 'glossy' ||
              name.endsWith(' glossy') =>
        photo,
      _ => null,
    };
  }
}

class SettingsPanel extends StatefulWidget {
  const SettingsPanel({
    super.key,
    required this.bridge,
    required this.perform,
    this.embedded = false,
    this.showChecks = false,
    this.session,
  }) : _addPrinterOptions = null;

  const SettingsPanel._addPrinter({
    required this.bridge,
    required this.perform,
    required List<String> options,
  }) : _addPrinterOptions = options,
       embedded = true,
       showChecks = false,
       session = null;

  final PrintBridge bridge;
  final Perform perform;
  final bool embedded, showChecks;
  final WorkstationSession? session;
  final List<String>? _addPrinterOptions;
  @override
  State<SettingsPanel> createState() => _SettingsPanelState();
}

class _SettingsPanelState extends State<SettingsPanel> {
  final printForm = GlobalKey<FormState>();
  late final TextEditingController? dpi;
  late final TextEditingController pickupLocation;
  late bool highPrintQuality;
  bool epsonPhotoPreset = false;
  Map<String, String>? macPhotoOptions;
  Map<String, String>? windowsPhotoOptions;
  bool get addingPrinter => widget._addPrinterOptions != null;
  bool savingPrinter = false;
  bool dispatchEnabled = true;
  List<String> printers = [];
  Set<String> epsonL8050Printers = {};
  String? printer;
  String? printerError;
  bool loadingPrinters = false;
  bool checkingPrinters = false;
  String? printerStatus;
  bool get autoSaveSettings => Platform.isMacOS || Platform.isWindows;

  String? dpiError;
  Json? macPhotoCapabilities;
  bool readingDpi = false;
  int dpiRequest = 0;

  Future<void> openEpsonDriverDownload() async {
    try {
      final opened = await launchUrl(
        Uri.parse(_epsonL8050DriverPage),
        mode: LaunchMode.externalApplication,
      );
      if (!opened) throw StateError('无法打开爱普生 L8050 驱动下载页。');
    } catch (error) {
      if (!mounted) return;
      await showAppMessage(
        context,
        title: '打开驱动下载页失败',
        message: appErrorMessage(error),
      );
    }
  }

  bool configuringEpson = false;
  String? epsonSetupStatus;

  Future<void> configureEpson({bool useLocalPackage = false}) async {
    if (configuringEpson) return;
    setState(() {
      configuringEpson = true;
      epsonSetupStatus = '正在检查 Epson 驱动…';
    });
    final setup = MacEpsonSetup();
    try {
      if (!await setup.driverInstalled()) {
        String? path;
        if (useLocalPackage) {
          final file = await openFile(
            acceptedTypeGroups: const [
              XTypeGroup(label: 'Epson 安装包', extensions: ['dmg', 'pkg']),
            ],
          );
          if (file == null || !mounted) return;
          path = file.path;
        }
        if (!mounted) return;
        setState(
          () => epsonSetupStatus = path == null
              ? '正在下载 Epson 安装包，请按系统安装器提示完成安装…'
              : '正在验证 Epson 安装包，请按系统安装器提示完成安装…',
        );
        await setup.install(localPath: path);
      }
      if (!mounted) return;
      await loadPrinters();
      if (!mounted) return;
      if (printerError != null) throw StateError(printerError!);
      if (epsonL8050Printers.isEmpty) {
        setState(() => epsonSetupStatus = '驱动已安装，正在搜索 Epson L8050…');
        final devices = await setup.discover();
        if (!mounted) return;
        if (devices.isEmpty) {
          throw StateError('驱动已安装。请连接 Epson L8050，再次点击安装并配置。');
        }
        final device = devices.length == 1
            ? devices.single
            : await showDialog<String>(
                context: context,
                builder: (context) => SimpleDialog(
                  title: const Text('选择 Epson L8050'),
                  children: [
                    for (final uri in devices)
                      SimpleDialogOption(
                        onPressed: () => Navigator.of(context).pop(uri),
                        child: Text(Uri.decodeFull(uri)),
                      ),
                  ],
                ),
              );
        if (device == null || !mounted) return;
        await setup.addQueue(device);
        if (!mounted) return;
        await loadPrinters(refreshResolution: true);
      }
      if (!mounted) return;
      if (printerError != null) throw StateError(printerError!);
      final name = epsonL8050Printers.firstOrNull;
      if (name == null) throw StateError('系统尚未登记 Epson L8050 打印队列。');
      await widget.bridge.call('photoPrinterCapabilities', [name]);
      if (!mounted) return;
      await showAppMessage(
        context,
        title: 'Epson L8050 配置完成',
        message: '已验证系统队列「$name」，可在工作台打印设置中选择。',
      );
    } catch (error) {
      if (!mounted) return;
      await showAppMessage(
        context,
        title: 'Epson L8050 配置未完成',
        message: appErrorMessage(error),
      );
    } finally {
      if (mounted) {
        setState(() {
          configuringEpson = false;
          epsonSetupStatus = null;
        });
      }
    }
  }

  Future<void> inspectPrinter() async {
    final name = printer;
    if (name == null) return;
    setState(() {
      checkingPrinters = true;
      printerStatus = null;
    });
    try {
      final result = await widget.bridge.call('printerStatus', [name]);
      final status = result['printerStatus'];
      final jobs = result['jobs'];
      if (status is! String || status.trim().isEmpty || jobs is! List) {
        throw StateError('无法读取「$name」的状态，请检查连接。');
      }
      if (mounted && printer == name) {
        final capabilities = result['capabilities'];
        var details = '$name：${_printerState(status)}（${jobs.length} 项任务）';
        if (Platform.isMacOS) {
          for (final job in jobs.whereType<Map>()) {
            if (job['resolution'] case final String resolution) {
              details +=
                  '\n作业 #${job['id']} 分辨率（IPP 读回）：'
                  '${_formatResolution(resolution)}';
            }
          }
        } else if (!Platform.isWindows && capabilities is Map) {
          final resolutions = List<String>.from(capabilities['resolutions']);
          final resolutionText = resolutions.isEmpty
              ? '驱动未公开数值分辨率'
              : '驱动分辨率：${resolutions.join('、').replaceAll(' x ', ' × ')} DPI';
          final high = capabilities['high'] == true
              ? '驱动接受高画质档'
              : '画质以系统打印首选项为准';
          details = '$details\n$resolutionText · $high';
        }
        setState(() {
          printerStatus = details;
          if (Platform.isMacOS && capabilities is Map) {
            macPhotoCapabilities = Json.from(capabilities);
            dpiError = null;
          }
        });
      }
    } catch (e) {
      if (mounted &&
          printer == name &&
          (!addingPrinter || ModalRoute.of(context)?.isActive == true)) {
        setState(() => printerStatus = null);
        await showAppMessage(
          context,
          title: '操作未完成',
          message: appErrorMessage(e),
        );
      }
    } finally {
      if (mounted) setState(() => checkingPrinters = false);
    }
  }

  String _printerState(String status) => status
      .split(',')
      .map((part) {
        final flag = part.trim();
        return const {
              'Normal': '正常',
              'Idle': '空闲',
              'Offline': '离线',
              'PaperOut': '缺纸',
              'PaperJam': '卡纸',
              'Error': '故障',
              'Printing': '打印中',
              'Busy': '忙碌',
              'Paused': '已暂停',
              'RejectingJobs': '拒收作业',
              'Unknown': '状态未知',
            }[flag] ??
            flag;
      })
      .join('、');

  String _formatResolution(String value) {
    final formatted = value.replaceAll(' x ', ' × ');
    return formatted.endsWith(' dpcm') ? formatted : '$formatted DPI';
  }

  @override
  void initState() {
    super.initState();
    final savedPrinter = addingPrinter
        ? null
        : widget.bridge.config['printer'] as String?;
    printer = savedPrinter?.isNotEmpty == true ? savedPrinter : null;
    dpi = Platform.isWindows || Platform.isMacOS
        ? null
        : TextEditingController(
            text: addingPrinter
                ? '300'
                : '${widget.bridge.config['printDpi'] ?? 300}',
          );
    pickupLocation = TextEditingController();
    highPrintQuality =
        !addingPrinter && widget.bridge.config['highPrintQuality'] == true;
    if (printer case final name?) selectPrinter(name);
    if (!addingPrinter) loadPrinters();
  }

  @override
  void dispose() {
    dpi?.dispose();
    pickupLocation.dispose();
    super.dispose();
  }

  Future<bool> savePrintSettings({bool makeDefault = false}) async {
    final name = printer;
    if (name == null || printForm.currentState?.validate() != true) {
      return false;
    }
    final resolution = dpi == null
        ? null
        : int.parse(dpi!.text.trim(), radix: 10);
    final manageDevices =
        Platform.isWindows ||
        addingPrinter ||
        widget.bridge.config['photoPrinters'] is List ||
        pickupLocation.text.trim().isNotEmpty;
    final devices = [...managedPrinters];
    if (manageDevices) {
      final index = devices.indexWhere((entry) => entry['printer'] == name);
      final savedResolution = index < 0 ? null : devices[index]['printDpi'];
      final device = {
        if (Platform.isWindows && index >= 0) ...devices[index],
        'printer': name,
        'location': pickupLocation.text.trim(),
        if (!Platform.isMacOS) 'printDpi': ?(resolution ?? savedResolution),
        'highPrintQuality': highPrintQuality,
        if (Platform.isWindows) 'windowsPhotoOptions': ?windowsPhotoOptions,
        if (Platform.isMacOS) ...{
          'epsonPhotoPreset': epsonPhotoPreset,
          'macPhotoOptions': ?macPhotoOptions,
        },
        'autoPrint': dispatchEnabled,
      };
      if (index < 0) {
        devices.add(device);
      } else {
        devices[index] = device;
      }
    }
    final saved = await widget.perform('saveConfig', [
      if (manageDevices)
        {'photoPrinters': devices, if (makeDefault) 'printer': name}
      else
        {
          'printer': name,
          'printDpi': ?resolution,
          if (Platform.isWindows) 'highPrintQuality': highPrintQuality,
          if (Platform.isMacOS) ...{
            'epsonPhotoPreset': epsonPhotoPreset,
            'macPhotoOptions': ?macPhotoOptions,
          },
        },
    ]);
    if (saved && mounted && !addingPrinter) _showSavedMessage();
    return saved;
  }

  void _showSavedMessage() {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('打印设置已保存')));
  }

  Future<void> _openAddPrinter() async {
    final configuredNames = managedPrinters
        .map((entry) => entry['printer'])
        .toSet();
    final options = printers
        .where((name) => !configuredNames.contains(name))
        .toList();
    final added = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => SettingsPanel._addPrinter(
        bridge: widget.bridge,
        perform: widget.perform,
        options: options,
      ),
    );
    if (added == null || !mounted) return;
    setState(() => selectPrinter(added));
    _showSavedMessage();
  }

  Future<void> _addSelectedPrinter() async {
    final name = printer;
    if (name == null || savingPrinter || widget.bridge.busy) return;
    setState(() => savingPrinter = true);
    final saved = await savePrintSettings();
    if (!mounted) return;
    if (saved) {
      Navigator.of(context).pop(name);
    } else {
      setState(() => savingPrinter = false);
    }
  }

  Future<void> choosePrinter(String name) async {
    final previous = printer;
    setState(() => selectPrinter(name));
    if (!autoSaveSettings ||
        addingPrinter ||
        widget.bridge.config['photoPrinters'] is List) {
      return;
    }
    if (await savePrintSettings(makeDefault: Platform.isWindows) || !mounted) {
      return;
    }
    setState(() {
      if (previous != null) {
        selectPrinter(previous);
      } else {
        printer = null;
        resetResolution();
      }
    });
  }

  Future<void> editPrinterLocation() async {
    final name = printer;
    final previous = pickupLocation.text;
    var draft = previous;
    final value = await showDialog<String>(
      context: context,
      builder: (context) => WorkstationFormDialog(
        title: '打印机位置备注',
        content: TextFormField(
          initialValue: previous,
          autofocus: true,
          maxLength: 40,
          onChanged: (value) => draft = value,
          onFieldSubmitted: (value) => Navigator.of(context).pop(value.trim()),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(draft.trim()),
            child: const Text('完成'),
          ),
        ],
      ),
    );
    if (!mounted || printer != name || value == null || value == previous) {
      return;
    }
    pickupLocation.text = value;
    if (!await savePrintSettings() && mounted) pickupLocation.text = previous;
  }

  Future<void> changeDispatch(bool value) async {
    final previous = dispatchEnabled;
    setState(() => dispatchEnabled = value);
    if (autoSaveSettings &&
        !addingPrinter &&
        !await savePrintSettings() &&
        mounted) {
      setState(() => dispatchEnabled = previous);
    }
  }

  List<Json> get managedPrinters {
    final config = widget.bridge.config;
    final devices = config['photoPrinters'];
    if (devices is List) {
      return devices.map((entry) => Json.from(entry as Map)).toList();
    }
    final saved = config['printer'];
    return [
      if (saved is String && saved.isNotEmpty)
        {
          'printer': saved,
          'location': '',
          if (!Platform.isMacOS) 'printDpi': config['printDpi'] ?? 300,
          'highPrintQuality': config['highPrintQuality'] == true,
          if (Platform.isMacOS)
            'epsonPhotoPreset': config['epsonPhotoPreset'] == true,
          if (Platform.isMacOS && config['macPhotoOptions'] != null)
            'macPhotoOptions': config['macPhotoOptions'],
          'autoPrint': true,
        },
    ];
  }

  void resetResolution() {
    dpiRequest++;
    readingDpi = false;
    dpiError = null;
    macPhotoCapabilities = null;
  }

  void selectPrinter(String value) {
    resetResolution();
    printer = value;
    printerStatus = null;
    final device = managedPrinters
        .where((entry) => entry['printer'] == value)
        .firstOrNull;
    final options = device?['macPhotoOptions'];
    macPhotoOptions = options is Map ? Map<String, String>.from(options) : null;
    final windowsOptions = device?['windowsPhotoOptions'];
    windowsPhotoOptions = windowsOptions is Map
        ? Map<String, String>.from(windowsOptions)
        : null;
    if (device != null) {
      dpi?.text = '${device['printDpi']}';
      pickupLocation.text = '${device['location']}';
      dispatchEnabled = device['autoPrint'] == true;
      highPrintQuality = device['highPrintQuality'] == true;
      epsonPhotoPreset = device['epsonPhotoPreset'] == true;
    } else {
      highPrintQuality = false;
      epsonPhotoPreset = false;
      dpi?.text = '300';
      if (Platform.isWindows && !addingPrinter) {
        pickupLocation.clear();
        dispatchEnabled = true;
      }
    }
    if (Platform.isMacOS) unawaited(readPhotoCapabilities(value));
  }

  Future<void> readPhotoCapabilities(String name) async {
    final request = ++dpiRequest;
    setState(() {
      readingDpi = true;
      dpiError = null;
    });
    try {
      final result = await widget.bridge.call('photoPrinterCapabilities', [
        name,
      ]);
      if (!mounted || request != dpiRequest) return;
      setState(() => macPhotoCapabilities = Json.from(result as Map));
    } catch (error) {
      if (mounted && request == dpiRequest) {
        setState(() {
          macPhotoCapabilities = null;
          dpiError = appErrorMessage(error);
        });
      }
    } finally {
      if (mounted && request == dpiRequest) setState(() => readingDpi = false);
    }
  }

  Future<void> openMacPhotoParameters(String name) async {
    final capabilities = widget.bridge
        .call('photoPrinterCapabilities', [name])
        .then((response) => Json.from(response as Map));
    final draft = <String, String>{
      if (macPhotoOptions case final options?)
        ...options
      else if (epsonPhotoPreset) ...{
        'media': '13',
        'quality': '5',
        'bidirectional': '1',
      },
    };
    var saving = false;
    final selected = await showDialog<Map<String, String>>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => FutureBuilder<Json>(
          future: capabilities,
          builder: (context, snapshot) {
            final data = snapshot.data;
            final supported = data?['photoOptions'] as Map? ?? const {};
            final resolution = data?['defaultResolution'];
            const fields = {
              'media': '相纸类型',
              'quality': '画质',
              'bidirectional': '双向打印',
              'resolution': '驱动输出分辨率',
            };
            bool supportedDraft(Map<String, String> values) =>
                values.entries.every(
                  (entry) => (supported[entry.key] as List? ?? const [])
                      .contains(entry.value),
                );
            return PopScope(
              canPop: !saving,
              child: WorkstationFormDialog(
                title: '打印机参数',
                canClose: !saving,
                content: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name),
                    if (data?['driverName'] case final String driver)
                      Text(driver),
                    const SizedBox(height: 12),
                    const Text('照片纸型：4 × 6 英寸'),
                    if (snapshot.connectionState != ConnectionState.done)
                      const Text('正在读取驱动能力…')
                    else if (snapshot.hasError)
                      Text('读取驱动能力失败：${appErrorMessage(snapshot.error!)}')
                    else ...[
                      Text(
                        '队列默认分辨率：${resolution is String ? _formatResolution(resolution) : 'CUPS 未报告'}',
                      ),
                      for (final field in fields.entries) ...[
                        const SizedBox(height: 12),
                        _macPhotoOption(
                          field.key,
                          field.value,
                          (supported[field.key] as List? ?? const [])
                              .cast<String>(),
                          draft[field.key],
                          saving
                              ? null
                              : (value) async {
                                  final previous = Map<String, String>.of(
                                    draft,
                                  );
                                  if (value == (previous[field.key] ?? '')) {
                                    return;
                                  }
                                  setDialogState(() {
                                    if (value.isEmpty) {
                                      draft.remove(field.key);
                                    } else {
                                      draft[field.key] = value;
                                    }
                                  });
                                  if (addingPrinter || !supportedDraft(draft)) {
                                    return;
                                  }
                                  setDialogState(() => saving = true);
                                  final saved = await applyMacPhotoOptions(
                                    Map<String, String>.of(draft),
                                  );
                                  if (!context.mounted) return;
                                  setDialogState(() {
                                    saving = false;
                                    if (!saved) {
                                      draft
                                        ..clear()
                                        ..addAll(previous);
                                    }
                                  });
                                },
                        ),
                      ],
                    ],
                  ],
                ),
                actions: [
                  OutlinedButton(
                    onPressed: saving
                        ? null
                        : () => openPrinterPreferences(name),
                    child: const Text('打开系统打印偏好'),
                  ),
                  if (data != null)
                    FilledButton(
                      onPressed:
                          saving || (addingPrinter && !supportedDraft(draft))
                          ? null
                          : () =>
                                Navigator.of(dialogContext)
                                    .pop(addingPrinter ? draft : null),
                      child: Text(
                        saving
                            ? '正在保存…'
                            : addingPrinter
                            ? '应用到打印设置'
                            : '完成',
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
    if (!mounted || selected == null || printer != name) return;
    await applyMacPhotoOptions(selected);
  }

  Future<bool> applyMacPhotoOptions(Map<String, String> selected) async {
    final previousOptions = macPhotoOptions;
    final previousPreset = epsonPhotoPreset;
    setState(() {
      macPhotoOptions = selected;
      epsonPhotoPreset = false;
    });
    if (addingPrinter || await savePrintSettings()) return true;
    if (mounted) {
      setState(() {
        macPhotoOptions = previousOptions;
        epsonPhotoPreset = previousPreset;
      });
    }
    return false;
  }

  Future<void> openWindowsPhotoParameters(String name) async {
    var draft = <String, String>{...?windowsPhotoOptions};
    var legacyHigh = highPrintQuality;
    var saving = false;
    final adding = addingPrinter;
    Future<Json> read() async => Json.from(
      await widget.bridge.call('windowsPhotoSettings', [
        name,
        legacyHigh,
        draft,
      ]) as Map,
    );
    var capabilities = read();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => FutureBuilder<Json>(
          future: capabilities,
          builder: (context, snapshot) {
            final data = snapshot.data;
            final supported = data?['photoOptions'] as Map? ?? const {};
            final loading = snapshot.connectionState != ConnectionState.done;
            final optionError = data?['optionError'] as String?;
            final invalid = optionError?.isNotEmpty == true;
            final dpiX = data?['dpiX'], dpiY = data?['dpiY'];
            final defaultMedia = data?['defaultMedia'] as String? ?? '';
            final media = <String, String>{
              for (final option in (supported['media'] as List? ?? const []))
                option['id'] as String: option['label'] as String,
            };
            const fields = {'quality': '画质', 'resolution': '驱动输出分辨率'};

            Future<void> change(Map<String, String> next, bool high) async {
              final previous = draft;
              final previousHigh = legacyHigh;
              final previousSaved = windowsPhotoOptions;
              final previousSavedHigh = highPrintQuality;
              setDialogState(() {
                draft = next;
                legacyHigh = high;
                if (adding) {
                  capabilities = read();
                } else {
                  saving = true;
                }
              });
              if (adding) return;
              windowsPhotoOptions = next;
              highPrintQuality = high;
              final saved = await savePrintSettings();
              if (!saved && mounted) {
                windowsPhotoOptions = previousSaved;
                highPrintQuality = previousSavedHigh;
              }
              if (!context.mounted) return;
              setDialogState(() {
                saving = false;
                if (saved) {
                  capabilities = read();
                } else {
                  draft = previous;
                  legacyHigh = previousHigh;
                }
              });
            }

            void changeOption(String field, String value) {
              final isQuality = field == 'quality';
              if (value == 'legacy' ||
                  (value == (draft[field] ?? '') &&
                      !(isQuality && legacyHigh))) {
                return;
              }
              final next = {...draft};
              if (value.isEmpty) {
                next.remove(field);
              } else {
                next[field] = value;
              }
              unawaited(change(next, !isQuality && legacyHigh));
            }

            final theme = Theme.of(context);
            final smallText = theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            );
            return PopScope(
              canPop: !saving,
              child: WorkstationFormDialog(
                title: '照片打印设置',
                canClose: !saving,
                content: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name),
                    if (data?['driverName'] case final String driver
                        when driver.isNotEmpty && driver != name)
                      Text('驱动：$driver', style: smallText),
                    Text('照片尺寸：4 × 6 英寸', style: smallText),
                    const SizedBox(height: 16),
                    if (loading)
                      const Text('正在读取驱动能力…')
                    else if (snapshot.hasError)
                      Text('读取驱动能力失败：${appErrorMessage(snapshot.error!)}')
                    else ...[
                      if (invalid) Text('已选设置无法使用：$optionError'),
                      if (invalid)
                        TextButton(
                          onPressed: saving ? null : () => change({}, false),
                          child: const Text('恢复全部跟随驱动'),
                        ),
                      _windowsPaperField(
                        media: media,
                        selected: draft['media'],
                        defaultMedia: defaultMedia,
                        onChanged: saving
                            ? null
                            : (value) => changeOption('media', value),
                      ),
                      const SizedBox(height: 6),
                      Text('相纸：有涂层，适合打印正式照片。', style: smallText),
                      Text('普通纸：日常复印纸，适合试打。', style: smallText),
                      for (final field in fields.entries) ...[
                        const SizedBox(height: 12),
                        _windowsPhotoOption(
                          key: field.key,
                          label: field.value,
                          available: supported[field.key] as List? ?? const [],
                          selected: field.key == 'quality' && legacyHigh
                              ? draft[field.key] ?? 'legacy'
                              : draft[field.key],
                          defaultValue: switch (field.key) {
                            'quality' => _windowsQualityLabel(
                              data?['defaultQuality'] as String? ?? '',
                            ),
                            _ =>
                              (data?['defaultResolution'] as String?)
                                  ?.replaceAll(' x ', ' × '),
                          },
                          onChanged: saving
                              ? null
                              : (value) => changeOption(field.key, value),
                        ),
                      ],
                      const SizedBox(height: 12),
                      if (!invalid && dpiX != null && dpiY != null)
                        Text('当前作业画布：$dpiX × $dpiY DPI', style: smallText),
                      if ((data?['ticketError'] as String?)?.isNotEmpty == true)
                        Text('部分选项由系统打印首选项管理。', style: smallText),
                      Text('双向打印在系统打印首选项中设置。', style: smallText),
                    ],
                  ],
                ),
                actions: [
                  OutlinedButton(
                    onPressed: saving
                        ? null
                        : () async {
                            await openPrinterPreferences(name);
                            if (context.mounted) {
                              final updated = read();
                              setDialogState(() {
                                capabilities = updated;
                              });
                            }
                          },
                    child: const Text('打开系统打印首选项'),
                  ),
                  FilledButton(
                    onPressed:
                        saving ||
                            (adding &&
                                (loading || invalid || snapshot.hasError))
                        ? null
                        : () {
                            if (adding && printer == name) {
                              setState(() {
                                windowsPhotoOptions = draft;
                                highPrintQuality = legacyHigh;
                              });
                            }
                            Navigator.of(dialogContext).pop();
                          },
                    child: Text(
                      saving
                          ? '正在保存…'
                          : adding
                          ? '应用到打印设置'
                          : '完成',
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _windowsPaperField({
    required Map<String, String> media,
    required String? selected,
    required String defaultMedia,
    required ValueChanged<String>? onChanged,
  }) {
    final choices = <_PhotoPaper, String>{};
    for (final entry in media.entries) {
      final category = _PhotoPaper.fromWindowsMedia(entry.key, entry.value);
      if (category == null) continue;
      if (entry.key == '1' ||
          entry.key == '3' ||
          (entry.value == '光泽照片纸' && choices[category] != '3')) {
        choices[category] = entry.key;
      } else {
        choices.putIfAbsent(category, () => entry.key);
      }
    }
    // Preserve the queue default when it is one of several supported options.
    final currentDefault = media.entries
        .where((entry) => entry.value == defaultMedia)
        .singleOrNull;
    final defaultCategory = _PhotoPaper.fromWindowsMedia(
      currentDefault?.key,
      defaultMedia,
    );
    if (currentDefault != null && defaultCategory != null) {
      choices[defaultCategory] = currentDefault.key;
    }
    final premiumGlossy = media.entries
        .where(
          (entry) => entry.value.trim().toLowerCase() == 'epson premium glossy',
        )
        .firstOrNull;
    if (premiumGlossy != null) {
      choices[_PhotoPaper.photo] = premiumGlossy.key;
    }
    if (choices.isEmpty) {
      return const Text('请在系统打印首选项中选择纸张。');
    }
    final currentMedia = media[selected];
    final currentCategory = currentMedia == null
        ? null
        : _PhotoPaper.fromWindowsMedia(selected, currentMedia);
    return DropdownField<_PhotoPaper>(
      key: const ValueKey('windows-photo-paper'),
      label: '纸张',
      placeholder: switch ((selected, currentMedia)) {
        (null, _) => '使用系统设置',
        (_, null) => '请选择纸张',
        _ => '沿用已保存的纸张',
      },
      options: _PhotoPaper.values.where(choices.containsKey).toList(),
      value: selected == null ? defaultCategory : currentCategory,
      labelFor: (paper) => paper.label,
      onChanged: onChanged == null
          ? null
          : (paper) => onChanged(choices[paper]!),
    );
  }

  String _windowsQualityLabel(String id) => switch (id) {
    'Draft' => '草稿',
    'Normal' || 'Standard' => '标准',
    'High' || 'HighQuality' => '高画质',
    'AdvancedSetting' => '高级设置',
    _ => id,
  };

  Widget _windowsPhotoOption({
    required String key,
    required String label,
    required List<dynamic> available,
    required String? selected,
    required String? defaultValue,
    required ValueChanged<String>? onChanged,
  }) {
    final choices = <String, String>{
      '': defaultValue?.isNotEmpty == true ? '跟随驱动（$defaultValue）' : '跟随驱动',
      for (final option in available.cast<Map>())
        option['id'] as String: key == 'quality'
            ? _windowsQualityLabel(option['id'] as String)
            : (option['label'] as String).replaceAll(' x ', ' × '),
      if (selected == 'legacy') 'legacy': '沿用原有高画质',
    };
    if (choices.length == 1 && selected == null) {
      return Text('$label · ${choices['']}');
    }
    final invalid = selected != null && !choices.containsKey(selected);
    return DropdownField<String>(
      key: ValueKey('windows-photo-$key'),
      label: label,
      placeholder: '跟随驱动',
      value: invalid ? null : selected ?? '',
      options: choices.keys.toList(),
      labelFor: (value) => choices[value]!,
      errorText: invalid ? '请重选驱动支持的参数' : null,
      onChanged: onChanged,
    );
  }

  void openPhotoParameters(String name) {
    if (Platform.isWindows) {
      unawaited(openWindowsPhotoParameters(name));
    } else if (Platform.isMacOS) {
      unawaited(openMacPhotoParameters(name));
    } else {
      unawaited(openPrinterPreferences(name));
    }
  }

  Widget _macPhotoOption(
    String key,
    String label,
    List<String> options,
    String? selected,
    ValueChanged<String>? onChanged,
  ) {
    if (options.isEmpty && selected == null) {
      return Text('$label：跟随驱动');
    }
    final invalid = selected != null && !options.contains(selected);
    return DropdownField<String>(
      key: ValueKey('mac-photo-$key'),
      label: label,
      placeholder: '跟随驱动',
      value: invalid ? null : selected ?? '',
      errorText: invalid ? '驱动不再支持已保存选项，请重新选择' : null,
      options: ['', ...options],
      labelFor: (value) => switch ((key, value)) {
        (_, '') => '跟随驱动',
        ('media', '0') => '普通纸',
        ('media', '13') => 'Epson Premium Glossy',
        ('quality', '4') => '标准',
        ('quality', '5') => '高画质',
        ('bidirectional', '0') => '关闭',
        ('bidirectional', '1') => '开启',
        _ => _formatResolution(value),
      },
      onChanged: onChanged,
    );
  }

  Future<void> openPrinterPreferences(String name) async {
    try {
      await widget.bridge.openPrinterPreferences(name);
    } catch (error) {
      if (!mounted) return;
      await showAppMessage(
        context,
        title: '操作未完成',
        message: appErrorMessage(error),
      );
    }
  }

  Future<void> removePrinter(String name) async {
    final devices = managedPrinters
        .where((entry) => entry['printer'] != name)
        .toList();
    final saved = await widget.perform('saveConfig', [
      {'photoPrinters': devices},
    ]);
    if (!saved || !mounted) return;
    setState(() {
      printer = null;
      printerStatus = null;
      resetResolution();
      if (devices.isNotEmpty) selectPrinter(devices.first['printer'] as String);
    });
  }

  Future<void> setDefaultPrinter() async {
    if (printer == null) return;
    await widget.perform('saveConfig', [
      {'printer': printer},
    ]);
  }

  List<Map<String, dynamic>> get scenicProfiles {
    final raw = widget.bridge.config['scenicProfiles'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  String get activeScenicId =>
      '${widget.bridge.config['activeScenicProfileId'] ?? ''}';

  Future<void> loadPrinters({bool refreshResolution = false}) async {
    setState(() {
      loadingPrinters = true;
      printerError = null;
    });
    try {
      final includeDrivers = Platform.isWindows || Platform.isMacOS;
      final result = await widget.bridge.call('listPrinters', [
        if (includeDrivers) true,
      ]) as List;
      final names = <String>[];
      final epson = <String>{};
      if (includeDrivers) {
        for (final entry in result.cast<Map>()) {
          final name = entry['Name'] as String;
          final driver = entry['DriverName'] as String;
          names.add(name);
          if (isEpsonL8050Printer(
            name: name,
            driverName: driver,
            isWindows: Platform.isWindows,
          )) {
            epson.add(name);
          }
        }
      } else {
        names.addAll(result.cast<String>());
      }
      if (mounted) {
        setState(() {
          printers = names;
          epsonL8050Printers = epson;
        });
        if (refreshResolution && Platform.isMacOS && printer != null) {
          await readPhotoCapabilities(printer!);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => printerError = appErrorMessage(e));
      }
    } finally {
      if (mounted) setState(() => loadingPrinters = false);
    }
  }

  bool get showEpsonDriverGuidance =>
      Platform.isMacOS &&
      !loadingPrinters &&
      printerError == null &&
      epsonL8050Printers.isEmpty;

  Widget _epsonDriverGuidance() {
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      color: WorkstationStyle.warnSoft,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '未检测到 Epson L8050',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            const Text(
              '安装官方驱动后，工作台会搜索打印机并配置系统队列。',
              style: TextStyle(color: muted, height: 1.4),
            ),
            const SizedBox(height: 8),
            if (epsonSetupStatus case final status?)
              WorkstationSelectableText(status),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: configuringEpson ? null : configureEpson,
                  child: const Text('安装并配置 Epson L8050'),
                ),
                TextButton(
                  onPressed: configuringEpson
                      ? null
                      : () => configureEpson(useLocalPackage: true),
                  child: const Text('选择本地安装包'),
                ),
              ],
            ),
            TextButton.icon(
              onPressed: configuringEpson ? null : openEpsonDriverDownload,
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('打开 Epson L8050 官方驱动页'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _profileList() {
    final profiles = scenicProfiles;
    final activeId = activeScenicId;
    if (profiles.isEmpty) {
      return const Text('尚未开通景区', style: TextStyle(color: muted));
    }
    return Column(
      children: [
        for (final profile in profiles)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              title: Text(
                '${profile['scenicName'] ?? ''}'.trim().isEmpty
                    ? '未命名景区'
                    : '${profile['scenicName']}',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              subtitle: Text(
                profile['id'] == activeId ? '当前激活' : '点击可激活',
                style: TextStyle(
                  color: profile['id'] == activeId
                      ? WorkstationStyle.ok
                      : muted,
                ),
              ),
              leading: Icon(
                profile['id'] == activeId
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: profile['id'] == activeId
                    ? WorkstationStyle.accent
                    : muted,
              ),
              trailing: Wrap(
                spacing: 0,
                children: [
                  IconButton(
                    tooltip: profile['id'] == activeId ? '请先切换到其他景区再删除' : '删除',
                    onPressed:
                        widget.bridge.busy ||
                            profiles.length <= 1 ||
                            profile['id'] == activeId
                        ? null
                        : () async {
                            final yes = await showAppConfirm(
                              context,
                              destructive: true,
                              title: '删除景区档案',
                              message:
                                  '确定删除「${profile['scenicName'] ?? profile['id']}」？',
                              action: '删除',
                            );
                            if (yes) {
                              await widget.perform('deleteScenicProfile', [
                                {'id': profile['id']},
                              ]);
                            }
                          },
                    icon: const Icon(Icons.delete_outline, size: 18),
                  ),
                ],
              ),
              onTap: widget.bridge.busy || profile['id'] == activeId
                  ? null
                  : () => widget.perform('activateScenicProfile', [
                      {'id': profile['id']},
                    ]),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => addingPrinter
      ? ListenableBuilder(
          listenable: widget.bridge,
          builder: (context, _) =>
              _addPrinterDialog(widget._addPrinterOptions!),
        )
      : widget.showChecks
      ? _checks()
      : ListView(
          padding: EdgeInsets.all(widget.embedded ? 16 : 32),
          children: [
            Align(
              alignment: widget.embedded
                  ? Alignment.topCenter
                  : Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.bridge.config['legacyExternalCommands'] == true)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: widget.bridge.busy
                              ? null
                              : () => widget.perform('saveConfig', [
                                  {'useSystemPrinting': true},
                                ]),
                          child: const Text('将旧版自定义命令切换到系统打印'),
                        ),
                      ),
                    if (!widget.embedded) ...[
                      const Text(
                        '景区档案',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        widget.bridge.configured
                            ? '可申请多个景区，共用本机打印机。打印中或自动打印开启时不能切换。'
                            : '通过审批并激活后，可选择本机打印机。',
                        style: const TextStyle(color: muted),
                      ),
                      const SizedBox(height: 16),
                      if (widget.bridge.configured) _profileList(),
                      PrintEnrollmentPanel(
                        bridge: widget.bridge,
                        session: widget.session,
                      ),
                    ],
                    if (widget.bridge.configured) ...[
                      if (!widget.embedded) const SizedBox(height: 28),
                      Row(
                        children: [
                          const WorkGlyph(
                            WorkIcon.printer,
                            color: WorkstationStyle.accent,
                          ),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text(
                              '打印机',
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: loadingPrinters
                                ? null
                                : () => loadPrinters(refreshResolution: true),
                            icon: const WorkGlyph(WorkIcon.refresh),
                            label: Text(loadingPrinters ? '读取中…' : '刷新打印机'),
                          ),
                        ],
                      ),
                      const Text(
                        '启用自动派单的设备可并行打印，每份工单使用同一台 6 寸打印机。',
                        style: TextStyle(color: muted),
                      ),
                      if (showEpsonDriverGuidance) ...[
                        const SizedBox(height: 12),
                        _epsonDriverGuidance(),
                      ],
                      if (printerError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            printerError!,
                            style: const TextStyle(color: WorkstationStyle.bad),
                          ),
                        ),
                      if (!loadingPrinters &&
                          printers.isEmpty &&
                          printerError == null &&
                          !showEpsonDriverGuidance)
                        const Padding(
                          padding: EdgeInsets.only(top: 12),
                          child: Text('系统没有已安装打印机，请先安装驱动。'),
                        ),
                      if (widget.bridge.config['printerSelectionRequired'] ==
                          true)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            autoSaveSettings
                                ? '旧设置使用了多台打印机，请选择一台。'
                                : '旧设置使用了多台打印机，请选择一台并保存。',
                          ),
                        ),
                      if (widget.bridge.config['photoPrinters'] is List)
                        for (final device in managedPrinters)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Material(
                              color: printer == device['printer']
                                  ? WorkstationStyle.accentSoft
                                  : WorkstationStyle.card,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                                side: BorderSide(
                                  color: printer == device['printer']
                                      ? WorkstationStyle.accent
                                      : WorkstationStyle.line,
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: ListTile(
                                contentPadding: const EdgeInsets.fromLTRB(
                                  12,
                                  4,
                                  4,
                                  4,
                                ),
                                selectedColor: WorkstationStyle.brandText,
                                titleTextStyle: Theme.of(context)
                                    .textTheme
                                    .titleMedium
                                    ?.copyWith(
                                      color: WorkstationStyle.ink,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                    ),
                                subtitleTextStyle: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                      color: WorkstationStyle.muted,
                                      fontSize: 13,
                                      height: 1.5,
                                    ),
                                selected: printer == device['printer'],
                                title: Text('${device['printer']}'),
                                subtitle: Text(
                                  [
                                    if ('${device['location']}'.isNotEmpty)
                                      '${device['location']}',
                                    if (device['printer'] ==
                                        widget.bridge.config['printer'])
                                      '手动及试印默认',
                                    if ((widget.bridge.state['occupiedPrinters']
                                                as List? ??
                                            const [])
                                        .contains(device['printer']))
                                      '正在处理',
                                    if (widget
                                            .bridge
                                            .state['printerErrors']?[device['printer']]
                                        case final String error)
                                      error,
                                    device['autoPrint'] == true
                                        ? '参与自动派单'
                                        : '自动派单已停用',
                                  ].join(' · '),
                                ),
                                onTap: widget.bridge.busy
                                    ? null
                                    : () => setState(
                                        () => selectPrinter(
                                          device['printer'] as String,
                                        ),
                                      ),
                                trailing: Wrap(
                                  children: [
                                    if (Platform.isWindows)
                                      IconButton(
                                        tooltip: '打印机参数 · ${device['printer']}',
                                        icon: const WorkGlyph(WorkIcon.sliders),
                                        onPressed: widget.bridge.busy
                                            ? null
                                            : () {
                                                final name =
                                                    device['printer'] as String;
                                                setState(
                                                  () => selectPrinter(name),
                                                );
                                                openPhotoParameters(name);
                                              },
                                      ),
                                    IconButton(
                                      tooltip: '移出工作台 · ${device['printer']}',
                                      icon: const Icon(
                                        Icons.remove_circle_outline,
                                      ),
                                      onPressed: widget.bridge.busy
                                          ? null
                                          : () => removePrinter(
                                              device['printer'] as String,
                                            ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          style: TextButton.styleFrom(
                            backgroundColor: WorkstationStyle.accentSoft,
                            minimumSize: const Size(0, 40),
                          ),
                          onPressed: widget.bridge.busy || loadingPrinters
                              ? null
                              : _openAddPrinter,
                          icon: const WorkGlyph(WorkIcon.plus),
                          label: const Text('添加打印机'),
                        ),
                      ),
                      const SizedBox(height: 16),
                      const Divider(height: 1, color: WorkstationStyle.line),
                      const SizedBox(height: 16),
                      const Row(
                        spacing: 8,
                        children: [
                          WorkGlyph(
                            WorkIcon.sliders,
                            color: WorkstationStyle.accent,
                          ),
                          Text(
                            '打印参数',
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              color: WorkstationStyle.ink,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      _printerFields(
                        options: widget.bridge.config['photoPrinters'] is List
                            ? managedPrinters
                                  .map((entry) => entry['printer'] as String)
                                  .toList()
                            : {...printers, ?printer}.toList(),
                      ),
                      if (widget.bridge.config['photoPrinters'] is List &&
                          printer != null &&
                          printer != widget.bridge.config['printer'])
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton(
                            onPressed: widget.bridge.busy
                                ? null
                                : setDefaultPrinter,
                            child: const Text('设为手动及试印默认'),
                          ),
                        ),
                      const SizedBox(height: 8),
                      if (dpi != null)
                        const Text(
                          '默认 300 DPI。驱动决定实际输出分辨率。',
                          style: TextStyle(color: muted),
                        ),
                      const SizedBox(height: 12),
                      if (!autoSaveSettings)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: FilledButton(
                            onPressed: widget.bridge.busy || printer == null
                                ? null
                                : savePrintSettings,
                            child: const Text('保存打印设置'),
                          ),
                        ),
                      const SizedBox(height: 24),
                      WorkstationSelectableText(
                        '配置目录：${widget.bridge.config['configPath'] ?? ''}',
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        );

  Widget _addPrinterDialog(List<String> options) {
    return PopScope(
      canPop: !savingPrinter,
      child: WorkstationFormDialog(
        title: '添加打印机',
        canClose: !savingPrinter,
        content: options.isEmpty
            ? const Text('没有可添加的打印机。安装新打印机后，请返回打印设置刷新。')
            : _printerFields(options: options),
        actions: [
          OutlinedButton(
            onPressed: savingPrinter ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: savingPrinter || widget.bridge.busy || printer == null
                ? null
                : _addSelectedPrinter,
            child: Text(savingPrinter ? '正在添加…' : '添加此打印机'),
          ),
        ],
      ),
    );
  }

  Widget _printerFields({required List<String> options}) {
    final busy = widget.bridge.busy || savingPrinter;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PrinterDropdown(
          value: printer,
          options: options,
          enabled: !busy && !checkingPrinters,
          onChanged: choosePrinter,
          onOpenPreferences: busy || printer == null
              ? null
              : () => openPhotoParameters(printer!),
        ),
        if (Platform.isMacOS && printer != null) ...[
          _macResolutionReadout(),
          if (epsonPhotoPreset)
            const Text('照片参数：Epson 高光泽相纸预设')
          else if (macPhotoOptions?.isNotEmpty == true)
            const Text('照片参数：自定义'),
        ],
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey('print-inspect-printers'),
            onPressed: busy || checkingPrinters || printer == null
                ? null
                : inspectPrinter,
            icon: const Icon(Icons.monitor_heart_outlined, size: 18),
            label: Text(checkingPrinters ? '正在检查…' : '读取打印机状态'),
          ),
        ),
        if (printerStatus != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 16, top: 8),
            child: WorkstationSelectableText(
              printerStatus!,
              style: const TextStyle(color: muted),
            ),
          ),
        const SizedBox(height: 12),
        Form(
          key: printForm,
          child: Column(
            children: [
              if (autoSaveSettings && !addingPrinter)
                InkWell(
                  onTap: !busy && printer != null ? editPrinterLocation : null,
                  child: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: pickupLocation,
                    builder: (context, value, _) => InputDecorator(
                      decoration: InputDecoration(
                        labelText: '打印机位置备注',
                        enabled: !busy && printer != null,
                      ),
                      isEmpty: value.text.isEmpty,
                      child: Text(value.text),
                    ),
                  ),
                )
              else
                TextFormField(
                  controller: pickupLocation,
                  enabled: !busy && printer != null,
                  maxLength: 40,
                  decoration: const InputDecoration(labelText: '打印机位置备注'),
                  validator: (value) =>
                      (addingPrinter ||
                              (!autoSaveSettings &&
                                  widget.bridge.config['photoPrinters']
                                      is List)) &&
                          value?.trim().isNotEmpty != true
                      ? '请输入打印机位置备注'
                      : null,
                ),
              if (dpi != null)
                TextFormField(
                  key: const ValueKey('print-dpi-field'),
                  controller: dpi,
                  enabled: !busy,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '送打位图分辨率',
                    suffixText: 'DPI',
                  ),
                  validator: (value) {
                    final number = int.tryParse(value?.trim() ?? '', radix: 10);
                    if (number == null || number < 72 || number > 1200) {
                      return '请输入 72–1200 之间的整数';
                    }
                    return null;
                  },
                ),
            ],
          ),
        ),
        if (addingPrinter || widget.bridge.config['photoPrinters'] is List)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('参与自动派单'),
            value: dispatchEnabled,
            onChanged: busy || printer == null ? null : changeDispatch,
          ),
        if (addingPrinter && dpi != null)
          const Text('默认 300 DPI。驱动决定实际输出分辨率。', style: TextStyle(color: muted)),
      ],
    );
  }

  Widget _macResolutionReadout() {
    final defaultResolution = macPhotoCapabilities?['defaultResolution'];
    final supported =
        (macPhotoCapabilities?['resolutions'] as List?)?.whereType<String>() ??
        const <String>[];
    final status = switch ((readingDpi, dpiError, defaultResolution)) {
      (true, _, _) => '读取中…',
      (_, final String error, _) => '读取失败（$error）',
      (_, _, final String value) => _formatResolution(value),
      _ => 'CUPS 未报告',
    };
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: WorkstationSelectableText(
        [
          '队列默认分辨率：$status',
          if (!readingDpi && supported.isNotEmpty)
            '队列支持的分辨率：${supported.map(_formatResolution).join('、')}',
        ].join('\n'),
        style: const TextStyle(color: muted),
      ),
    );
  }

  Widget _checks() {
    final bridge = widget.bridge;
    final supported = bridge.config['printerStatusAvailable'] == true;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      '看看打印机是否就绪',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      !bridge.configured || printer == null
                          ? '请先开通景区打印权限并选择打印机。'
                          : !supported
                          ? '这台电脑暂时无法读取打印机状态，请在系统设置里检查。'
                          : '读取已保存的打印机状态。检查时不会出纸。',
                    ),
                    const SizedBox(height: 16),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton.icon(
                        onPressed:
                            bridge.configured &&
                                supported &&
                                printer != null &&
                                !bridge.busy &&
                                !checkingPrinters
                            ? inspectPrinter
                            : null,
                        icon: const Icon(Icons.monitor_heart_outlined),
                        label: Text(checkingPrinters ? '正在检查…' : '读取打印机状态'),
                      ),
                    ),
                    if (printerStatus case final status?) ...[
                      const SizedBox(height: 12),
                      WorkstationSelectableText(status),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _PrinterDropdown extends StatelessWidget {
  const _PrinterDropdown({
    required this.value,
    required this.options,
    required this.enabled,
    required this.onChanged,
    this.onOpenPreferences,
  });

  final String? value;
  final List<String> options;
  final bool enabled;
  final ValueChanged<String> onChanged;
  final VoidCallback? onOpenPreferences;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      Expanded(
        child: DropdownField<String>(
          label: '6 寸照片打印机',
          placeholder: '选择打印机',
          searchHint: '搜索打印机',
          options: options,
          labelFor: (name) => name,
          value: value,
          onChanged: enabled ? onChanged : null,
        ),
      ),
      const SizedBox(width: 4),
      IconButton(
        tooltip: Platform.isMacOS || Platform.isWindows
            ? '打印机参数'
            : '打开系统打印偏好设置',
        onPressed: onOpenPreferences,
        icon: const WorkGlyph(WorkIcon.sliders),
      ),
    ],
  );
}
