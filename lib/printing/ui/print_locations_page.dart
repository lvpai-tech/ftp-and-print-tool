import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../../ui/workstation_selectable_text.dart';
import '../../workstation_session.dart';
import '../print_bridge.dart';
import 'design.dart';
import 'print_enrollment_panel.dart';

bool printLocationSwitchLocked(PrintBridge bridge) =>
    bridge.busy || bridge.state['autoPrint'] == true;

class PrintLocationsPage extends StatelessWidget {
  const PrintLocationsPage({
    super.key,
    required this.bridge,
    required this.settingsButton,
    required this.onOpen,
    required this.perform,
    this.session,
  });

  final PrintBridge bridge;
  final Widget settingsButton;
  final ValueChanged<String> onOpen;
  final Perform perform;
  final WorkstationSession? session;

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
                          const Text(
                            '打印点',
                            style: TextStyle(
                              color: WorkstationStyle.ink,
                              fontSize: 28,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '本机已开通 ${profiles.length} 个打印点',
                            style: const TextStyle(
                              fontSize: 15,
                              color: WorkstationStyle.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    settingsButton,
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
                PrintEnrollmentPanel(
                  bridge: bridge,
                  session: session,
                  buildLocations: (locations) => Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: profiles.isEmpty
                        ? _emptyState()
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (locked)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: Text(
                                    lockMessage,
                                    style: const TextStyle(
                                      color: WorkstationStyle.warn,
                                    ),
                                  ),
                                ),
                              _locations(profiles, locations, activeId, locked),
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
        const Text(
          '还没有打印点',
          style: TextStyle(
            color: WorkstationStyle.ink,
            fontSize: 18,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          bridge.canSend ? '申请打印权限。运营审批后，在申请记录中刷新以开通。' : '恢复打印服务后可申请或开通打印权限。',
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
              canRemove: bridge.canSend && profiles.length > 1 && !locked,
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
  static const _columns = [55, 28, 17];
  Widget _locationCard(
    BuildContext context,
    Json profile, {
    required bool wide,
    required String? location,
    required bool current,
    required bool canRemove,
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
    final onTap = current || !locked ? () => onOpen(id) : null;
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
        Text(
          title,
          style: TextStyle(
            color: WorkstationStyle.ink,
            fontSize: wide ? 18 : 16,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (location != null)
          Text(
            scenic,
            style: const TextStyle(color: WorkstationStyle.muted, fontSize: 14),
          ),
      ],
    );
    final active = current && bridge.canSend;
    final badge = StatusTag(
      label: status,
      color: active ? WorkstationStyle.ok : WorkstationStyle.muted,
      soft: active ? WorkstationStyle.okSoft : WorkstationStyle.bg,
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        if (!current)
          PopupMenuButton<String>(
            tooltip: '打印点操作',
            icon: const WorkGlyph(WorkIcon.moreH),
            enabled: canRemove,
            onSelected: (_) => _remove(context, id, title),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'remove', child: Text('从本机移除')),
            ],
          ),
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
            child: Align(alignment: Alignment.centerLeft, child: badge),
          ),
          onTap: onTap,
          trailing: actions,
        ),
      ),
    );
  }

  Future<void> _remove(BuildContext context, String id, String title) async {
    final agreed = await showAppConfirm(
      context,
      destructive: true,
      title: '从本机移除打印点？',
      message: '将从本机列表移除「$title」。景区的工单和打印记录会保留。',
      action: '移除',
    );
    if (!agreed || !context.mounted) return;
    await perform('deleteScenicProfile', [
      {'id': id},
    ]);
  }
}
