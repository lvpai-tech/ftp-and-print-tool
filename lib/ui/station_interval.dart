import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../auto_upload/station_photo_batches.dart';
import '../workstation_time.dart';
import 'app_dialogs.dart';
import 'design.dart';
import 'workstation_form_dialog.dart';

const _maxSeconds = 65535; // 与机位和照片的 SMALLINT UNSIGNED 字段一致。

typedef _Limit = ({String day, int seconds, bool canWrite});

_Limit _read(Map<String, dynamic> data) {
  final day = data['day'];
  final seconds = data['seconds'];
  final canWrite = data['canWrite'];
  if (day is! String ||
      DateTime.tryParse(day) == null ||
      seconds is! int ||
      seconds < 1 ||
      seconds > _maxSeconds ||
      canWrite is! bool) {
    throw StateError('机位间隔响应无效，请刷新');
  }
  return (day: day, seconds: seconds, canWrite: canWrite);
}

class StationInterval extends StatefulWidget {
  const StationInterval({super.key, required this.api, required this.name});
  final StationPhotoBatches api;
  final String name;

  @override
  State<StationInterval> createState() => _StationIntervalState();
}

class _StationIntervalState extends State<StationInterval> {
  late Future<_Limit> _limit = widget.api.interval().then(_read);
  Timer? _midnight;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  void _schedule() {
    final now = shanghaiWallClock(DateTime.now());
    final tomorrow = DateTime.utc(now.year, now.month, now.day + 1);
    _midnight = Timer(
      tomorrow.difference(now) + const Duration(seconds: 1),
      () {
        _reload();
        _schedule();
      },
    );
  }

  void _reload() => setState(() {
    _limit = widget.api.interval().then(_read);
  });

  @override
  void dispose() {
    _midnight?.cancel();
    super.dispose();
  }

  Future<void> _edit(_Limit current) async {
    final result = await showDialog<_Limit>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _IntervalDialog(api: widget.api, name: widget.name, initial: current),
    );
    if (!mounted) return;
    if (result == null) {
      _reload();
    } else {
      setState(() {
        _limit = Future.value(result);
      });
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<_Limit>(
    future: _limit,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Tooltip(
          message: appErrorMessage(snapshot.error!),
          child: OutlinedButton(
            onPressed: _reload,
            child: const Text('间隔读取失败，重试'),
          ),
        );
      }
      final value = snapshot.data;
      if (value == null) return const Text('正在读取间隔…');
      final text =
          '异常间隔  ${value.seconds} 秒${value.seconds == 30 ? '' : ' · 今日'}';
      if (!value.canWrite) return Text(text);
      return OutlinedButton(
        onPressed: () => _edit(value),
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 40),
          foregroundColor: WorkstationStyle.brandText,
          backgroundColor: WorkstationStyle.accentSoft,
          shape: WorkstationStyle.controlShape,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [Text(text), const Icon(Icons.edit_outlined, size: 18)],
        ),
      );
    },
  );
}

class _IntervalDialog extends StatefulWidget {
  const _IntervalDialog({
    required this.initial,
    required this.api,
    required this.name,
  });
  final _Limit initial;
  final StationPhotoBatches api;
  final String name;

  @override
  State<_IntervalDialog> createState() => _IntervalDialogState();
}

class _IntervalDialogState extends State<_IntervalDialog> {
  late final _custom =
      TextEditingController(text: widget.initial.seconds.toString())
        ..selection = TextSelection(
          baseOffset: 0,
          extentOffset: widget.initial.seconds.toString().length,
        );
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _custom.dispose();
    super.dispose();
  }

  Future<void> _save(int seconds) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final result = _read(
        await widget.api.interval({
          'day': widget.initial.day,
          'seconds': seconds,
        }),
      );
      if (result.seconds != seconds || result.day != widget.initial.day) {
        throw StateError('保存结果与请求不一致，请刷新');
      }
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = appErrorMessage(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final seconds = RegExp(r'^[0-9]+$').hasMatch(_custom.text)
        ? int.tryParse(_custom.text)
        : null;
    final valid = seconds != null && seconds >= 1 && seconds <= _maxSeconds;
    return PopScope(
      canPop: !_saving,
      child: WorkstationFormDialog(
        title: '修改异常间隔',
        canClose: !_saving,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14,
          children: [
            Text(
              widget.name,
              style: WorkText.body.copyWith(color: WorkstationStyle.muted),
            ),
            Row(
              children: [
                const Expanded(child: Text('相邻照片的收图间隔')),
                TextButton(
                  onPressed: _saving
                      ? null
                      : () => setState(() {
                          _custom.text = '30';
                          _error = null;
                        }),
                  child: const Text('恢复默认 30 秒'),
                ),
              ],
            ),
            TextField(
              controller: _custom,
              autofocus: true,
              enabled: !_saving,
              keyboardType: TextInputType.number,
              onSubmitted: (_) {
                if (valid && !_saving && seconds != widget.initial.seconds) {
                  _save(seconds);
                }
              },
              onChanged: (_) => setState(() {
                _error = null;
              }),
              decoration: InputDecoration(
                hintText: '正整数',
                suffixText: '秒',
                border: const OutlineInputBorder(),
                errorText: valid ? null : '请输入 1 至 $_maxSeconds 的整数',
              ),
            ),
            if (valid) Text('超过 $seconds 秒，整批标记为可疑归集。'),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: WorkstationStyle.subtle,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text('仅对本机位的新批次生效。\n北京时间次日 00:00 自动恢复为 30 秒。'),
            ),
            if (_error != null)
              Text(
                _error!,
                style: const TextStyle(color: WorkstationStyle.bad),
              ),
          ],
        ),
        actions: [
          OutlinedButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _saving || !valid || seconds == widget.initial.seconds
                ? null
                : () => _save(seconds),
            child: Text(_saving ? '保存中…' : '确认修改'),
          ),
        ],
      ),
    );
  }
}
