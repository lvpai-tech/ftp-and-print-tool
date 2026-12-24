import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'folder_uploader.dart';

const androidUploadChannel = MethodChannel('lvpai/android_upload');

class AndroidFolderWatch {
  AndroidFolderWatch({
    required this.settingsFile,
    required this.inbox,
    required this.canReceive,
    required this.onStaged,
    required this.onChanged,
    this.channel = androidUploadChannel,
    this.stableFor = const Duration(seconds: 4),
  });

  final File settingsFile;
  final Directory inbox;
  final bool Function() canReceive;
  final Future<void> Function() onStaged;
  final void Function() onChanged;
  final MethodChannel channel;
  final Duration stableFor;
  final _clock = Stopwatch()..start();
  final _staged = <String>{};
  final _observations = <String, Duration>{};
  static const _batchPrefix = 'android-folder-';
  static const _receipts = '.receipts.json';
  static const _stagingPrefix = '${FolderUploader.importStagingPrefix}saf-';
  _FolderSettings? _settings;
  Timer? _timer;
  Future<void>? _poll;
  bool _loaded = false;
  bool _active = false;
  String? _problem;

  String? get name => _settings?.name;
  bool get enabled => _settings?.enabled == true;
  String? get problem => _problem;

  Future<String?> pick() => channel.invokeMethod<String>('pickFolder');

  Future<void> changeFolder(String tree) async {
    await _load();
    _timer?.cancel();
    await _poll;
    final old = _settings;
    try {
      await for (final entry in settingsFile.parent.list()) {
        if (entry is! File ||
            p.equals(entry.path, settingsFile.path) ||
            p.extension(entry.path) != '.json') {
          continue;
        }
        if ((await _FolderSettings.read(entry)).tree == tree) {
          throw StateError('此收图文件夹已绑定其他拍摄点，请另选文件夹');
        }
      }
      final folder = await _list(tree);
      final same = old?.tree == tree;
      await _save(
        _FolderSettings(
          tree,
          folder.name,
          enabled: same && enabled,
          ignored: same
              ? old!.ignored
              : folder.photos.map((photo) => photo.key).toSet(),
        ),
      );
      _setProblem(null);
      _observations.clear();
      if (old != null && !same) {
        await channel.invokeMethod<void>('releaseFolder', {'tree': old.tree});
      }
    } finally {
      _schedule();
    }
  }

  Future<void> setEnabled(bool value) async {
    _timer?.cancel();
    await _poll;
    try {
      final settings = _settings;
      if (settings == null) throw StateError('请先选择收图文件夹');
      await _save(
        _FolderSettings(
          settings.tree,
          settings.name,
          enabled: value,
          ignored: settings.ignored,
        ),
      );
      _observations.clear();
      if (!value) _setProblem(null);
    } finally {
      _schedule();
    }
  }

  Future<void> includeExisting() async {
    _timer?.cancel();
    await _poll;
    try {
      final settings = _settings;
      if (settings == null || !settings.enabled) return;
      await _save(
        _FolderSettings(
          settings.tree,
          settings.name,
          enabled: true,
          ignored: {},
        ),
      );
    } finally {
      _schedule();
    }
  }

  Future<void> resume() async {
    if (_active) return;
    try {
      await _load();
      _active = true;
      _schedule();
    } on Exception {
      _setProblem('无法恢复安卓收图配置，请检查手机存储后重试');
    }
  }

