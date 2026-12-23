import 'package:material_ui/material_ui.dart';

import '../../ui/app_dialogs.dart';
import '../../ui/design.dart';
import '../print_bridge.dart';

const _statuses = {'WAITING_AI': '制作中', 'READY': '已完成', 'FAILED': '制作失败'};

Future<List<Json>> _readSets(Future<dynamic> Function() load) async {
  final result = await load();
  if (result is! Json || result['sets'] is! List) {
    throw StateError('成片套餐响应不完整');
  }
  final sets = (result['sets'] as List).cast<Json>();
  for (final set in sets) {
    if (set['id'] is! String ||
        !_statuses.containsKey(set['status']) ||
        set['works'] is! List) {
      throw StateError('成片套餐信息不完整');
    }
    for (final work in (set['works'] as List).cast<Json>()) {
      for (final key in ['thumbnailUrl', 'previewUrl']) {
        if (work[key] is! String || (work[key] as String).isEmpty) {
          throw StateError('成片预览地址缺失');
        }
      }
    }
  }
  return sets;
}

/// 打印和上传共用只读抽屉，按卡展开工单和已发布成片。
Future<void> showBatchCreativeDrawer(
  BuildContext context,
  String label,
  Future<dynamic> Function() load,
) {
  var future = _readSets(load);
  Json? selected;
  int? index;
  return showDialog<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        void retry() => update(() {
          selected = null;
          index = null;
          future = _readSets(load);
        });
        Widget photo(Json work, {bool large = false}) => Image.network(
          work[large ? 'previewUrl' : 'thumbnailUrl'] as String,
          fit: large ? BoxFit.contain : BoxFit.cover,
          errorBuilder: (_, _, _) =>
              TextButton(onPressed: retry, child: const Text('重新加载')),
        );
        String title(Json set) =>
            set['themeName'] as String? ?? '工单 ${set['id']}';
        String progress(Json set) {
          final expected = set['expectedCount'];
          final count = (set['works'] as List).length;
          return '${_statuses[set['status']]} · $count${expected == null ? '' : '/$expected'} 张';
        }

        Widget packages(List<Json> sets) {
          if (sets.isEmpty) return const Center(child: Text('暂无 AI 成片'));
          return ListView(
            children: [
              Text('成片套餐 · ${sets.length} 套', style: WorkText.card),
              const SizedBox(height: 12),
              for (final set in sets)
                Card(
                  child: InkWell(
                    onTap: (set['works'] as List).isEmpty
                        ? null
                        : () => update(() => selected = set),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        children: [
                          if ((set['works'] as List).isNotEmpty) ...[
                            SizedBox(
                              width: 84,
                              height: 104,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: photo(set['works'].first as Json),
                              ),
                            ),
                            const SizedBox(width: 12),
                          ],
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(title(set), style: WorkText.card),
                                Text('工单 ${set['id']}'),
                                const SizedBox(height: 8),
                                Text(progress(set)),
                              ],
                            ),
                          ),
                          if ((set['works'] as List).isNotEmpty)
                            const Icon(Icons.chevron_right),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          );
        }

        Widget details(Json set) {
          final works = (set['works'] as List).cast<Json>();
          final i = index;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => update(() {
                      if (i == null) selected = null;
                      index = null;
                    }),
                    child: Text(i == null ? '‹ 全部套餐' : '‹ 返回套餐'),
                  ),
                  Text(title(set), style: WorkText.card),
                ],
              ),
              Text(progress(set)),
              const SizedBox(height: 12),
              if (i == null)
                Expanded(
                  child: GridView.count(
                    crossAxisCount: 3,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                    childAspectRatio: .8,
                    children: [
                      for (var n = 0; n < works.length; n++)
                        InkWell(
                          onTap: () => update(() => index = n),
                          child: photo(works[n]),
                        ),
                    ],
                  ),
                )
              else ...[
                Expanded(child: photo(works[i], large: true)),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      tooltip: '上一张',
                      icon: const Icon(Icons.chevron_left),
                      onPressed: i > 0
                          ? () => update(() => index = i - 1)
                          : null,
                    ),
                    Text('${i + 1} / ${works.length}'),
                    IconButton(
                      tooltip: '下一张',
                      icon: const Icon(Icons.chevron_right),
                      onPressed: i + 1 < works.length
                          ? () => update(() => index = i + 1)
                          : null,
                    ),
                  ],
                ),
              ],
            ],
          );
        }

        return Align(
          alignment: Alignment.centerRight,
          child: Material(
            child: SizedBox(
              width: 540,
              height: double.infinity,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text('AI 成片  ·  $label', style: WorkText.card),
                        ),
                        IconButton(
                          tooltip: '关闭',
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                    const Divider(),
                    Expanded(
                      child: FutureBuilder<List<Json>>(
                        future: future,
                        builder: (context, snapshot) {
                          if (snapshot.connectionState !=
                              ConnectionState.done) {
                            return const Center(
                              child: CircularProgressIndicator(),
                            );
                          }
                          if (snapshot.hasError) {
                            return Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    'AI 成片查询失败：${appErrorMessage(snapshot.error!)}',
                                  ),
                                  TextButton(
                                    onPressed: retry,
                                    child: const Text('重试'),
                                  ),
                                ],
                              ),
                            );
                          }
                          return selected == null
                              ? packages(snapshot.requireData)
                              : details(selected!);
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}
