import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/auto_upload/cos_upload.dart';
import 'package:lvpai_ftp_client/auto_upload/folder_access.dart';
import 'package:lvpai_ftp_client/auto_upload/folder_uploader.dart';
import 'package:lvpai_ftp_client/auto_upload/journal.dart';
import 'package:lvpai_ftp_client/auto_upload/station_upload.dart';
import 'package:lvpai_ftp_client/auto_upload/upload_folders.dart';
import 'package:lvpai_ftp_client/auto_upload/upload_slots.dart';
import 'package:lvpai_ftp_client/printing/print_bridge.dart';
import 'package:lvpai_ftp_client/profile_store.dart';
import 'package:lvpai_ftp_client/runtime_reporter.dart';
import 'package:lvpai_ftp_client/ui/auto_upload_panel.dart';
import 'package:lvpai_ftp_client/workstation_account.dart';
import 'package:lvpai_ftp_client/workstation_session.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'support/mock_workstation_credentials.dart';

class _Account extends WorkstationAccount {
  _Account(super.origin);

  @override
  String get token => 'test';
}

class _VolumeAccess extends FolderAccess {
  _VolumeAccess() : super(apple: false);
  String id = '1:0:42';

  @override
  Future<String> directoryId(String path) async => id;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const store = ProfileStore();
  const gateway = 'https://upload.example';
  final first = CosUploadProfile(gateway, '11', 'a' * 64);
  final second = CosUploadProfile(gateway, '12', 'b' * 64);
  late Directory root, support;
  late UploadFolders folders;

  setUp(() async {
    setMockWorkstationCredentials({});
    root = await Directory.systemTemp.createTemp('camera-folders-');
    addTearDown(() => root.delete(recursive: true));
    support = Directory(p.join(root.path, 'app'));
    folders = UploadFolders(
      store,
      Directory(p.join(support.path, 'inbox')),
      Directory(p.join(support.path, 'auto-upload')),
    );
  });

  Future<StationUpload> station(
    CosUploadProfile profile, {
    FolderAccess? access,
  }) async {
    final value = StationUpload(
      profile: profile,
      store: store,
      support: support,
      inboxRoot: folders.inbox,
      folders: folders,
      settings: await store.loadWatch(profile),
      transferSlots: UploadSlots(3),
      preparationSlots: UploadSlots(2),
      folderAccess: access ?? FolderAccess(apple: false),
    );
    addTearDown(() async {
      await value.suspend();
      value.dispose();
    });
    return value;
  }

  test('原单个拍摄点目录和已暂停的新拍摄点拒绝同目录与父子目录', () async {
    final old = await Directory(p.join(root.path, 'camera', 'old'))
        .create(recursive: true);
    final child = await Directory(p.join(old.path, 'child')).create();
    final other = await Directory(p.join(root.path, 'camera', 'old-2'))
        .create();
    setMockWorkstationCredentials({
      'cos.auto.profile.v1': jsonEncode(first.toJson()),
      'ftp.watch.v1': jsonEncode({'folder': old.path, 'recursive': true}),
    });
    await store.saveCos(second);
    await store.migrateUploads(first.api);
    final oldStation = await station(first);
    final newStation = await station(second);
    expect(oldStation.folder, old.path);
    expect(oldStation.running, isFalse);
    for (final path in [
      old.path,
      old.parent.path,
      child.path,
      if (Platform.isWindows) old.path.toUpperCase(),
    ]) {
      await newStation.changeFolder((path: path, bookmark: null));
      expect(newStation.message, contains('拍摄点 11'));
      expect(newStation.hasFolder, isFalse);
    }
    await newStation.changeFolder((path: other.path, bookmark: null));
    expect(newStation.folder, other.path);
    expect(newStation.enabled, isFalse);
    expect(newStation.message, isNull);
    await oldStation.changeFolder((path: other.path, bookmark: null));
    expect(oldStation.message, contains('拍摄点 12'));
    expect(oldStation.folder, old.path);
  });

