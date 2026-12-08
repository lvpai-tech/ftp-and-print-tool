import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/dropdown_field.dart';
import '../../workstation_session.dart';
import '../print_bridge.dart';
import 'design.dart';
import 'print_enrollment_panel.dart';

class SettingsPanel extends StatefulWidget {
  const SettingsPanel({
    super.key,
    required this.bridge,
    required this.perform,
    this.embedded = false,
    this.showChecks = false,
    this.session,
  });
  final PrintBridge bridge;
  final Perform perform;
  final bool embedded, showChecks;
  final WorkstationSession? session;
  @override
  State<SettingsPanel> createState() => _SettingsPanelState();
}

class _SettingsPanelState extends State<SettingsPanel> {
  final printForm = GlobalKey<FormState>();
  TextEditingController? dpi;
  late final TextEditingController pickupLocation;
  late bool highPrintQuality;
  bool addingPrinter = false;
  bool dispatchEnabled = true;
  List<String> printers = [];
  Set<String> epsonL8050Printers = {};
  String? printer;
  String? printerError;
  bool loadingPrinters = false;
  bool checkingPrinters = false;
  String? printerStatus;
  Future<(int, int)>? photoResolution;

  void refreshPhotoResolution() {
    final name = printer;
    photoResolution =
        !Platform.isWindows ||
            name == null ||
            widget.showChecks ||
            !widget.bridge.configured
        ? null
        : readPhotoResolution(name, highPrintQuality);
  }

  Future<(int, int)> readPhotoResolution(String name, bool high) async {
    final result = await widget.bridge.call('photoPrinterResolution', [
      name,
      high,
    ]);
    final x = result['dpiX'];
    final y = result['dpiY'];
    if (x is! int || y is! int || x <= 0 || y <= 0) {
      throw StateError('Windows 未返回有效的照片打印分辨率');
    }
    return (x, y);
  }

  Future<void> openEpsonDriverDownload() async {
    try {
      final opened = await launchUrl(
        Uri.https(
          'www.epson.com.hk',
          '/Support/Printers/Inkjet-Printer/EcoTank-Series/L8050/s/SPT_C11CK37506',
        ),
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

  Future<void> inspectPrinter() async {
    final name = printer;
    if (name == null) return;
    setState(() {
      checkingPrinters = true;
      printerStatus = null;
      refreshPhotoResolution();
    });
    try {
      final result = await widget.bridge.call('printerStatus', [name]);
      final status = result['printerStatus'];
      final jobs = result['jobs'];
      if (status is! String || status.trim().isEmpty || jobs is! List) {
        throw StateError('无法读取「$name」的状态，请检查连接。');
      }
      if (mounted) {
        final capabilities = result['capabilities'];
        var details = '$name：${_printerState(status)}（${jobs.length} 项任务）';
        if (capabilities is Map) {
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
        });
      }
    } catch (e) {
      if (mounted) {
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
              'Unknown': '状态未知',
            }[flag] ??
            flag;
      })
      .join('、');

  @override
  void initState() {
    super.initState();
    final savedPrinter = widget.bridge.config['printer'] as String?;
    printer = savedPrinter?.isNotEmpty == true ? savedPrinter : null;
    if (!Platform.isWindows) {
      dpi = TextEditingController(
        text: '${widget.bridge.config['printDpi'] ?? 300}',
      );
    }
    pickupLocation = TextEditingController();
    highPrintQuality = widget.bridge.config['highPrintQuality'] == true;
    if (printer case final name?) selectPrinter(name);
    loadPrinters();
  }

  @override
  void dispose() {
    dpi?.dispose();
    pickupLocation.dispose();
    super.dispose();
  }

  Future<void> savePrintSettings() async {
    final name = printer;
    if (name == null) return;
    if (!printForm.currentState!.validate()) return;
    final resolution = dpi == null
        ? null
        : int.parse(dpi!.text.trim(), radix: 10);
    final manageDevices =
        addingPrinter ||
        widget.bridge.config['photoPrinters'] is List ||
        pickupLocation.text.trim().isNotEmpty;
    final devices = [...managedPrinters];
    if (manageDevices) {
      final index = devices.indexWhere((entry) => entry['printer'] == name);
      final savedResolution = index < 0 ? null : devices[index]['printDpi'];
      final device = {
        'printer': name,
        'location': pickupLocation.text.trim(),
        'printDpi': ?(resolution ?? savedResolution),
        'highPrintQuality': highPrintQuality,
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
        {'photoPrinters': devices}
      else
        {
          'printer': name,
          'printDpi': ?resolution,
          if (Platform.isWindows) 'highPrintQuality': highPrintQuality,
        },
    ]);
    if (saved && mounted) {
      setState(() => addingPrinter = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('打印设置已保存')));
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
          'printDpi': config['printDpi'] ?? 300,
          'highPrintQuality': config['highPrintQuality'] == true,
          'autoPrint': true,
        },
    ];
  }

