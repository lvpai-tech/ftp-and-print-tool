import 'package:material_ui/material_ui.dart';

import '../ui/workstation_form_dialog.dart';
import 'portrait.dart';

class CutDialog extends StatefulWidget {
  const CutDialog({super.key, required this.count, required this.jobId});
  final int count;
  final String jobId;
  @override
  State<CutDialog> createState() => _CutDialogState();
}

class _CutDialogState extends State<CutDialog> {
  int depth = stickerKissCut.depth,
      force = stickerKissCut.force,
      speed = stickerKissCut.speed,
      passes = stickerKissCut.passes;
  BladeSettings get settings =>
      (depth: depth, force: force, speed: speed, passes: passes);
  bool loaded = false;

  void adjust(ValueChanged<int> change, int value) => setState(() {
    change(value);
    loaded = false;
  });

  Widget step(String name, int value, int max, ValueChanged<int> change) => Row(
    children: [
      Expanded(child: Text(name)),
      IconButton(
        tooltip: '减小$name',
        onPressed: value > 1 ? () => adjust(change, value - 1) : null,
        icon: const Icon(Icons.remove),
      ),
      SizedBox(width: 36, child: Text('$value', textAlign: TextAlign.center)),
      IconButton(
        tooltip: '增大$name',
        onPressed: value < max ? () => adjust(change, value + 1) : null,
        icon: const Icon(Icons.add),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => WorkstationFormDialog(
    title: 'Portrait 4 · 切割 ${widget.count} 枚',
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        Text(
          '请使用打印任务 ${widget.jobId} 的 A4 原尺寸样张，黑色方块朝左上，贴齐 8 × 12 英寸切割垫左上角并装载。',
        ),
        const Text('确认后将调刀、走纸并扫描定位标记，切割本页全部贴纸。'),
        if (settings == stickerKissCut)
          const Text('普通不干胶 · 半切（保留底纸）')
        else
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Text('自定义参数'),
              TextButton(
                onPressed: () => setState(() {
                  depth = stickerKissCut.depth;
                  force = stickerKissCut.force;
                  speed = stickerKissCut.speed;
                  passes = stickerKissCut.passes;
                  loaded = false;
                }),
                child: const Text('恢复普通不干胶半切'),
              ),
            ],
          ),
        const Text('请先用同材质废料试切一枚，确认贴纸能揭下、底纸完整后再整页切割。'),
        step('刀深', depth, 10, (n) => depth = n),
        step('刀压', force, 33, (n) => force = n),
        step('速度', speed, 10, (n) => speed = n),
        step('遍数', passes, 3, (n) => passes = n),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: loaded,
          onChanged: (v) => setState(() => loaded = v!),
          title: Text(
            '确认自动刀 $depth 档、刀压 $force、速度 $speed、$passes 遍，已装垫且手已离开机器',
          ),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: loaded
            ? () => Navigator.pop<BladeSettings>(context, settings)
            : null,
        child: const Text('确认开始切割'),
      ),
    ],
  );
}