  Future<String> createAlias(Directory photos) async {
    final alias = p.join(root.path, 'alias');
    if (Platform.isWindows) {
      final result = await Process.run(
        'pwsh',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'New-Item -ItemType Junction -Path $env:LVPAI_TEST_ALIAS -Target $env:LVPAI_TEST_FOLDER | Out-Null',
        ],
        environment: {
          'LVPAI_TEST_ALIAS': alias,
          'LVPAI_TEST_FOLDER': photos.path,
        },
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
    } else {
      await Link(alias).create(photos.path);
    }
    addTearDown(() async {
      if (await Link(alias).exists()) await Link(alias).delete();
    });
    return alias;
  }

  test('物理目录别名不能绕过占用检查', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    final alias = await createAlias(photos);
    await store.saveCos(first);
    await store.saveCos(second);
    final owner = await station(first);
    await owner.changeFolder((path: photos.path, bookmark: null));
    expect(owner.message, isNull);
    final newcomer = await station(second);
    await newcomer.changeFolder((path: alias, bookmark: null));
    expect(newcomer.message, contains('拍摄点 11'));
    expect(newcomer.hasFolder, isFalse);
  });

  test('并行选择同一目录只保存一次，重启恢复已启用的自选目录', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    await store.saveCos(second);
    final a = await station(first);
    final b = await station(second);
    final selection = (path: photos.path, bookmark: null);
    await Future.wait([a.changeFolder(selection), b.changeFolder(selection)]);
    expect([a, b].where((value) => value.hasFolder), hasLength(1));
    final selected = [a, b].singleWhere((value) => value.hasFolder);
    final blocked = [a, b].singleWhere((value) => !value.hasFolder);
    expect(blocked.message, contains('拍摄点 ${selected.profile.stationId}'));
    await selected.setEnabled(true);
    expect(selected.running, isTrue);
    await selected.suspend();
    final restarted = await station(selected.profile);
    await restarted.restore();
    expect(restarted.folder, photos.path);
    expect(restarted.running, isTrue);
    await restarted.suspend();
    await store.removeCos(selected.profile);
    await blocked.changeFolder(selection);
    expect(blocked.message, contains('拍摄点 ${selected.profile.stationId}'));
  });

  test('重复导入、格式错误、同名文件和选错目录只提示操作人', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    final existing = await File(p.join(photos.path, 'old.jpg')).create();
    final other = await Directory(p.join(root.path, 'other')).create();
    final source = await File(p.join(root.path, 'new.jpg')).create();
    final duplicate = await File(p.join(other.path, 'new.jpg')).create();
    final profile = CosUploadProfile(gateway, '11', 'a' * 64, scenicId: '5');
    final session = WorkstationSession(
      PrintBridge(),
      account: _Account(Uri.parse(gateway)),
    )..scenic = (id: '5', name: '入口', code: 'A');
    addTearDown(session.dispose);
    await store.saveCos(profile);
    final selected = await station(profile);
    await selected.changeFolder((path: photos.path, bookmark: null));
    await selected.setEnabled(true, scanExisting: false);

    Map<String, Object?> report() {
      final body = runtimeBody(session, [selected])!;
      return (body['stations'] as List<RuntimeBody>).single['state']
          as Map<String, Object?>;
    }

    void checkNotice(String text) {
      expect(selected.message, contains(text));
      expect(selected.status, '监听中');
      expect(report()['health'], 'OK');
      expect(report()['listening'], isTrue);
      expect(report()['failed'], 0);
    }

    await selected.importPhotos([existing]);
    checkNotice('已经在当前拍摄点');
    await selected.importPhotos([File(p.join(root.path, 'file.txt'))]);
    checkNotice('不支持');
    await selected.importPhotos([source, duplicate]);
    checkNotice('同名文件');
    await selected.changeFolder((path: 'relative', bookmark: null));
    checkNotice('有效的收图文件夹');
    expect(selected.folder, photos.path);

    selected.uploader.issues[existing.path] = '读取失败';
    expect(report()['health'], 'ERROR');
    expect(selected.status, '有异常');
    selected.uploader.issues.clear();
    expect(report()['health'], 'OK');
  });

  test('收图目录离线时报告不可用，目录恢复后继续同一队列', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    final selected = await station(first);
    await selected.changeFolder((path: photos.path, bookmark: null));
    await selected.setEnabled(true);
    expect(selected.running, isTrue);
    final moved = await photos.rename(p.join(root.path, 'offline'));
    await selected.uploader.scanNow();
    expect(selected.status, '收图目录不可用');
    expect(selected.runtimeHealth, 'DIRECTORY');
    expect(selected.canImport, isFalse);
    await moved.rename(photos.path);
    await selected.uploader.scanNow();
    expect(selected.status, '监听中');
    expect(selected.runtimeHealth, 'OK');
    expect(selected.canImport, isTrue);
  });

  test('启动时原样传回个人包目录书签并自动恢复监听，无需重选', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    const bookmark = 'local:YWJj';
    await store.saveCos(first);
    await store.saveWatch(first, {
      'folder': photos.path,
      'folderIdentity': await photos.resolveSymbolicLinks(),
      'folderBookmark': bookmark,
      'enabled': true,
    });
    const channel = MethodChannel('test/station-local-bookmark');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'checkScoped') return true;
      if (call.method == 'directoryId') return 'mac:camera';
      calls.add(call);
      return call.method == 'acquireScoped' ? photos.path : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final selected = await station(
      first,
      access: FolderAccess(channel: channel, apple: true),
    );
    await selected.restore();
    if (Platform.isMacOS) {
      expect((await store.loadWatch(first))?['directoryId'], 'mac:camera');
    }
    expect(calls.single.method, 'acquireScoped');
    expect(calls.single.arguments, {
      'path': photos.path,
      'scope': ProfileStore.uploadKey(first),
      'bookmark': bookmark,
    });
    expect(selected.running, isTrue);
    expect(selected.canImport, isTrue);
  });

  test('目录被替换后暂停扫描和导入，原目录回来后恢复', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    await store.saveWatch(first, {
      'folder': photos.path,
      'folderBookmark': 'local:original',
      'enabled': true,
    });
    const channel = MethodChannel('test/folder-identity');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var matches = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'checkScoped') {
        expect(call.arguments, ProfileStore.uploadKey(first));
        return matches;
      }
      if (call.method == 'acquireScoped') return photos.path;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final selected = await station(
      first,
      access: FolderAccess(channel: channel, apple: true),
    );
    await selected.restore();
    expect(selected.canImport, isTrue);
    matches = false;
    final moved = await photos.rename(p.join(root.path, 'moved'));
    await photos.create();
    await File(p.join(photos.path, 'foreign.jpg')).writeAsString('foreign');
    await selected.uploader.scanNow();
    expect(selected.folderUnavailable, isTrue);
    expect(selected.canImport, isFalse);
    expect(selected.uploader.queueDrained, isTrue);
    await photos.rename(p.join(root.path, 'other'));
    await moved.rename(photos.path);
    matches = true;
    await selected.uploader.scanNow();
    expect(selected.canImport, isTrue);
  }, skip: !Platform.isMacOS);

  test('不兼容的授权要求重选，原配置保持不变', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    await store.saveWatch(first, {
      'folder': photos.path,
      'folderBookmark': 'local:original',
      'enabled': true,
    });
    const channel = MethodChannel('test/folder-reselect');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'FOLDER_RESELECT');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final selected = await station(
      first,
      access: FolderAccess(channel: channel, apple: true),
    );
    await selected.restore();
    expect(selected.folderUnavailable, isTrue);
    expect(selected.message, contains('重新选择原收图文件夹'));
    expect(selected.running, isFalse);
    expect((await store.loadWatch(first))?['folderBookmark'], 'local:original');
  });

  test('重选授权失效的原目录后恢复已启用拍摄点', () async {
    final photos = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    await store.saveWatch(first, {
      'folder': photos.path,
      'folderIdentity': await photos.resolveSymbolicLinks(),
      'folderBookmark': 'old',
      if (Platform.isMacOS) 'directoryId': 'mac:camera',
      'enabled': true,
    });
    const channel = MethodChannel('test/station-folder-access');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'directoryId') return 'mac:camera';
      if (call.method == 'checkScoped') return true;
      if (call.method != 'acquireScoped') return null;
      final args = call.arguments as Map;
      if (args['bookmark'] == 'old') {
        throw PlatformException(code: 'FOLDER_ACCESS');
      }
      return photos.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final selected = await station(
      first,
      access: FolderAccess(channel: channel, apple: true),
    );
    await selected.restore();
    expect(selected.status, '收图目录不可用');
    expect(selected.enabled, isTrue);
    await selected.changeFolder((path: photos.path, bookmark: 'new'));
    expect(selected.running, isTrue);
    expect((await store.loadWatch(first))?['folderBookmark'], 'new');
  });

  Future<StationUpload> startEmpty(Directory dir) async {
    await store.saveCos(first);
    final value = await station(first);
    await value.changeFolder((path: dir.path, bookmark: null));
    await value.setEnabled(true);
    expect(value.running, isTrue);
    expect(value.uploader.queueDrained, isTrue);
    return value;
  }

  test('暂停且队列已清空时，重启后也可更换目录', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final b = await Directory(p.join(root.path, 'b')).create();
    final value = await startEmpty(a);
    await value.setEnabled(false);
    final restarted = await station(first);
    await restarted.changeFolder((path: b.path, bookmark: null));
    expect(restarted.message, isNull);
    expect(restarted.folder, b.path);
    expect(restarted.enabled, isFalse);
  });

  test('暂停后有待准备照片时不允许丢弃旧队列', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final b = await Directory(p.join(root.path, 'b')).create();
    final value = await startEmpty(a);
    await File(p.join(a.path, 'pending.jpg')).create();
    await value.uploader.scanNow();
    await value.setEnabled(false);
    final restarted = await station(first);
    await restarted.changeFolder((path: b.path, bookmark: null));
    expect(restarted.folder, a.path);
    expect(restarted.message, contains('原目录'));
    await restarted.setEnabled(true);
    expect(restarted.uploader.settling, 1);
  });

  test('同名替换目录重选后忽略存量，后续重启只收新增照片', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final value = await startEmpty(a);
    await value.suspend();
    await a.rename(p.join(root.path, 'original'));
    await a.create();
    await File(p.join(a.path, 'stock.jpg')).writeAsBytes([1, 2]);
    await value.changeFolder((path: a.path, bookmark: null));
    expect(value.message, isNull);
    expect(value.scanExisting, isFalse);
    expect(value.enabled, isFalse);
    await value.setEnabled(true);
    expect(value.running, isTrue);
    expect(value.uploader.settling, 0);
    await value.suspend();
    await File(p.join(a.path, 'new.jpg')).create();
    final restarted = await station(first);
    await restarted.restore();
    expect(restarted.uploader.waitingSources.keys.single, endsWith('new.jpg'));
  });

  test('原链接已失效时重选真实目录同步更新路径', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final alias = await createAlias(a);
    final value = await startEmpty(Directory(alias));
    await value.suspend();
    await Link(alias).delete();
    await value.changeFolder((path: a.path, bookmark: null));
    expect(value.folder, a.path);
    expect(value.message, isNull);
    expect((await store.loadWatch(first))?['folder'], a.path);
    if (!value.running) await value.setEnabled(true);
    expect(value.running, isTrue);
  });

  test('切回有历史的目录，手动选择补扫仍能收取已有照片', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final b = await Directory(p.join(root.path, 'b')).create();
    final value = await startEmpty(a);
    await value.setEnabled(false);
    await value.changeFolder((path: b.path, bookmark: null));
    await File(p.join(a.path, 'stock.jpg')).create();
    await value.changeFolder((path: a.path, bookmark: null));
    expect(value.message, isNull);
    await value.setEnabled(true, scanExisting: true);
    expect(value.uploader.waitingSources.keys.single, endsWith('stock.jpg'));
  });

  Future<File> queueFile() async =>
      await support
              .list(recursive: true)
              .where((e) => p.basename(e.path) == 'queue.jsonl')
              .single
          as File;

  test('暂停换目录按同一任务最后状态判断，保留全部历史', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final b = await Directory(p.join(root.path, 'b')).create();
    final value = await startEmpty(a);
    await value.setEnabled(false);
    final file = await queueFile();
    final job = AutoJob(
      id: '1',
      source: 'photo.jpg',
      relative: 'photo.jpg',
      signature: '1',
      digest: 'abc',
      snapshot: 'copy.jpg',
    );
    for (final state in ['pending', 'failed', 'accepted', 'ingested']) {
      job.state = state;
      await file.writeAsString(
        '${jsonEncode(job.toJson())}\n',
        mode: FileMode.append,
      );
      final before = await file.readAsBytes();
      final restarted = await station(first);
      if (state == 'ingested') {
        await restarted.checkDeletable();
      } else {
        await expectLater(restarted.checkDeletable(), throwsStateError);
      }
      await value.changeFolder((path: b.path, bookmark: null));
      expect(value.folder, state == 'ingested' ? b.path : a.path);
      expect(await file.readAsBytes(), before);
    }
  });

  test('Windows 结束照队列回放按请求号清理，旧任务归批不能清掉同路径的新上报', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final value = await startEmpty(a);
    await value.setEnabled(false);
    final file = await queueFile();
    final folder = await a.resolveSymbolicLinks();
    for (final source in [r'D:\相机\结束照 01.jpg', r'\\server\共享\结束照 01.jpg']) {
      final job = AutoJob(
        id: 'original',
        source: source,
        relative: '结束照 01.jpg',
        signature: '123:456',
        digest: 'abc',
        snapshot: 'copy.jpg',
        state: 'grouped',
      );
      final pending = {
        'type': 'noticePending',
        'source': source,
        'signature': job.signature,
        'requestId': job.id,
      };
      await file.writeAsString(
        '${jsonEncode(job.toJson())}\n${jsonEncode(pending)}\n',
      );
      expect(await value.uploader.checkQueueForChange(folder, first), isTrue);
      pending['requestId'] = 'different';
      await file.writeAsString(
        '${jsonEncode(pending)}\n${jsonEncode(job.toJson())}\n',
      );
      await expectLater(
        value.uploader.checkQueueForChange(folder, first),
        throwsStateError,
      );
    }
  });

  test('队列被占用或日志损坏时拒绝换目录且不改日志', () async {
    final a = await Directory(p.join(root.path, 'a')).create();
    final b = await Directory(p.join(root.path, 'b')).create();
    final value = await startEmpty(a);
    await value.setEnabled(false);
    final file = await queueFile();
    final journal = QueueJournal(file);
    await journal.open();
    try {
      await value.changeFolder((path: b.path, bookmark: null));
      expect(value.folder, a.path);
      expect(value.message, contains('占用'));
      await value.setEnabled(true);
      final fault = value.runtimeHealth;
      expect(fault, anyOf('ERROR', 'DIRECTORY'));
      await value.importPhotos([]);
      expect(value.runtimeHealth, fault);
    } finally {
      await journal.close();
    }
    await value.setEnabled(true);
    expect(value.runtimeHealth, 'OK');
    await value.setEnabled(false);
    for (final text in ['{"type":', 'broken\n']) {
      await file.writeAsString(text, mode: FileMode.append);
      final before = await file.readAsBytes();
      await value.changeFolder((path: b.path, bookmark: null));
      expect(value.message, contains('日志'));
      expect(value.folder, a.path);
      expect(await file.readAsBytes(), before);
    }
  });

  test('macOS 暂停后沿用有效书签，失效的旧书签则隔离存量', () async {
    final a = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    const channel = MethodChannel('test/reselect-macos');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var previousValid = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'directoryId') {
        return previousValid ? 'mac:old' : 'mac:new';
      }
      if (call.method == 'checkScoped') return true;
      if (call.method != 'acquireScoped') return null;
      final args = call.arguments as Map;
      if (args['bookmark'] == 'previous' && !previousValid) {
        throw PlatformException(code: 'FOLDER_RESELECT');
      }
      return args['path'];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final value = await station(
      first,
      access: FolderAccess(channel: channel, apple: true),
    );
    await value.changeFolder((path: a.path, bookmark: 'previous'));
    await value.setEnabled(true);
    await value.suspend();
    await value.changeFolder((path: a.path, bookmark: 'previous'));
    expect(value.running, isTrue);
    await value.suspend();
    previousValid = false;
    await File(p.join(a.path, 'stock.jpg')).create();
    await value.changeFolder((path: a.path, bookmark: 'renewed'));
    expect(value.message, isNull);
    expect(value.enabled, isFalse);
    await value.setEnabled(true);
    expect(value.running, isTrue);
    expect(value.uploader.settling, 0);
  }, skip: !Platform.isMacOS);

  Future<Directory> seedPending() async {
    final a = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    final old = FolderUploader(
      storage: Directory(p.join(support.path, 'auto-upload')),
    );
    await old.start(a, null, cosProfile: first);
    await File(p.join(a.path, 'pending.jpg')).create();
    await old.scanNow();
    expect(old.settling, 1);
    await old.stop();
    old.dispose();
    return a;
  }

  test('旧拍摄点链接失效时不能绕过原目录的待传队列', () async {
    final a = await seedPending();
    final alias = await createAlias(a);
    await store.saveWatch(first, {'legacyFolder': alias, 'recursive': true});
    final value = await station(first);
    final b = await Directory(p.join(root.path, 'other')).create();
    await Link(alias).delete();
    await value.changeFolder((path: b.path, bookmark: null));
    expect(value.message, contains('原收图队列'));
    expect(value.folder, alias);
    expect((await store.loadWatch(first))?['legacyFolder'], alias);
  });

  test('旧拍摄点成功监听后保存实际路径，链接失效但队列已清空时可换目录', () async {
    final a = await Directory(p.join(root.path, 'camera')).create();
    final alias = await createAlias(a);
    await store.saveCos(first);
    final access = _VolumeAccess();
    await store.saveWatch(first, {
      'legacyFolder': alias,
      'enabled': true,
      'directoryId': access.id,
    });
    final value = await station(first, access: access);
    await value.restore();
    expect(value.running, isTrue);
    await value.setEnabled(false);
    expect(
      (await store.loadWatch(first))?['folderIdentity'],
      await a.resolveSymbolicLinks(),
    );
    await Link(alias).delete();
    final b = await Directory(p.join(root.path, 'other')).create();
    final restarted = await station(first, access: access);
    await restarted.changeFolder((path: b.path, bookmark: null));
    expect(restarted.message, isNull);
    expect(restarted.folder, b.path);
  });

  test('发现存量照片移走后，重启也能接收同名等长同时间的新照片', () async {
    final a = await Directory(p.join(root.path, 'camera')).create();
    final photo = File(p.join(a.path, 'photo.jpg'));
    final untouched = File(p.join(a.path, 'stock.jpg'));
    await untouched.create();
    final time = DateTime(2026, 1, 1);
    await photo.writeAsString('abcd');
    await photo.setLastModified(time);
    final value = await startEmpty(a);
    await photo.delete();
    await value.uploader.scanNow();
    await value.suspend();
    await photo.writeAsString('efgh');
    await photo.setLastModified(time);
    final restarted = await station(first);
    await restarted.restore();
    expect(
      restarted.uploader.waitingSources.keys.single,
      endsWith('photo.jpg'),
    );
  });

  test('误选同名替换目录时保留待传任务，接回原盘自动继续监听', () async {
    final a = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    final access = _VolumeAccess();
    final value = await station(first, access: access);
    final picked = (path: a.path, bookmark: null);
    await value.changeFolder(picked);
    await value.setEnabled(true);
    await File(p.join(a.path, 'pending.jpg')).create();
    await value.uploader.scanNow();
    expect(value.uploader.settling, 1);
    final old = await a.rename(p.join(root.path, 'moved'));
    await a.create();
    access.id = 'other';
    await value.changeFolder(picked);
    expect(value.folderUnavailable, isTrue);
    expect(value.message, contains('未完成任务'));
    expect(value.uploader.running, isTrue);
    await a.delete();
    await old.rename(a.path);
    access.id = '1:0:42';
    await value.uploader.scanNow();
    expect(value.running, isTrue);
    expect(value.uploader.settling, 1);
    expect(value.status, '监听中');
  });

  test('旧配置确认前不接管同名目录，确认后保留待传并忽略其他存量', () async {
    final a = await seedPending();
    await store.saveWatch(first, {
      'folder': a.path,
      'folderIdentity': await a.resolveSymbolicLinks(),
      'enabled': true,
      'scanExisting': true,
    });
    final oldSettings = await store.loadWatch(first);
    final moved = await a.rename(p.join(root.path, 'moved'));
    await a.create();
    await File(p.join(a.path, 'foreign.jpg')).create();
    final access = _VolumeAccess();
    final value = await station(first, access: access);
    final picked = (path: a.path, bookmark: null);
    await value.restore();
    expect(value.running, isFalse);
    await value.changeFolder(picked, confirmOriginal: (_) async => false);
    expect(await store.loadWatch(first), oldSettings);
    await value.changeFolder(picked, confirmOriginal: (_) async => true);
    expect(value.message, contains('照片缺失'));
    expect(await store.loadWatch(first), oldSettings);
    await a.rename(p.join(root.path, 'replacement'));
    await moved.rename(a.path);
    await File(p.join(a.path, 'stock.jpg')).create();
    await value.changeFolder(
      picked,
      confirmOriginal: (_) async {
        access.id = '2:0:42';
        return true;
      },
    );
    expect(value.message, contains('目录发生变化'));
    expect(await store.loadWatch(first), oldSettings);
    access.id = '1:0:42';
    await value.changeFolder(picked, confirmOriginal: (_) async => true);
    expect(value.message, isNull);
    expect(value.running, isTrue);
    expect(value.uploader.settling, 1);
    expect((await store.loadWatch(first))?['scanExisting'], isNot(true));
    await value.suspend();
    final restarted = await station(first, access: access);
    await restarted.restore();
    expect(restarted.running, isTrue);
    expect(restarted.uploader.settling, 1);
  });

  for (final known in [true, false]) {
    test('macOS 旧书签失效后重选原目录保留队列，已有标识 $known', () async {
      final a = await seedPending();
      await store.saveWatch(first, {
        'folder': a.path,
        'folderIdentity': await a.resolveSymbolicLinks(),
        'folderBookmark': 'expired',
        if (known) 'directoryId': 'mac:camera',
        'enabled': true,
      });
      const channel = MethodChannel('test/renew-queued');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var id = 'mac:other';
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'checkScoped') return true;
        if (call.method == 'directoryId') return id;
        if (call.method != 'acquireScoped') return null;
        if ((call.arguments as Map)['bookmark'] == 'expired') {
          throw PlatformException(code: 'FOLDER_RESELECT');
        }
        return a.path;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final value = await station(
        first,
        access: FolderAccess(channel: channel, apple: true),
      );
      await value.restore();
      expect(value.running, isFalse);
      final picked = (path: a.path, bookmark: 'renewed');
      if (known) {
        await value.changeFolder(picked, confirmOriginal: (_) async => true);
        expect(value.running, isFalse);
        expect((await store.loadWatch(first))?['folderBookmark'], 'expired');
      }
      id = 'mac:camera';
      var confirmed = false;
      await value.changeFolder(
        picked,
        confirmOriginal: (_) async {
          confirmed = true;
          return true;
        },
      );
      expect(confirmed, !known);
      expect(value.message, isNull);
      expect(value.running, isTrue);
      expect(value.uploader.settling, 1);
      expect((await store.loadWatch(first))?['folderBookmark'], 'renewed');
    }, skip: !Platform.isMacOS);
  }

  testWidgets('旧目录可直接确认，取消后保留入口，确认后恢复监听', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    late StationUpload value;
    await tester.runAsync(() async {
      final camera = await Directory(p.join(root.path, 'camera')).create();
      await store.saveCos(first);
      await store.saveWatch(first, {'folder': camera.path, 'enabled': true});
      value = await station(first, access: _VolumeAccess());
      await value.restore();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: value,
            builder: (_, _) => AutoUploadPanel(station: value),
          ),
        ),
      ),
    );
    final button = find.text('确认收图目录');
    for (final size in const [
      Size(375, 812),
      Size(1920, 1080),
      Size(1440, 900),
      Size(1280, 720),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(find.text('请重新确认收图目录'), findsOneWidget);
      expect(button.hitTestable(), findsOneWidget);
      expect(find.text('继续监听'), findsNothing);
      expect(tester.takeException(), isNull);
    }
    for (final action in ['取消', '确认是原目录']) {
      await tester.runAsync(() async => tester.tap(button));
      for (var i = 0; i < 80 && find.text(action).evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.textContaining(value.folder), findsWidgets);
      await tester.runAsync(() async {
        await tester.tap(find.text(action));
        for (var i = 0; i < 80 && value.busy; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      });
      await tester.pumpAndSettle();
      expect(value.running, action != '取消');
    }
    expect(button, findsNothing);
    expect(find.text('暂停监听'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test('旧目录首次记录卷和文件标识，换盘后运行中和重启都停止收图', () async {
    final a = await Directory(p.join(root.path, 'camera')).create();
    await store.saveCos(first);
    await store.saveWatch(first, {'folder': a.path, 'enabled': true});
    final access = _VolumeAccess();
    final value = await station(first, access: access);
    await value.restore();
    expect(value.running, isFalse);
    expect(value.message, '请重新确认收图目录');
    expect((await store.loadWatch(first))?['directoryId'], isNull);
    await value.changeFolder((
      path: a.path,
      bookmark: null,
    ), confirmOriginal: (_) async => true);
    expect((await store.loadWatch(first))?['directoryId'], access.id);
    expect(value.running, isTrue);
    access.id = '2:0:42';
    await value.uploader.scanNow();
    expect(value.folderUnavailable, isTrue);
    expect(value.canImport, isFalse);
    await value.suspend();
    final restarted = await station(first, access: access);
    await restarted.restore();
    expect(restarted.running, isFalse);
    expect(restarted.message, contains('已被替换'));
    expect(restarted.status, '收图目录不可用');
    access.id = '1:0:42';
    await restarted.restore();
    expect(restarted.running, isTrue);
  });

  test('Windows 中文目录、大小写和联接指向同一标识，替换后必须变化', () async {
    final dir = await Directory(p.join(root.path, '相机 Camera')).create();
    final alias = await createAlias(dir);
    final access = FolderAccess();
    final id = await access.directoryId(dir.path);
    expect(id, isNotEmpty);
    expect(await access.directoryId(dir.path.toUpperCase()), id);
    expect(await access.directoryId(alias), id);
    await dir.rename(p.join(root.path, 'original'));
    await dir.create();
    expect(await access.directoryId(dir.path), isNot(id));
  }, skip: !Platform.isWindows);
}