  void selectPrinter(String value) {
    printer = value;
    printerStatus = null;
    final device = managedPrinters
        .where((entry) => entry['printer'] == value)
        .firstOrNull;
    if (device != null) {
      dpi?.text = '${device['printDpi']}';
      pickupLocation.text = '${device['location']}';
      dispatchEnabled = device['autoPrint'] == true;
      highPrintQuality = device['highPrintQuality'] == true;
    } else if (addingPrinter ||
        widget.bridge.config['printer'] == null ||
        widget.bridge.config['printer'] == '') {
      highPrintQuality = epsonL8050Printers.contains(value);
    }
    refreshPhotoResolution();
  }

  Future<void> openPrinterPreferences(String name) async {
    try {
      await widget.bridge.openPrinterPreferences(name);
      if (mounted && printer == name) setState(refreshPhotoResolution);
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
      addingPrinter = false;
      printer = null;
      printerStatus = null;
      photoResolution = null;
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

  Future<void> loadPrinters() async {
    setState(() {
      loadingPrinters = true;
      printerError = null;
    });
    try {
      final result = await widget.bridge.call('listPrinters', [
        if (Platform.isWindows) true,
      ]) as List;
      final names = <String>[];
      final epson = <String>{};
      if (Platform.isWindows) {
        for (final entry in result.cast<Map>()) {
          final name = entry['Name'] as String;
          names.add(name);
          if ((entry['DriverName'] as String).toLowerCase() ==
              'epson l8050 series') {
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
      }
    } catch (e) {
      if (mounted) {
        setState(() => printerError = appErrorMessage(e));
      }
    } finally {
      if (mounted) setState(() => loadingPrinters = false);
    }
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
                      ? const Color(0xff389e0d)
                      : muted,
                ),
              ),
              leading: Icon(
                profile['id'] == activeId
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: profile['id'] == activeId
                    ? const Color(0xff1677ff)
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
  Widget build(BuildContext context) => widget.showChecks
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
                    if (Platform.isMacOS)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: openEpsonDriverDownload,
                          icon: const Icon(Icons.open_in_new, size: 18),
                          label: const Text('下载 Epson L8050 官方驱动'),
                        ),
                      ),
                    if (widget.bridge.configured) ...[
                      if (!widget.embedded) const SizedBox(height: 28),
                      Row(
                        children: [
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
                            onPressed: loadingPrinters ? null : loadPrinters,
                            icon: const Icon(Icons.refresh, size: 18),
                            label: Text(loadingPrinters ? '读取中…' : '刷新打印机'),
                          ),
                        ],
                      ),
                      const Text(
                        '启用自动派单的设备可并行打印，每份工单使用同一台 6 寸打印机。',
                        style: TextStyle(color: muted),
                      ),
                      if (printerError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            printerError!,
                            style: const TextStyle(color: Colors.red),
                          ),
                        ),
                      if (!loadingPrinters &&
                          printers.isEmpty &&
                          printerError == null)
                        const Padding(
                          padding: EdgeInsets.only(top: 12),
                          child: Text('系统没有已安装打印机，请先安装驱动。'),
                        ),
                      if (widget.bridge.config['printerSelectionRequired'] ==
                          true)
                        const Padding(
                          padding: EdgeInsets.only(top: 12),
                          child: Text('旧设置使用了多台打印机，请选择一台并保存。'),
                        ),
                      if (widget.bridge.config['photoPrinters'] is List)
                        for (final device in managedPrinters)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            selected:
                                !addingPrinter && printer == device['printer'],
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
                                : () => setState(() {
                                    addingPrinter = false;
                                    selectPrinter(device['printer'] as String);
                                  }),
                            trailing: Wrap(
                              children: [
                                if (Platform.isWindows)
                                  IconButton(
                                    tooltip: '系统打印首选项 · ${device['printer']}',
                                    icon: const Icon(Icons.settings_outlined),
                                    onPressed: () => openPrinterPreferences(
                                      device['printer'] as String,
                                    ),
                                  ),
                                IconButton(
                                  tooltip: '移出工作台 · ${device['printer']}',
                                  icon: const Icon(Icons.remove_circle_outline),
                                  onPressed: widget.bridge.busy
                                      ? null
                                      : () => removePrinter(
                                          device['printer'] as String,
                                        ),
                                ),
                              ],
                            ),
                          ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: widget.bridge.busy || loadingPrinters
                              ? null
                              : () => setState(() {
                                  addingPrinter = true;
                                  printer = null;
                                  printerStatus = null;
                                  pickupLocation.clear();
                                  dpi?.text = '300';
                                  photoResolution = null;
                                  dispatchEnabled = true;
                                }),
                          icon: const Icon(Icons.add),
                          label: const Text('添加打印机'),
                        ),
                      ),
                      const SizedBox(height: 16),
                      _PrinterDropdown(
                        value: printer,
                        options: addingPrinter
                            ? printers
                                  .where(
                                    (name) => !managedPrinters.any(
                                      (entry) => entry['printer'] == name,
                                    ),
                                  )
                                  .toList()
                            : widget.bridge.config['photoPrinters'] is List
                            ? managedPrinters
                                  .map((entry) => entry['printer'] as String)
                                  .toList()
                            : {...printers, ?printer}.toList(),
                        enabled: !widget.bridge.busy && !checkingPrinters,
                        onChanged: (value) =>
                            setState(() => selectPrinter(value)),
                        onOpenPreferences: widget.bridge.busy || printer == null
                            ? null
                            : () => openPrinterPreferences(printer!),
                      ),
                      const SizedBox(height: 24),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          key: const ValueKey('print-inspect-printers'),
                          onPressed:
                              widget.bridge.busy ||
                                  checkingPrinters ||
                                  printer == null
                              ? null
                              : inspectPrinter,
                          icon: const Icon(
                            Icons.monitor_heart_outlined,
                            size: 18,
                          ),
                          label: Text(checkingPrinters ? '正在检查…' : '读取打印机状态'),
                        ),
                      ),
                      if (printerStatus != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 16, top: 8),
                          child: SelectableText(
                            printerStatus!,
                            style: const TextStyle(color: muted),
                          ),
                        ),
                      const SizedBox(height: 12),
                      Form(
                        key: printForm,
                        child: Column(
                          children: [
                            TextFormField(
                              controller: pickupLocation,
                              enabled: !widget.bridge.busy && printer != null,
                              maxLength: 40,
                              decoration: const InputDecoration(
                                labelText: '取片位置',
                              ),
                              validator: (value) =>
                                  (addingPrinter ||
                                          widget.bridge.config['photoPrinters']
                                              is List) &&
                                      value?.trim().isNotEmpty != true
                                  ? '请输入取片位置'
                                  : null,
                            ),
                            if (!Platform.isWindows)
                              TextFormField(
                                key: const ValueKey('print-dpi-field'),
                                controller: dpi,
                                enabled: !widget.bridge.busy,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: '送打位图分辨率',
                                  suffixText: 'DPI',
                                ),
                                validator: (value) {
                                  final number = int.tryParse(
                                    value?.trim() ?? '',
                                    radix: 10,
                                  );
                                  if (number == null ||
                                      number < 72 ||
                                      number > 1200) {
                                    return '请输入 72–1200 之间的整数';
                                  }
                                  return null;
                                },
                              ),
                          ],
                        ),
                      ),
                      if (addingPrinter ||
                          widget.bridge.config['photoPrinters'] is List)
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('参与自动派单'),
                          value: dispatchEnabled,
                          onChanged: widget.bridge.busy || printer == null
                              ? null
                              : (value) =>
                                    setState(() => dispatchEnabled = value),
                        ),
                      if (!addingPrinter &&
                          widget.bridge.config['photoPrinters'] is List &&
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
                      if (!Platform.isWindows)
                        const Text(
                          '默认 300 DPI。驱动决定实际输出分辨率。',
                          style: TextStyle(color: muted),
                        ),
                      if (Platform.isWindows) ...[
                        if (photoResolution != null)
                          FutureBuilder<(int, int)>(
                            future: photoResolution,
                            builder: (context, snapshot) {
                              final status = switch (snapshot) {
                                AsyncSnapshot(
                                  connectionState: ConnectionState.waiting,
                                ) =>
                                  '读取中…',
                                AsyncSnapshot(data: (final x, final y)) =>
                                  '$x × $y DPI',
                                _ => '读取失败，请读取打印机状态后重试',
                              };
                              return Text(
                                '当前驱动分辨率（6 寸照片）：$status',
                                style: const TextStyle(color: muted),
                              );
                            },
                          ),
                        SwitchListTile(
                          key: const ValueKey('print-high-quality'),
                          contentPadding: EdgeInsets.zero,
                          title: const Text('高画质'),
                          subtitle: const Text(
                            '送打时请求驱动的高画质档。相纸类型和双向打印在打印机旁的系统打印偏好中设置。',
                          ),
                          value: highPrintQuality,
                          onChanged: widget.bridge.busy || printer == null
                              ? null
                              : (value) => setState(() {
                                  highPrintQuality = value;
                                  refreshPhotoResolution();
                                }),
                        ),
                      ],
                      const SizedBox(height: 12),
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
                      SelectableText(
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
                      SelectableText(status),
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
        tooltip: '打开系统打印偏好设置',
        onPressed: onOpenPreferences,
        icon: const Icon(Icons.settings_outlined, size: 18),
      ),
    ],
  );
}
