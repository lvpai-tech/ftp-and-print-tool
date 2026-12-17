import 'dart:async';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import '../auto_upload/workstation_enrollment.dart';
import '../profile_store.dart';
import '../workstation_session.dart';
import 'design.dart';
import 'dropdown_field.dart';
import 'enrollment_location_fields.dart';
import 'workstation_form_dialog.dart';

class WorkstationEnrollmentPanel extends StatefulWidget {
  const WorkstationEnrollmentPanel({
    super.key,
    required this.api,
    required this.store,
    required this.onBound,
    required this.onManual,
    this.session,
  });

  final Uri api;
  final WorkstationSession? session;
  final ProfileStore store;
  final Future<void> Function() onBound;
  final Future<void> Function() onManual;

  @override
  WorkstationEnrollmentPanelState createState() =>
      WorkstationEnrollmentPanelState();
}

class WorkstationEnrollmentPanelState extends State<WorkstationEnrollmentPanel>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  final _client = http.Client();
  late final _enrollment = WorkstationEnrollment(
    widget.api,
    widget.store,
    _client,
    session: widget.session,
  );
  final _applications = <String, _Application>{};
  final _history = ValueNotifier<List<MapEntry<String, _Application>>>(
    const [],
  );
  late final Future<void> _initialLoad;
  String? _error;
  bool _applying = false;
  bool _historyOpen = false;

  void _updateApplications(VoidCallback update) => setState(() {
    update();
    _history.value = _applications.entries.toList()
      ..sort((a, b) => b.value.sortTime.compareTo(a.value.sortTime));
  });

  @override
  void initState() {
    super.initState();
    _initialLoad = _load();
  }

  Future<void> _load() async {
    try {
      final applications = await widget.store.loadEnrollments(widget.api);
      if (!mounted) return;
      _updateApplications(() {
        _error = null;
        for (final local in applications) {
          if (!_enrollment.canRead(local)) continue;
          final draft = local['draft'] as Map<String, dynamic>;
          final id = draft['requestId'] as String;
          _applications.putIfAbsent(
            id,
            () =>
                _Application(
                    draft['scenicName'] as String,
                    draft['location'] as String,
                    createdAt: DateTime.tryParse(
                      local['createdAt'] as String? ?? '',
                    ),
                  )
                  ..result =
                      _enrollment.savedResult(local, id) ??
                      (local['submitted'] == true
                          ? EnrollmentStatus(
                              id,
                              local['pending'] == null ? 'PENDING' : 'APPROVED',
                            )
                          : null),
          );
        }
      });
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取本机的申请记录');
    }
  }

  Future<bool> refreshApplications() async {
    await _initialLoad;
    if (!mounted) return false;
    if (_error != null) await _load();
    if (!mounted) return false;
    final pending = _applications.entries
        .where((entry) => entry.value.result?.terminal != true)
        .toList();
    await Future.wait(pending.map((entry) => _refresh(entry.key, entry.value)));
    return _error == null &&
        pending.every((entry) => entry.value.error == null);
  }

  Future<void> _refresh(String id, _Application app) =>
      app.refreshing ??= _refreshApplication(id, app);

  Future<void> _refreshApplication(String id, _Application app) async {
    _updateApplications(() => app.busy = true);
    try {
      final status = await _enrollment.refresh(
        id,
        onApproved: (status) {
          if (mounted) _updateApplications(() => app.result = status);
        },
      );
      if (!mounted) return;
      app.error = null;
      if (status == null) {
        _applications.remove(id);
      } else if (status.status == 'BOUND') {
        await widget.onBound();
      }
      app.result = status;
    } catch (error) {
      if (!mounted) return;
      app.error = error is EnrollmentError ? error.message : '连接或保存机位申请失败，请重试';
    } finally {
      app.refreshing = null;
      if (mounted) _updateApplications(() => app.busy = false);
    }
  }

  Future<void> _apply() async {
    final current = widget.session?.scenic;
    final draft =
        await showDialog<({EnrollmentScenic scenic, String location})>(
          context: context,
          builder: (_) => _EnrollmentDialog(
            loadScenics: _enrollment.loadScenics,
            current: current == null
                ? null
                : EnrollmentScenic(current.id, current.name),
          ),
        );
    if (draft == null || !mounted || _applying) return;
    setState(() => _applying = true);
    try {
      final id = await _enrollment.begin(
        draft.scenic.name,
        draft.location,
        scenicId: draft.scenic.id,
      );
      if (!mounted) return;
      final app = _Application(
        draft.scenic.name,
        draft.location,
        createdAt: DateTime.now(),
      );
      _updateApplications(() => _applications[id] = app);
      unawaited(_refresh(id, app));
      unawaited(_openHistory());
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is EnrollmentError
              ? error.message
              : '无法保存新申请，请检查系统安全存储权限';
        });
      }
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  Future<void> _dismiss(String id, _Application app) async {
    _updateApplications(() => app.busy = true);
    try {
      await widget.store.saveEnrollment(widget.api, id, null);
      if (mounted) _updateApplications(() => _applications.remove(id));
    } catch (_) {
      if (mounted) {
        _updateApplications(() {
          app.busy = false;
          app.error = '无法移除本机申请记录';
        });
      }
    }
  }

  @override
  void dispose() {
    _client.close();
    _history.dispose();
    super.dispose();
  }

  Future<void> _openHistory() async {
    if (_historyOpen) return;
    _historyOpen = true;
    try {
      await showDialog<void>(
        context: context,
        builder: (context) => ValueListenableBuilder(
          valueListenable: _history,
          builder: (context, applications, _) => WorkstationFormDialog(
            title: '机位申请记录',
            titleLeading: const WorkGlyph(
              WorkIcon.history,
              color: WorkstationStyle.accent,
            ),
            width: 820,
            content: applications.isEmpty
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 20),
                    child: Center(child: Text('暂无机位申请记录')),
                  )
                : LayoutBuilder(
                    builder: (context, bounds) {
                      final wide =
                          bounds.maxWidth >= 700 &&
                          MediaQuery.textScalerOf(context).scale(14) <= 16;
                      final rows = Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: wide ? 0 : 12,
                        children: [
                          if (wide)
                            const WorkTableRow(
                              header: true,
                              flex: _columns,
                              cells: [
                                Text('申请信息'),
                                Text('绑定状态'),
                                Text('机位编码'),
                                Text('操作'),
                              ],
                            ),
                          for (final entry in applications)
                            _row(entry.key, entry.value, wide),
                        ],
                      );
                      if (!wide) return rows;
                      return Material(
                        color: Colors.white,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          side: const BorderSide(color: WorkstationStyle.line),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: rows,
                      );
                    },
                  ),
            actions: [
              if (applications.isNotEmpty)
                OutlinedButton.icon(
                  onPressed:
                      applications.any(
                        (entry) =>
                            !entry.value.busy &&
                            entry.value.result?.terminal != true,
                      )
                      ? refreshApplications
                      : null,
                  icon: const WorkGlyph(WorkIcon.refresh),
                  label: const Text('刷新全部申请'),
                ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('关闭'),
              ),
            ],
          ),
        ),
      );
    } finally {
      _historyOpen = false;
    }
  }

  static const _columns = [30, 17, 14, 39];
  Widget _row(String id, _Application app, bool wide) {
    final status = app.result;
    final label = switch (status?.status) {
      'PENDING' => '待审核',
      'APPROVED' => '审核通过，等待绑定',
      'BOUND' => '已绑定',
      'REJECTED' => '已驳回',
      'CANCELLED' => '已取消',
      'EXPIRED' => '已过期',
      _ => app.busy ? '正在提交' : '待提交',
    };

    final actions = Wrap(
      spacing: 8,
      children: [
        TextButton.icon(
          icon: const WorkGlyph(WorkIcon.copy, size: 16),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: id));
            if (mounted) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('已复制申请编号')));
            }
          },
          label: const Text('复制申请编号'),
        ),
        if (status?.terminal == true)
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: WorkstationStyle.muted,
            ),
            onPressed: app.busy ? null : () => _dismiss(id, app),
            child: const Text('移除记录'),
          )
        else
          TextButton(
            onPressed: app.busy ? null : () => _refresh(id, app),
            child: const Text('刷新申请状态'),
          ),
      ],
    );
    final info = Text(
      [app.scenic, app.location].join(' · '),
      style: const TextStyle(fontWeight: FontWeight.w700),
    );
    final bound = status?.status == 'BOUND';
    final rejected = status?.status == 'REJECTED';
    final badge = StatusTag(
      label: label,
      color: bound
          ? WorkstationStyle.ok
          : rejected
          ? WorkstationStyle.bad
          : WorkstationStyle.muted,
      soft: bound
          ? WorkstationStyle.okSoft
          : rejected
          ? WorkstationStyle.badSoft
          : WorkstationStyle.bg,
    );
    final code = status?.binding?['stationCode'];
    final notes = <Widget>[
      if (status?.reason case final String reason) Text(reason),
      if (app.error case final String error)
        Text(error, style: const TextStyle(color: WorkstationStyle.bad)),
    ];
    if (wide) {
      return WorkTableRow(
        key: ValueKey(id),
        flex: _columns,
        cells: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4,
            children: [
              Text(
                app.scenic,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (app.location.isNotEmpty)
                Text(
                  app.location,
                  style: const TextStyle(
                    fontSize: 14,
                    color: WorkstationStyle.muted,
                  ),
                ),
              ...notes,
            ],
          ),
          Align(alignment: Alignment.centerLeft, child: badge),
          Text(
            code is String ? code : '—',
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
          actions,
        ],
      );
    }
    return Container(
      key: ValueKey(id),
      decoration: WorkstationStyle.surface(),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6,
        children: [
          info,
          badge,
          if (code is String) Text('机位编码 $code'),
          ...notes,
          actions,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _applying ? null : _apply,
              icon: const WorkGlyph(WorkIcon.plus),
              label: Text(_applying ? '正在提交…' : '申请机位'),
            ),
            OutlinedButton(
              onPressed: widget.onManual,
              child: const Text('手动绑定机位'),
            ),
            TextButton.icon(
              onPressed: _openHistory,
              icon: const WorkGlyph(WorkIcon.history),
              label: Text('申请记录（${_applications.length}）'),
            ),
          ],
        ),
        if (_error case final String error)
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(error),
              TextButton(onPressed: _load, child: const Text('重试')),
            ],
          ),
      ],
    );
  }
}

