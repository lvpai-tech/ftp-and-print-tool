import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../../ui/point_binding.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_session.dart';
import '../print_bridge.dart';
import 'design.dart';
import 'print_assignment_panel.dart';

typedef _Location = ({
  String? id,
  String key,
  String title,
  VoidCallback? open,
});

bool printLocationSwitchLocked(PrintBridge bridge) =>
    bridge.busy || bridge.state['autoPrint'] == true;

class PrintLocationsPage extends StatefulWidget {
  const PrintLocationsPage({
    super.key,
    required this.bridge,
    required this.settingsButton,
    required this.onOpen,
    this.onInstalled,
    required this.perform,
    this.visible = true,
    this.session,
  });

  final bool visible;
  final PrintBridge bridge;
  final Widget settingsButton;
  final ValueChanged<String> onOpen;
  final ValueChanged<String>? onInstalled;
  final Perform perform;
  final WorkstationSession? session;

  @override
  State<PrintLocationsPage> createState() => _PrintLocationsPageState();
}

class _PrintLocationsPageState extends State<PrintLocationsPage> {
  PrintBridge get bridge => widget.bridge;

  @override
  Widget build(BuildContext context) {
    final config = bridge.config;
    final activeId = config['activeScenicProfileId'];
    final saved = (config['scenicProfiles'] as List? ?? const [])
        .whereType<Json>()
        .where((profile) => profile['id'] is String);
    final profiles = [
      ...saved.where((profile) => profile['id'] == activeId),
      ...saved.where((profile) => profile['id'] != activeId),
    ];
    final locked = printLocationSwitchLocked(bridge);
    final assigned =
        widget.session?.account != null && widget.session?.scenic != null;
    final autoPrint = bridge.state['autoPrint'] == true;
    final lockMessage = bridge.printing
        ? '当前正在打印，完成后可切换取片点。'
        : autoPrint
        ? '请在当前取片点关闭自动打印后再切换。'
        : '正在处理打印操作，请稍候。';

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1120),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '取片点',
                            style: WorkText.page.copyWith(
                              color: WorkstationStyle.ink,
                            ),
                          ),
                          if (!assigned && profiles.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              '本机已开通 ${profiles.length} 个取片点',
                              style: WorkText.body.copyWith(
                                color: WorkstationStyle.muted,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    widget.settingsButton,
                  ],
                ),
                const SizedBox(height: 16),
                if (bridge.error case final error? when bridge.canSend) ...[
                  WorkstationSelectableText(
                    appErrorMessage(error),
                    style: const TextStyle(color: WorkstationStyle.bad),
                  ),
                  const SizedBox(height: 12),
                ],
                if (locked)
                  Text(
                    lockMessage,
                    style: const TextStyle(color: WorkstationStyle.warn),
                  ),
                if (assigned)
                  PrintAssignmentPanel(
                    key: ValueKey(widget.session!.scenic!.id),
                    bridge: bridge,
                    session: widget.session,
                    visible: widget.visible,
                    onOpen: widget.onInstalled ?? widget.onOpen,
                    buildLocations: (points, installed, install) {
                      final rows = <_Location>[];
                      for (final point in points) {
                        final id = installed[point.grant];
                        final row = (
                          id: id,
                          key: id ?? 'grant-${point.grant}',
                          title: point.title,
                          open: id != null
                              ? _openProfile(id, activeId, locked)
                              : install == null
                              ? null
                              : () => install(point),
                        );
                        if (id != null && id == activeId) {
                          rows.insert(0, row);
                        } else {
                          rows.add(row);
                        }
                      }
                      return Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: _locations(rows, activeId),
                      );
                    },
                  )
                else if (profiles.isEmpty)
                  _emptyState()
                else
                  _locations([
                    for (final profile in profiles)
                      (
                        id: profile['id'] as String,
                        key: profile['id'] as String,
                        title: _localTitle(profile),
                        open: _openProfile(
                          profile['id'] as String,
                          activeId,
                          locked,
                        ),
                      ),
                  ], activeId),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _emptyState() => Container(
    decoration: WorkstationStyle.surface(),
    padding: const EdgeInsets.all(28),
    child: Column(
      children: [
        const WorkGlyph(
          WorkIcon.printer,
          size: 48,
          color: WorkstationStyle.muted,
        ),
        const SizedBox(height: 12),
        Text(
          '还没有取片点',
          style: WorkText.card.copyWith(color: WorkstationStyle.ink),
        ),
        const SizedBox(height: 8),
        Text(
          bridge.canSend ? '请联系商户管理员分配取片点。' : '请先恢复打印服务。',
          textAlign: TextAlign.center,
          style: const TextStyle(color: WorkstationStyle.muted),
        ),
      ],
    ),
  );

  String _localTitle(Json profile) {
    final name = '${profile['scenicName'] ?? ''}'.trim();
    final code = '${profile['scenicCode'] ?? ''}'.trim();
    return [
      name.isEmpty ? '景区名称未返回' : name,
      if (code.isNotEmpty) code,
    ].join(' · ');
  }

  VoidCallback? _openProfile(String id, Object? activeId, bool locked) =>
      id == activeId || !locked ? () => widget.onOpen(id) : null;

  Widget _locations(List<_Location> rows, Object? activeId) => LayoutBuilder(
    builder: (context, bounds) {
      final wide =
          bounds.maxWidth >= 680 &&
          MediaQuery.textScalerOf(context).scale(14) <= 17;
      final list = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (wide)
            const WorkTableRow(
              header: true,
              flex: _columns,
              cells: [
                Text('取片点名称'),
                Text('状态'),
                Align(alignment: Alignment.centerRight, child: Text('操作')),
              ],
            ),
          for (final row in rows)
            _locationCard(
              context,
              row.id,
              row.title,
              wide: wide,
              current: row.id != null && row.id == activeId,
              locationKey: row.key,
              onTap: row.open,
            ),
        ],
      );
      if (!wide) return list;
      return Material(
        color: WorkstationStyle.card,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(WorkstationStyle.radius),
          side: const BorderSide(color: WorkstationStyle.line),
        ),
        child: list,
      );
    },
  );
  static const _columns = [49, 22, 29];
  Widget _locationCard(
    BuildContext context,
    String? id,
    String title, {
    required bool wide,
    required bool current,
    required String locationKey,
    required VoidCallback? onTap,
  }) {
    final status = id == null
        ? bridge.canSend
              ? '已分配'
              : '服务不可用'
        : !bridge.canSend
        ? '可查看'
        : !current
        ? '已开通'
        : bridge.printing
        ? '打印中'
        : bridge.state['autoPrint'] == true
        ? '自动打印已开启'
        : '当前使用';

    final key = ValueKey('print-location-$locationKey');
    final leading = Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: current ? WorkstationStyle.accentSoft : WorkstationStyle.bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: WorkGlyph(
        WorkIcon.printer,
        size: 24,
        color: current ? WorkstationStyle.accent : WorkstationStyle.muted,
      ),
    );
    final identity = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        if (widget.visible && id != null)
          BoundStations(
            key: ValueKey(id),
            bridge: bridge,
            profileId: id,
            fallbackTitle: title,
          )
        else
          Text(title, style: WorkText.card),
      ],
    );
    final active = current && bridge.canSend;
    final badge = StatusTag(
      label: status,
      color: active ? WorkstationStyle.ok : WorkstationStyle.muted,
      soft: active ? WorkstationStyle.okSoft : WorkstationStyle.bg,
    );
    final actions = Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (wide)
          if (onTap == null)
            const Icon(
              Icons.lock_outline,
              size: 20,
              color: WorkstationStyle.muted,
            )
          else
            const WorkGlyph(WorkIcon.chevR, color: WorkstationStyle.muted),
      ],
    );
    if (wide) {
      return InkWell(
        key: key,
        onTap: onTap,
        hoverColor: WorkstationStyle.accentSoft,
        child: WorkTableRow(
          flex: _columns,
          cells: [
            Row(
              spacing: 12,
              children: [
                leading,
                Expanded(child: identity),
              ],
            ),
            Align(alignment: Alignment.centerLeft, child: badge),
            actions,
          ],
        ),
      );
    }
    return Padding(
      key: key,
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: WorkstationStyle.card,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: WorkstationStyle.line),
        ),
        child: ListTile(
          contentPadding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
          leading: leading,
          title: identity,
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                badge,
                Align(alignment: Alignment.centerRight, child: actions),
              ],
            ),
          ),
          onTap: onTap,
          trailing: onTap == null
              ? null
              : const WorkGlyph(WorkIcon.chevR, color: WorkstationStyle.muted),
        ),
      ),
    );
  }
}
