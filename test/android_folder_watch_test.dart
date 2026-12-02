import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lvpai_ftp_client/auto_upload/android_folder_watch.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const tree = 'content://test/tree/Pictures';
  late Directory root, inbox;
  late File settings;
  late AndroidFolderWatch watch;
  late List<Map<String, Object>> photos;
  late List<String> copies;
  late bool copySucceeds;
  late int published;

  Map<String, Object> photo(String name, int modified, {int size = 4}) => {
    'id': 'Pictures/$name',
    'name': name,
    'size': size,
    'modified': modified,
  };

  AndroidFolderWatch createWatch([File? settingsFile]) => AndroidFolderWatch(
    settingsFile: settingsFile ?? settings,
    inbox: inbox,
    canReceive: () => true,
    onStaged: () async => published++,
    onChanged: () {},
    stableFor: Duration.zero,
  );

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('android-watch-test-');
    inbox = await Directory(p.join(root.path, 'inbox')).create();
    settings = File(p.join(root.path, 'settings', 'station.json'));
    photos = [];
    copies = [];
    published = 0;
    copySucceeds = true;
    messenger.setMockMethodCallHandler(androidUploadChannel, (call) async {
      switch (call.method) {
        case 'listPhotos':
          return {'name': '收图', 'photos': photos};
        case 'copyPhoto':
          copies.add(call.arguments['id'] as String);
          final file = File(call.arguments['destination'] as String);
          await file.writeAsBytes(
            List.filled(call.arguments['size'] as int, 1),
          );
          return copySucceeds;
        default:
          throw MissingPluginException(call.method);
      }
    });
    watch = createWatch();
    await watch.resume();
  });

  tearDown(() async {
    await watch.suspend();
    messenger.setMockMethodCallHandler(androidUploadChannel, null);
    await root.delete(recursive: true);
  });

  test(
    'skips the initial contents, then supplements existing photos on request',
    () async {
      photos.add(photo('existing.jpg', 1));
      await watch.changeFolder(tree);
      await watch.setEnabled(true);
      await watch.scan();
      expect(copies, isEmpty);

      photos.add(photo('new.png', 2));
      await watch.scan();
      expect(copies, ['Pictures/new.png']);

      await watch.includeExisting();
      await watch.scan();
      expect(copies, ['Pictures/new.png', 'Pictures/existing.jpg']);

      await watch.suspend();
      watch = createWatch();
      await watch.resume();
      await watch.scan();
      expect(watch.enabled, isTrue);
      expect(copies, hasLength(2));
      expect(published, 2);
    },
  );

  test(
    'does not expose partial batches and resumes without rescanning receipts',
    () async {
      await watch.changeFolder(tree);
      photos.addAll([photo('001.jpg', 1), photo('002.jpg', 2, size: 0)]);
      await watch.setEnabled(true);
      await watch.scan();
      expect(copies, isEmpty);

      photos[1] = photo('002.jpg', 3);
      copySucceeds = false;
      await watch.scan();
      expect(await inbox.list().toList(), isEmpty);

      copySucceeds = true;
      await watch.scan();
      final batch = (await inbox.list().toList()).single as Directory;
      expect(
        await batch.list().map((file) => p.basename(file.path)).toSet(),
        containsAll(['001.jpg', '002.jpg']),
      );

      await watch.setEnabled(false);
      photos.add(photo('003.jpg', 4));
      await watch.scan();
      expect(published, 1);

      await watch.suspend();
      watch = createWatch();
      await watch.resume();
      expect(watch.enabled, isFalse);
      await watch.setEnabled(true);
      await watch.scan();
      expect(copies, [
        'Pictures/001.jpg',
        'Pictures/001.jpg',
        'Pictures/002.jpg',
        'Pictures/003.jpg',
      ]);
      expect(published, 2);
    },
  );

  test(
    'rejects another machine position selecting the same directory',
    () async {
      await watch.changeFolder(tree);
      final other = createWatch(
        File(p.join(settings.parent.path, 'other.json')),
      );
      await expectLater(other.changeFolder(tree), throwsStateError);
    },
  );
}
