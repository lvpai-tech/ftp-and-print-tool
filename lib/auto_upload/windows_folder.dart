import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win;

/// Follow junctions to the actual folder. A drive letter or path alone can be reused.
Future<String> windowsFolderId(String path) => Isolate.run(
  () => using((arena) {
    final opened = win.CreateFile(
      win.PCWSTR(path.toNativeUtf16(allocator: arena)),
      0,
      win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
      null,
      win.OPEN_EXISTING,
      win.FILE_FLAG_BACKUP_SEMANTICS,
      null,
    );
    final handle = opened.value;
    if (!handle.isValid) {
      throw FileSystemException('无法打开收图目录', path, OSError('', opened.error));
    }
    try {
      final info = arena<win.BY_HANDLE_FILE_INFORMATION>();
      final read = win.GetFileInformationByHandle(handle, info);
      if (!read.value) {
        throw FileSystemException('无法读取收图目录标识', path, OSError('', read.error));
      }
      final id = info.ref;
      if (id.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY == 0 ||
          (id.nFileIndexHigh == 0 && id.nFileIndexLow == 0)) {
        throw FileSystemException('无法确认收图目录标识', path);
      }
      return '${id.dwVolumeSerialNumber}:${id.nFileIndexHigh}:${id.nFileIndexLow}';
    } finally {
      handle.close();
    }
  }),
);
