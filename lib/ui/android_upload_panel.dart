import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../auto_upload/android_folder_watch.dart';
import '../auto_upload/station_upload.dart';
import 'app_dialogs.dart';
import 'card_tail_dialog.dart';
import 'upload_task_list.dart';

class AndroidUploadPanel extends StatefulWidget {
  const AndroidUploadPanel({
    super.key,
    required this.station,
    required this.batchTimeline,
    required this.backgroundUploadRunning,
  });

  final StationUpload station;
  final Widget batchTimeline;
  final bool backgroundUploadRunning;

  @override
  State<AndroidUploadPanel> createState() => _AndroidUploadPanelState();
}

class _AndroidUploadPanelState extends State<AndroidUploadPanel> {
  bool _working = false;

  Future<void> _perform(Future<void> Function() action) async {
    setState(() => _working = true);
    try {
      await action();
    } catch (error) {
      if (mounted) {
        await showAppMessage(context, message: appErrorMessage(error));
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _importPhotos() => _perform(() async {
    final photos = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['jpg', 'jpeg', 'png'],
    );
    if (!mounted || photos.isEmpty) return;
    final paths = photos
        .map((photo) => photo.path)
        .whereType<String>()
        .toList();
    if (paths.length != photos.length) {
      throw StateError('有照片无法读取，请先下载到本机再导入。');
    }
    await widget.station.importPhotos(paths.map(File.new).toList());
  });

  Future<void> _chooseFolder() => _perform(() async {
    final tree = await widget.station.androidWatch!.pick();
    if (tree != null && mounted) await widget.station.changeAndroidFolder(tree);
  });

  Future<void> _toggleListening(bool start) => _perform(() async {
    if (start) {
      await androidUploadChannel.invokeMethod<void>('requestNotifications');
    }
    await widget.station.setAndroidListening(start);
  });

  @override
  Widget build(BuildContext context) {
    final station = widget.station;
    final uploader = station.uploader;
    final watch = station.androidWatch;
    final busy = _working || station.busy;
    final duplicate = uploader.duplicateReviewSource;
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 12,
                children: [
                  Text(
                    station.name.isEmpty
                        ? '拍摄点 ${station.profile.stationId}'
                        : station.name,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  Text('${station.status} · 待处理 ${station.pending} 张'),
                  if (watch != null) ...[
                    Text(
                      watch.name == null
                          ? '尚未选择收图文件夹'
                          : '收图文件夹 · ${watch.name}',
                    ),
                    if (watch.enabled)
                      Text(
                        widget.backgroundUploadRunning
                            ? '切换应用或锁屏时继续收图'
                            : '后台服务未运行，请保持工作台在前台',
                      ),
                    if (watch.problem case final problem?) Text(problem),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: busy ? null : _chooseFolder,
                          icon: const Icon(Icons.folder_open_outlined),
                          label: Text(
                            watch.name == null ? '选择收图文件夹' : '更换收图文件夹',
                          ),
                        ),
                        if (watch.name != null) ...[
                          FilledButton.tonal(
                            onPressed:
                                busy || (!station.running && !watch.enabled)
                                ? null
                                : () => _toggleListening(!watch.enabled),
                            child: Text(watch.enabled ? '暂停监听' : '开始监听'),
                          ),
                          OutlinedButton(
                            onPressed:
                                busy || !watch.enabled || !station.running
                                ? null
                                : () => _perform(
                                    station.scanExistingAndroidPhotos,
                                  ),
                            child: const Text('补扫已有照片'),
                          ),
                        ],
                      ],
                    ),
                  ],
                  const Text('支持 JPEG 和 PNG。请先确认原片，再确认本批结束照。'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed:
                            busy ||
                                !station.canImport ||
                                uploader.authorizationPaused
                            ? null
                            : _importPhotos,
                        icon: const Icon(Icons.add_photo_alternate_outlined),
                        label: Text(_working ? '正在处理…' : '导入照片'),
                      ),
                      if (!uploader.running)
                        OutlinedButton(
                          onPressed: busy
                              ? null
                              : () => _perform(station.resume),
                          child: const Text('恢复上传'),
                        ),
                      if (station.failures > 0)
                        OutlinedButton(
                          onPressed: busy || !station.running
                              ? null
                              : () => _perform(uploader.retryFailed),
                          child: const Text('重试失败任务'),
                        ),
                    ],
                  ),
                  if (duplicate != null) ...[
                    Text('已上传过 ${p.basename(duplicate)}，是否再次上传？'),
                    Wrap(
                      spacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: busy
                              ? null
                              : () => _perform(
                                  () => uploader.resolveDuplicate(
                                    duplicate,
                                    upload: false,
                                  ),
                                ),
                          child: const Text('跳过'),
                        ),
                        OutlinedButton(
                          onPressed: busy
                              ? null
                              : () => _perform(
                                  () => uploader.resolveDuplicate(
                                    duplicate,
                                    upload: true,
                                  ),
                                ),
                          child: const Text('再次上传'),
                        ),
                      ],
                    ),
                  ],
                  if ((uploader.fatalError ?? station.message)
                      case final message?)
                    Text(message),
                  if (uploader.orderWaitMessage case final message?)
                    Text(message),
                  for (final issue in {
                    ...uploader.issues,
                    ...uploader.noticeIssues,
                  }.entries.take(8))
                    Text('${p.basename(issue.key)}：${issue.value}'),
                ],
              ),
            ),
          ),
        ),
        UploadTaskList(
          folder: station.folder,
          waiting: uploader.waitingSources,
          needingOrder: uploader.sourcesNeedingOrder,
          jobs: uploader.jobs,
          batchTimeline: widget.batchTimeline,
          onDiscard: station.running ? uploader.discardWaitingSource : null,
          onConfirmNext: station.running ? uploader.confirmNextSource : null,
          confirmingNext: uploader.confirmingNextSource,
          onReview: (job) => showCardTailDialog(
            context,
            readPhoto: job.readPhotoForReview,
            sourcePath: job.source,
            onRecognized: (length, tail) =>
                station.reportCardTail(job, length, tail),
            guidance: '候选尾号供后台复核，自动归卡由服务端识别结束照。',
          ),
        ),
      ],
    );
  }
}
