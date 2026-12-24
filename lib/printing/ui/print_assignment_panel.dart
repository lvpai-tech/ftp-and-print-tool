import 'package:material_ui/material_ui.dart';

import '../../ui/assignment_empty_state.dart';
import '../../workstation_account.dart';
import '../../workstation_session.dart';
import '../print_assignment.dart';
import '../print_bridge.dart';

class PrintAssignmentPanel extends StatefulWidget {
  const PrintAssignmentPanel({
    super.key,
    required this.bridge,
    this.session,
    this.buildLocations,
    this.onOpen,
    this.visible = true,
  });
  final PrintBridge bridge;
  final bool visible;
  final WorkstationSession? session;
  final Widget Function(
    List<AssignedResource>,
    Map<String, String>,
    void Function(AssignedResource)?,
  )?
  buildLocations;
  final ValueChanged<String>? onOpen;
  @override
  State<PrintAssignmentPanel> createState() => _PanelState();
}

class _PanelState extends State<PrintAssignmentPanel> {
  bool busy = false;
  String? error;
  List<AssignedResource>? points;
  Map<String, String> devices = {};
  bool refreshPending = false;

  @override
  void initState() {
    super.initState();
    widget.session?.printAssignments.addListener(_changed);
    if (widget.visible) _refresh();
  }

  @override
  void didUpdateWidget(PrintAssignmentPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      oldWidget.session?.printAssignments.removeListener(_changed);
      widget.session?.printAssignments.addListener(_changed);
    }
    if (widget.visible && !oldWidget.visible) _refresh();
  }

  @override
  void dispose() {
    widget.session?.printAssignments.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!widget.visible) return;
    if (busy) {
      refreshPending = true;
    } else {
      _refresh(null, widget.session?.printAssignments.value);
    }
  }

  Future<void> _refresh([
    AssignedResource? selected,
    List<AssignedResource>? snapshot,
  ]) async {
    final account = widget.session?.account;
    final site = widget.session?.scenic?.id;
    if (busy || account == null || site == null) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (selected != null) {
        final row = await PrintAssignment.connect(account, selected);
        if (!mounted || widget.session?.scenic?.id != site) return;
        await widget.bridge.run('installPrintAuthorization', [
          {'id': row['id'], 'token': row['deviceToken'], 'scenicId': site},
        ]);
        if (!mounted || widget.session?.scenic?.id != site) return;
        final id = row['id'] as String;
        if (widget.bridge.config['activeScenicProfileId'] != id) {
          throw StateError('取片点未启用，请重试');
        }
        devices[selected.grant] = id;
        widget.onOpen?.call(id);
        return;
      }
      final available = snapshot ?? await account.assigned(site, 'PRINT');
      final saved = await PrintAssignment.records(
        available.map((r) => r.grant).toSet(),
      );
      if (!mounted || widget.session?.scenic?.id != site) return;
      points = available;
      devices = saved.map((grant, row) => MapEntry(grant, row['id'] as String));
    } catch (e) {
      if (selected == null) points = null;
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
      if (mounted && refreshPending) {
        refreshPending = false;
        _changed();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final available = points;
    if (available != null && available.isEmpty) {
      return AssignmentEmptyState(
        printing: true,
        onRefresh: busy ? null : _refresh,
      );
    }
    final bridge = widget.bridge;
    final profiles = (bridge.config['scenicProfiles'] as List? ?? [])
        .whereType<Json>()
        .map((p) => p['id'])
        .toSet();
    final installed = Map.of(devices)
      ..removeWhere((_, id) => !profiles.contains(id));
    final canInstall =
        !busy &&
        bridge.canSend &&
        !bridge.busy &&
        bridge.state['autoPrint'] != true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (available != null) Text('已分配 ${available.length} 个取片点'),
            OutlinedButton(
              onPressed: busy ? null : _refresh,
              child: Text(busy ? '处理中…' : '刷新取片点'),
            ),
          ],
        ),
        if (error != null) Text(error!),
        if (available != null && widget.buildLocations != null)
          IgnorePointer(
            ignoring: busy,
            child: widget.buildLocations!(
              available,
              installed,
              canInstall ? _refresh : null,
            ),
          )
        else
          for (final point in available ?? const <AssignedResource>[])
            if (!installed.containsKey(point.grant))
              ListTile(
                title: Text(point.title),
                onTap: canInstall ? () => _refresh(point) : null,
                enabled: canInstall,
              ),
      ],
    );
  }
}