  Future<void> suspend() async {
    _active = false;
    _timer?.cancel();
    _timer = null;
    await _poll;
    _observations.clear();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (!_active || !enabled) return;
    _timer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(scan()),
    );
    unawaited(scan());
  }

  Future<void> scan() {
    if (!_active || !enabled || !canReceive()) return Future.value();
    return _poll ??= _scan(_settings!).whenComplete(() => _poll = null);
  }

  Future<void> _scan(_FolderSettings settings) async {
    try {
      final folder = await _list(settings.tree);
      final candidates = folder.photos
          .where(
            (photo) =>
                !_staged.contains(photo.key) &&
                !settings.ignored.contains(photo.key),
          )
          .toList();
      final pending = candidates.map((photo) => photo.key).toSet();
      _observations.removeWhere((key, _) => !pending.contains(key));
      final now = _clock.elapsed;
      var allStable = true;
      for (final photo in candidates) {
        final since = _observations.putIfAbsent(photo.key, () => now);
        if (photo.size <= 0 || now - since < stableFor) allStable = false;
      }
      if (_active && candidates.isNotEmpty && allStable) {
        await _stage(settings.tree, candidates);
      }
      _setProblem(null);
    } on PlatformException catch (error) {
      _setProblem(error.message ?? '无法读取收图文件夹，请重新授权');
    } on Exception {
      _setProblem('自动收图失败，请检查手机存储和收图目录');
    }
  }

  Future<void> _stage(String tree, List<_DocumentPhoto> photos) async {
    final staging = await inbox.createTemp(_stagingPrefix);
    try {
      for (final photo in photos) {
        if (!_active || !canReceive()) return;
        final copied = await channel.invokeMethod<bool>('copyPhoto', {
          'tree': tree,
          'id': photo.id,
          'size': photo.size,
          'modified': photo.modified,
          'destination': p.join(staging.path, photo.name),
        });
        if (copied != true) {
          _observations.remove(photo.key);
          return;
        }
      }
      final keys = photos.map((photo) => photo.key).toList();
      await File(p.join(staging.path, _receipts))
          .writeAsString(jsonEncode(keys), flush: true);
      if (!_active || !canReceive()) return;
      // Publish together so the queue asks for order if multiple photos arrived.
      final suffix = p.basename(staging.path).substring(_stagingPrefix.length);
      await staging.rename(p.join(inbox.path, '$_batchPrefix$suffix'));
      _staged.addAll(keys);
      await onStaged();
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }

  Future<void> _load() async {
    if (_loaded) return;
    await settingsFile.parent.create(recursive: true);
    if (await settingsFile.exists()) {
      _settings = await _FolderSettings.read(settingsFile);
    }
    await for (final entry in inbox.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final name = p.basename(entry.path);
      if (name.startsWith(_stagingPrefix)) {
        await entry.delete(recursive: true);
      } else if (name.startsWith(_batchPrefix)) {
        // Published photos serve as receipts even if the process stopped
        // before the queue could record their arrival.
        final receipt = await File(p.join(entry.path, _receipts))
            .readAsString();
        _staged.addAll((jsonDecode(receipt) as List<dynamic>).cast<String>());
      }
    }
    _loaded = true;
    onChanged();
  }

  Future<void> _save(_FolderSettings settings) async {
    final pending = File('${settingsFile.path}.tmp');
    await pending.writeAsString(jsonEncode(settings.toJson()), flush: true);
    await pending.rename(settingsFile.path);
    _settings = settings;
    onChanged();
  }

  Future<({String name, List<_DocumentPhoto> photos})> _list(
    String tree,
  ) async {
    final data = (await channel.invokeMapMethod<String, Object?>('listPhotos', {
      'tree': tree,
    }))!;
    return (
      name: data['name'] as String,
      photos: [
        for (final item in data['photos'] as List<Object?>)
          _DocumentPhoto(tree, (item as Map<Object?, Object?>).cast()),
      ],
    );
  }

  void _setProblem(String? value) {
    if (_problem == value) return;
    _problem = value;
    onChanged();
  }
}

class _FolderSettings {
  const _FolderSettings(
    this.tree,
    this.name, {
    required this.enabled,
    required this.ignored,
  });

  final String tree, name;
  final bool enabled;
  final Set<String> ignored;

  static Future<_FolderSettings> read(File file) async {
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    return _FolderSettings(
      json['tree'] as String,
      json['name'] as String,
      enabled: json['enabled'] as bool,
      ignored: (json['ignored'] as List<dynamic>).cast<String>().toSet(),
    );
  }

  Map<String, Object> toJson() => {
    'tree': tree,
    'name': name,
    'enabled': enabled,
    'ignored': ignored.toList(),
  };
}

class _DocumentPhoto {
  _DocumentPhoto(String tree, Map<String, Object?> data)
    : id = data['id'] as String,
      name = data['name'] as String,
      size = data['size'] as int,
      modified = data['modified'] as int,
      key = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                tree,
                data['id'],
                data['name'],
                data['size'],
                data['modified'],
              ]),
            ),
          )
          .toString() {
    if (p.basename(name) != name || name.contains('\\')) {
      throw const FormatException('Invalid document name');
    }
  }

  final String id, name, key;
  final int size, modified;
}
