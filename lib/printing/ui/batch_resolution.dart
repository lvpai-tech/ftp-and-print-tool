part of 'photo_batch_page.dart';

bool _tourist(Json p) => _isVisitorPhoto(p) && !_isDetectedCardPhoto(p);

class _ResolutionDialog extends StatefulWidget {
  const _ResolutionDialog({
    required this.photos,
    required this.initialCut,
    required this.tail,
    required this.thumbnail,
    required this.preview,
    required this.time,
    required this.seconds,
    required this.threshold,
    required this.save,
  });
  final List<Json> photos;
  final Json? initialCut;
  final String? tail;
  final Widget Function(Json) thumbnail;
  final Future<void> Function(Json) preview;
  final String Function(Json) time;
  final int Function(Json, Json) seconds;
  final int? threshold;
  final Future<void> Function(Set<Json>, List<String?>) save;
  @override
  State<_ResolutionDialog> createState() => _ResolutionDialogState();
}

class _ResolutionDialogState extends State<_ResolutionDialog> {
  final cuts = <int>{};
  final drafts = <int, TextEditingController>{};
  final focus = <int, FocusNode>{};
  bool times = false, help = false, saving = false;
  String? error;

  @override
  void initState() {
    super.initState();
    final cut = widget.photos.indexWhere((p) => p == widget.initialCut);
    if (cut > 0) cuts.add(cut);
    drafts[widget.photos.length] = TextEditingController(text: widget.tail);
  }

  @override
  void dispose() {
    for (final c in drafts.values) {
      c.dispose();
    }
    for (final f in focus.values) {
      f.dispose();
    }
    super.dispose();
  }

  Future<void> submit(List<String?> codes) async {
    final used = <String>{};
    for (final (i, code) in codes.indexed) {
      if (code == null) continue;
      if (!RegExp(r'^(?:[0-9]{6}|[A-Z0-9]{12})$').hasMatch(code) ||
          !used.add(code)) {
        setState(() => error = '第 ${i + 1} 组取片码格式不正确或与其他组重复');
        return;
      }
    }
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await widget.save({for (final i in cuts) widget.photos[i]}, codes);
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          error = appErrorMessage(e);
          saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.photos;
    final ends = [...cuts, rows.length]..sort();
    for (final end in ends) {
      drafts.putIfAbsent(end, () => TextEditingController());
      focus.putIfAbsent(end, () => FocusNode());
    }
    final codes = ends.map((end) {
      final text = drafts[end]!.text.trim().toUpperCase();
      return text.isEmpty ? null : text;
    }).toList();
    final pending = codes.where((c) => c == null).length;
    Widget group(int index) {
      final start = index == 0 ? 0 : ends[index - 1], end = ends[index];
      final field = SizedBox(
        width: 202,
        child: TextField(
          key: ValueKey('batch-code-$end'),
          controller: drafts[end],
          focusNode: focus[end],
          decoration: InputDecoration(
            labelText: '第 ${index + 1} 组 · ${end - start} 张',
            hintText: '6 位尾号或 12 位取片码',
            suffixText: widget.tail != null && codes[index] == widget.tail
                ? '原卡'
                : null,
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              tooltip: '清空取片码',
              icon: const Icon(Icons.clear),
              onPressed: () => setState(drafts[end]!.clear),
            ),
          ),
          onChanged: (_) => setState(() => error = null),
          onSubmitted: (_) {
            if (index + 1 < ends.length) focus[ends[index + 1]]!.requestFocus();
          },
        ),
      );
      final images = Wrap(
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (var i = start; i < end; i++) ...[
            if (i > start) cutButton(i),
            InkWell(
              onTap: () => widget.preview(rows[i]),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 86,
                    height: 96,
                    child: widget.thumbnail(rows[i]),
                  ),
                  if (times)
                    Text(
                      '${i + 1} · ${widget.time(rows[i])}',
                      style: WorkText.caption,
                    ),
                ],
              ),
            ),
          ],
        ],
      );
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: WorkstationStyle.subtle,
          borderRadius: BorderRadius.circular(10),
        ),
        child: LayoutBuilder(
          builder: (context, size) => size.maxWidth < 680
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 16,
                  children: [images, field],
                )
              : Row(
                  spacing: 16,
                  children: [
                    Expanded(child: images),
                    field,
                  ],
                ),
        ),
      );
    }

    return PopScope(
      canPop: !saving,
      child: WorkstationFormDialog(
        width: 1080,
        title: '按游客分组，填写取片码',
        canClose: !saving,
        content: AbsorbPointer(
          absorbing: saving,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              Wrap(
                children: [
                  TextButton(
                    onPressed: () => setState(() => times = !times),
                    child: Text(times ? '隐藏时间' : '显示时间'),
                  ),
                  TextButton(
                    onPressed: () => setState(() => help = !help),
                    child: const Text('操作说明'),
                  ),
                  if (cuts.isNotEmpty)
                    TextButton(
                      onPressed: () => setState(cuts.clear),
                      child: const Text('重置分组'),
                    ),
                ],
              ),
              if (help) const Text('点击剪刀切分，点击照片放大。每组可扫码或输入取片码，按回车切换到下一组。'),
              for (var i = 0; i < ends.length; i++) ...[
                if (i > 0)
                  TextButton(
                    onPressed: () => setState(() => cuts.remove(ends[i - 1])),
                    child: const Text('合并这两组'),
                  ),
                group(i),
              ],
              if (error != null)
                Text(
                  error!,
                  style: const TextStyle(color: WorkstationStyle.bad),
                ),
            ],
          ),
        ),
        actions: [
          if (pending > 0) Text('$pending 组未填码，将解除原卡关联并转入未归集'),
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: saving ? null : () => submit(codes),
            child: Text(
              saving
                  ? '保存中…'
                  : pending == codes.length
                  ? '保存为待归集'
                  : '确认归集',
            ),
          ),
        ],
      ),
    );
  }

  Widget cutButton(int i) {
    final seconds = widget.seconds(widget.photos[i - 1], widget.photos[i]);
    final abnormal = widget.threshold != null && seconds > widget.threshold!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: '在第 $i 张后切分',
          onPressed: () => setState(() => cuts.add(i)),
          icon: Icon(
            Icons.content_cut,
            color: abnormal ? WorkstationStyle.accent : WorkstationStyle.muted,
          ),
        ),
        if (times) Text('$seconds 秒', style: WorkText.caption),
      ],
    );
  }
}
