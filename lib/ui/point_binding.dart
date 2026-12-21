import 'package:material_ui/material_ui.dart';

import '../auto_upload/station_photo_batches.dart';
import '../printing/print_bridge.dart';
import 'app_dialogs.dart';
import 'design.dart';
import 'dropdown_field.dart';
import 'workstation_form_dialog.dart';

String _field(dynamic value) {
  if (value is String && value.trim().isNotEmpty) return value.trim();
  throw StateError('打印点信息不完整');
}

String _label(String id, String location) =>
    'D${id.padLeft(2, '0')} · $location';

Widget _line(List<Widget> children) => Wrap(
  spacing: 8,
  runSpacing: 4,
  crossAxisAlignment: WrapCrossAlignment.center,
  children: children,
);

Widget _refresh(VoidCallback reload) => IconButton(
  tooltip: '刷新绑定关系',
  onPressed: reload,
  constraints: const BoxConstraints.tightFor(width: 32, height: 32),
  padding: EdgeInsets.zero,
  icon: const WorkGlyph(
    WorkIcon.refresh,
    size: 16,
    color: WorkstationStyle.muted,
  ),
);

Widget _error(Object error, VoidCallback reload) => _line([
  Tooltip(
    message: appErrorMessage(error),
    child: const Text(
      '绑定信息加载失败',
      style: TextStyle(color: WorkstationStyle.bad),
    ),
  ),
  _refresh(reload),
]);

typedef _Binding = ({String id, bool writable, Map<String, String> points});

typedef StationEdit = ({
  String name,
  String pointId,
  String oldName,
  String oldPointId,
});

Future<StationEdit?> editStationDialog(
  BuildContext context,
  StationPhotoBatches api,
) async {
  final data = await api.printPoint();
  if (data['canWrite'] != true) throw StateError('请登录工作台后编辑机位');
  final oldName = _field(data['name']);
  final oldPointId = _field(data['printPointId']);
  final points = {
    for (final point in data['points'] as List)
      _field(point['id']): _field(point['location']),
  };
  var name = oldName;
  var pointId = oldPointId;
  if (!context.mounted) return null;
  return showDialog<StationEdit>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => WorkstationFormDialog(
        title: '编辑上传机位',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 16,
          children: [
            TextFormField(
              initialValue: oldName,
              autofocus: true,
              maxLength: 50,
              decoration: const InputDecoration(labelText: '机位名称'),
              onChanged: (value) => update(() => name = value.trim()),
            ),
            DropdownField<String>(
              label: '绑定打印点',
              placeholder: oldPointId == '0'
                  ? '未绑定'
                  : _label(oldPointId, '已停用'),
              searchHint: '搜索打印点',
              options: points.keys.toList(),
              labelFor: (id) => _label(id, points[id]!),
              value: points.containsKey(pointId) ? pointId : null,
              onChanged: (value) => update(() => pointId = value),
            ),
            const Text('修改对整个景区生效。切换打印点只影响后续新建的打印任务。'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed:
                name.isEmpty ||
                    name.length > 50 ||
                    (name == oldName && pointId == oldPointId)
                ? null
                : () => Navigator.pop(context, (
                    name: name,
                    pointId: pointId,
                    oldName: oldName,
                    oldPointId: oldPointId,
                  )),
            child: const Text('保存'),
          ),
        ],
      ),
    ),
  );
}

class UploadPoint extends StatefulWidget {
  const UploadPoint({super.key, required this.api, required this.name});
  final StationPhotoBatches api;
  final String name;
  @override
  State<UploadPoint> createState() => _UploadPointState();
}

class _UploadPointState extends State<UploadPoint> {
  late Future<_Binding> _binding = _load();
  Future<_Binding> _load({String? expected, String? target}) async {
    final data = await widget.api.printPoint(
      expected: expected,
      target: target,
    );
    final id = _field(data['printPointId']);
    if (target != null && id != target) throw StateError('切换结果不一致，请刷新核对');
    return (
      id: id,
      writable: data['canWrite'] as bool,
      points: {
        for (final point in data['points'] as List)
          _field(point['id']): _field(point['location']),
      },
    );
  }

  void _reload() => setState(() {
    _binding = _load();
  });

