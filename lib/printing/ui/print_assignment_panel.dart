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
    this.showEmptyState = false,
  });
  final PrintBridge bridge;
  final WorkstationSession? session;
  final Widget Function(Map<String, String>)? buildLocations;
  final bool showEmptyState;
  @override
  State<PrintAssignmentPanel> createState() => _PanelState();
}

class _PanelState extends State<PrintAssignmentPanel> {
  bool busy = false;
  String? error;
  List<AssignedResource>? points;
  Map<String, String> locations = {};

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh([AssignedResource? selected]) async {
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
        await widget.bridge.call('installPrintAuthorization', [
          {'id': row['id'], 'token': row['deviceToken'], 'scenicId': site},
        ]);
      }
      final available = await account.assigned(site, 'PRINT');
      final saved = await PrintAssignment.records(
        available.map((r) => r.grant).toSet(),
      );
      if (!mounted || widget.session?.scenic?.id != site) return;
      points = available;
      locations = {
        for (final r in available)
          if (saved.containsKey(r.grant))
            saved[r.grant]!['id'] as String: r.name,
      };
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final available = points;
    if (widget.showEmptyState && error == null && available?.isEmpty == true) {
      return AssignmentEmptyState(
        printing: true,
        onRefresh: busy ? null : () => _refresh(),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton(
              onPressed: busy ? null : () => _refresh(),
              child: Text(busy ? '正在连接…' : '刷新分配'),
            ),
            if (error != null)
              Text(error!)
            else if (!busy && available?.isEmpty == true)
              const Text('暂无分配的打印点，请联系商户管理员'),
            for (final r in available ?? const <AssignedResource>[])
              OutlinedButton(
                onPressed:
                    busy ||
                        !widget.bridge.canSend ||
                        widget.bridge.busy ||
                        widget.bridge.state['autoPrint'] == true
                    ? null
                    : () => _refresh(r),
                child: Text('连接 ${r.title}'),
              ),
          ],
        ),
        if (widget.buildLocations != null) widget.buildLocations!(locations),
      ],
    );
  }
}