class _Application {
  _Application(this.scenic, this.location, {this.createdAt});

  final String scenic, location;
  final DateTime? createdAt;
  int get sortTime => createdAt?.millisecondsSinceEpoch ?? 0;
  EnrollmentStatus? result;
  String? error;
  bool busy = false;
  Future<void>? refreshing;
}

class _EnrollmentDialog extends StatefulWidget {
  const _EnrollmentDialog({required this.loadScenics, required this.current});

  final Future<List<EnrollmentScenic>> Function() loadScenics;
  final EnrollmentScenic? current;

  @override
  State<_EnrollmentDialog> createState() => _EnrollmentDialogState();
}

class _EnrollmentDialogState extends State<_EnrollmentDialog> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _location = TextEditingController();
  late Future<List<EnrollmentScenic>> _scenics;
  EnrollmentScenic? _scenic;

  @override
  void initState() {
    super.initState();
    _scenics = widget.loadScenics();
  }

  @override
  void dispose() {
    _name.dispose();
    _location.dispose();
    super.dispose();
  }

  Widget _scenicField(
    AsyncSnapshot<List<EnrollmentScenic>> snapshot,
    EnrollmentScenic? selected,
  ) {
    if (snapshot.connectionState != ConnectionState.done) {
      return const Text('正在加载景区…');
    }
    final scenics = snapshot.data;
    if (scenics == null || scenics.isEmpty) {
      return Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(scenics == null ? '景区列表加载失败' : '暂无可申请的景区'),
          TextButton(
            onPressed: () {
              final retry = widget.loadScenics();
              setState(() {
                _scenics = retry;
              });
            },
            child: const Text('重试'),
          ),
        ],
      );
    }
    if (scenics.length == 1) {
      return InputDecorator(
        decoration: const InputDecoration(labelText: '申请景区'),
        child: Text(scenics.single.name),
      );
    }
    return DropdownField<EnrollmentScenic>(
      label: '申请景区',
      placeholder: '请选择景区',
      searchHint: '搜索景区名称',
      options: scenics,
      labelFor: (scenic) => scenic.id == widget.current?.id
          ? '${scenic.name}（当前工作景区）'
          : scenic.name,
      value: selected,
      onChanged: (scenic) => setState(() => _scenic = scenic),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _scenics,
    builder: (context, snapshot) => _buildDialog(context, snapshot),
  );

  Widget _buildDialog(
    BuildContext context,
    AsyncSnapshot<List<EnrollmentScenic>> snapshot,
  ) {
    final options = snapshot.connectionState == ConnectionState.done
        ? snapshot.data ?? const <EnrollmentScenic>[]
        : const <EnrollmentScenic>[];
    final current = widget.current;
    final scenic = options.length == 1
        ? options.single
        : _scenic ??
              options.where((option) => option.id == current?.id).firstOrNull;
    final locationFields = EnrollmentLocationFields(
      name: _name,
      location: _location,
      locationHint: '例如东门观景台',
    );
    return WorkstationFormDialog(
      title: '申请机位',
      titleLeading: const WorkGlyph(
        WorkIcon.camera,
        color: WorkstationStyle.accent,
      ),
      content: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            _scenicField(snapshot, scenic),
            locationFields,
            if (current != null && scenic != null && scenic.id != current.id)
              Text(
                '机位将归属「${scenic.name}」，当前工作景区仍是「${current.name}」。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: scenic == null
              ? null
              : () {
                  if (_form.currentState!.validate()) {
                    Navigator.of(context).pop((
                      scenic: scenic,
                      location: locationFields.description,
                    ));
                  }
                },
          child: const Text('提交申请'),
        ),
      ],
    );
  }
}