  Future<void> _choose(
    _Binding binding,
    String current,
    List<String> choices,
  ) async {
    String? choice;
    final target = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => WorkstationFormDialog(
          title: '切换打印点',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 14,
            children: [
              Text(
                widget.name.isEmpty
                    ? '机位 ${widget.api.profile.stationId}'
                    : widget.name,
                style: WorkText.card,
              ),
              Text('当前打印点　$current'),
              DropdownField<String>(
                label: '新打印点',
                placeholder: '请选择打印点',
                searchHint: '搜索打印点',
                options: choices,
                labelFor: (id) => _label(id, binding.points[id]!),
                value: choice,
                onChanged: (value) => update(() => choice = value),
              ),
              const Text('仅影响此机位后续新建的打印任务。已有任务保留原打印点。'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: choice == null
                  ? null
                  : () => Navigator.pop(context, choice),
              child: const Text('确认切换'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || target == null) return;
    final request = _load(expected: binding.id, target: target);
    setState(() {
      _binding = request;
    });
    try {
      await request;
    } catch (error) {
      if (mounted) {
        await showAppMessage(
          context,
          title: '切换未确认',
          message: '${appErrorMessage(error)}，请刷新核对绑定关系。',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<_Binding>(
    future: _binding,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Text('正在获取打印点…');
      }
      if (snapshot.hasError) return _error(snapshot.error!, _reload);
      final b = snapshot.requireData;
      final current = b.id == '0'
          ? '未绑定'
          : _label(b.id, b.points[b.id] ?? '已停用');
      final choices = b.points.keys.where((id) => id != b.id).toList();
      return _line([
        const WorkGlyph(
          WorkIcon.printer,
          size: 17,
          color: WorkstationStyle.muted,
        ),
        Text('绑定打印点　$current', style: WorkText.body),
        if (!b.writable)
          const Text('登录后可切换')
        else if (choices.isEmpty)
          const Text('暂无其他可选打印点')
        else
          TextButton(
            onPressed: () => _choose(b, current, choices),
            child: Text(b.id == '0' ? '绑定' : '切换'),
          ),
        _refresh(_reload),
      ]);
    },
  );
}

typedef PrintPointBinding = ({
  String id,
  String location,
  String title,
  List<({String code, String name})> stations,
});

Future<PrintPointBinding> loadPrintPoint(
  PrintBridge bridge,
  String profileId,
) async {
  final data = await bridge.call('getPointBinding', [profileId]);
  final id = _field(data['id']);
  final location = _field(data['location']);
  return (
    id: id,
    location: location,
    title: _label(id, location),
    stations: [
      for (final row in data['stations'] as List)
        (code: _field(row['code']), name: _field(row['name'])),
    ],
  );
}

/// 档案凭据决定本机打印点，切换查看其他队列时不跟随筛选变化。
class BoundStations extends StatefulWidget {
  const BoundStations({
    super.key,
    required this.bridge,
    required this.profileId,
    this.queue = false,
    this.compact = false,
    this.fallbackTitle,
  });
  final PrintBridge bridge;
  final String profileId;
  final bool queue;
  final bool compact;
  final String? fallbackTitle;
  @override
  State<BoundStations> createState() => _BoundStationsState();
}

class _BoundStationsState extends State<BoundStations> {
  late Future<PrintPointBinding> _point = _load();
  Future<PrintPointBinding> _load() =>
      loadPrintPoint(widget.bridge, widget.profileId);

  @override
  void didUpdateWidget(BoundStations oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profileId != widget.profileId ||
        oldWidget.bridge != widget.bridge) {
      _point = _load();
    }
  }

  void _reload() => setState(() {
    _point = _load();
  });
  Widget _identity(String title, Widget? bindings) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 4,
    children: [
      Text(title, style: WorkText.card),
      ?bindings,
    ],
  );

  Future<void> _refreshAndShowDetails() async {
    final request = _load();
    setState(() {
      _point = request;
    });
    try {
      final point = await request;
      if (mounted && _point == request) _details(point);
    } catch (_) {
      // 请求错误由同一 FutureBuilder 展示，用户可直接重试。
    }
  }

  void _details(PrintPointBinding point) {
    showDialog<void>(
      context: context,
      builder: (context) => WorkstationFormDialog(
        title: '绑定机位（${point.stations.length}）',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            Text(point.title, style: WorkText.card),
            if (point.stations.isEmpty) const Text('暂未绑定上传机位'),
            for (final station in point.stations)
              Text('${station.code}　${station.name}'),
            const Text(
              '临时指派和代打不会改变默认绑定。',
              style: TextStyle(color: WorkstationStyle.muted),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<PrintPointBinding>(
    key: ValueKey(widget.profileId),
    future: _point,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done &&
          !snapshot.hasData) {
        if (widget.compact) return const Text('加载中…');
        return _identity(widget.fallbackTitle ?? '正在获取绑定机位…', null);
      }
      if (snapshot.hasError) {
        if (widget.compact) {
          return TextButton(
            onPressed: _reload,
            child: const Text('绑定加载失败 · 重试'),
          );
        }
        if (widget.queue) return _error(snapshot.error!, _reload);
        return _identity(
          widget.fallbackTitle ?? '打印点信息不可用',
          _error(snapshot.error!, _reload),
        );
      }
      final point = snapshot.requireData;
      final stations = point.stations;
      final details = TextButton(
        onPressed: snapshot.connectionState == ConnectionState.done
            ? _refreshAndShowDetails
            : null,
        style: TextButton.styleFrom(
          foregroundColor: WorkstationStyle.brandText,
          padding: widget.queue
              ? const EdgeInsets.symmetric(horizontal: 8)
              : EdgeInsets.zero,
          minimumSize: const Size(0, 36),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4,
          children: [
            Text('绑定机位（${stations.length}）'),
            const WorkGlyph(WorkIcon.chevR, size: 14),
          ],
        ),
      );
      if (!widget.queue) return _identity(point.title, details);
      if (widget.compact) return details;
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: _line([
          const WorkGlyph(
            WorkIcon.printer,
            size: 20,
            color: WorkstationStyle.accent,
          ),
          Text('本机打印点　${point.title}', style: WorkText.card),
          const SizedBox(
            height: 16,
            child: VerticalDivider(width: 1, color: WorkstationStyle.line),
          ),
          details,
        ]),
      );
    },
  );
}
