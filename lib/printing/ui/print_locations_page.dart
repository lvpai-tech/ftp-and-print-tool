import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../../ui/point_binding.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_session.dart';
import '../print_bridge.dart';
import 'design.dart';
import 'print_assignment_panel.dart';

bool printLocationSwitchLocked(PrintBridge bridge) =>
    bridge.busy || bridge.state['autoPrint'] == true;

class PrintLocationsPage extends StatefulWidget {
  const PrintLocationsPage({
    super.key,
    required this.bridge,
    required this.settingsButton,
    required this.onOpen,
    required this.perform,
    this.visible = true,
    this.session,
  });

  final bool visible;
  final PrintBridge bridge;
  final Widget settingsButton;
  final ValueChanged<String> onOpen;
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
    final awaitingAssignment =
        profiles.isEmpty &&
        widget.session?.account != null &&
        widget.session?.scenic != null;
    final autoPrint = bridge.state['autoPrint'] == true;
    final lockMessage = bridge.printing
        ? '当前正在打印，完成后可切换打印点。'
        : autoPrint
        ? '请在当前打印点关闭自动打印后再切换。'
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
                            '打印点',
                            style: WorkText.page.copyWith(
                              color: WorkstationStyle.ink,
                            ),
                          ),
                          if (profiles.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              '本机已开通 ${profiles.length} 个打印点',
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
                PrintAssignmentPanel(
                  bridge: bridge,
                  session: widget.session,
                  showEmptyState: awaitingAssignment,
                  buildLocations: awaitingAssignment
                      ? null
                      : (locations) => Padding(
                          padding: const EdgeInsets.only(top: 16),
                          child: profiles.isEmpty
                              ? _emptyState()
                              : Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    if (locked)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: 12,
                                        ),
                                        child: Text(
                                          lockMessage,
                                          style: const TextStyle(
                                            color: WorkstationStyle.warn,
                                          ),
                                        ),
                                      ),
                                    _locations(
                                      profiles,
                                      locations,
                                      activeId,
                                      locked,
                                    ),
                                  ],
                                ),
                        ),
                ),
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
          '还没有打印点',
          style: WorkText.card.copyWith(color: WorkstationStyle.ink),
        ),
        const SizedBox(height: 8),
        Text(
          bridge.canSend ? '请选择已分配的打印点进行连接。' : '恢复打印服务后可连接打印点。',
          textAlign: TextAlign.center,
          style: const TextStyle(color: WorkstationStyle.muted),
        ),
      ],
    ),
  );

  Widget _locations(
    List<Json> profiles,
    Map<String, String> locations,
    Object? activeId,
    bool locked,
  ) => LayoutBuilder(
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
                Text('打印点名称'),
                Text('状态'),
                Align(alignment: Alignment.centerRight, child: Text('操作')),
              ],
            ),
          for (final profile in profiles)
            _locationCard(
              context,
              profile,
              wide: wide,
              location: locations[profile['id']],
              current: profile['id'] == activeId,
              locked: locked,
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
    Json profile, {
    required bool wide,
    required String? location,
    required bool current,
    required bool locked,
  }) {
    final id = profile['id'] as String;
    final name = '${profile['scenicName'] ?? ''}'.trim();
    final code = '${profile['scenicCode'] ?? ''}'.trim();
    final scenic = [
      name.isEmpty ? '景区名称未返回' : name,
      if (code.isNotEmpty) code,
    ].join(' · ');
    final title = location ?? scenic;
    final status = !bridge.canSend
        ? '可查看'
        : !current
        ? '已开通'
        : bridge.printing
        ? '打印中'
        : bridge.state['autoPrint'] == true
        ? '自动打印已开启'
        : '当前使用';

    final key = ValueKey('print-location-$id');
    final onTap = current || !locked ? () => widget.onOpen(id) : null;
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
        if (widget.visible)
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
