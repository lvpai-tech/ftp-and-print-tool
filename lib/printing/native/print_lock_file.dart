import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

enum LockLink { created, exists }

/// Uses an open handle, so a hot restart releases the lease with its isolate.
final class PrintLockFile implements Finalizable {
  PrintLockFile._(this._handle, this._finalizer) {
    _finalizer.attach(this, _handle, detach: this);
  }

  final Pointer<Void> _handle;
  final NativeFinalizer _finalizer;

  static final _win = DynamicLibrary.open('kernel32.dll');
  static final _posix = DynamicLibrary.process();
  static final _winError = _win
      .lookupFunction<Uint32 Function(), int Function()>(
        'GetLastError',
        isLeaf: true,
      );
  static final _errno = _posix
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        Platform.isMacOS ? '__error' : '__errno_location',
        isLeaf: true,
      );
  static final _closeWin = _win
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('CloseHandle');
  // The return code is unused during isolate teardown.
  static final _winFinalizer = NativeFinalizer(_win.lookup('CloseHandle'));

  static PrintLockFile? tryOpen(String path) => using((arena) {
    if (Platform.isWindows) {
      final lastError = _winError;
      final open = _win
          .lookupFunction<
            Pointer<Void> Function(
              Pointer<Utf16>,
              Uint32,
              Uint32,
              Pointer<Void>,
              Uint32,
              Uint32,
              Pointer<Void>,
            ),
            Pointer<Void> Function(
              Pointer<Utf16>,
              int,
              int,
              Pointer<Void>,
              int,
              int,
              Pointer<Void>,
            )
          >('CreateFileW', isLeaf: true);
      const genericRead = 0x80000000, genericWrite = 0x40000000, openAlways = 4;
      final name = path.toNativeUtf16(allocator: arena);
      final invalid = Pointer<Void>.fromAddress(-1);
      // 先解析错误读取函数。打开文件后立即取码，避免构造指针等操作覆盖共享冲突码。
      lastError();
      final handle = open(
        name,
        genericRead | genericWrite,
        0,
        nullptr,
        openAlways,
        0x80,
        nullptr,
      );
      final code = lastError();
      if (handle == invalid) {
        if (code == 32) return null; // ERROR_SHARING_VIOLATION
        if (code == 0) {
          // 跨 FFI 调用偶尔读不到错误码。只读复核共享冲突，不能把权限或路径错误当作已有实例。
          try {
            File(path).openSync(mode: FileMode.read).closeSync();
          } on FileSystemException catch (error) {
            if (error.osError?.errorCode == 32) return null;
            rethrow;
          }
        }
        throw FileSystemException('无法取得打印服务租约', path, OSError('', code));
      }
      return PrintLockFile._(handle, _winFinalizer);
    }

    final open = _posix
        .lookupFunction<
          Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>),
          Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>)
        >('fopen', isLeaf: true);
    final number = _posix
        .lookupFunction<
          Int32 Function(Pointer<Void>),
          int Function(Pointer<Void>)
        >('fileno');
    final lock = _posix
        .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
          'flock',
          isLeaf: true,
        );
    final errno = _errno();
    final stream = open(
      path.toNativeUtf8(allocator: arena),
      'a'.toNativeUtf8(allocator: arena),
    );
    if (stream == nullptr) {
      throw FileSystemException('无法打开打印服务租约', path, OSError('', errno.value));
    }
    const lockExclusive = 2, lockNonBlocking = 4;
    if (lock(number(stream), lockExclusive | lockNonBlocking) != 0) {
      final code = errno.value;
      _closeStream(stream);
      if (code == (Platform.isMacOS ? 35 : 11)) return null; // EWOULDBLOCK
      throw FileSystemException('无法取得打印服务租约', path, OSError('', code));
    }
    return PrintLockFile._(stream, _streamFinalizer);
  });

  static final _closeStream = _posix
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('fclose');
  static final _streamFinalizer = NativeFinalizer(_posix.lookup('fclose'));

  void close() {
    _finalizer.detach(this);
    if (Platform.isWindows) {
      _closeWin(_handle);
    } else {
      _closeStream(_handle);
    }
  }

  static bool ownerIsAlive(int owner) {
    if (owner == pid) return true;
    if (Platform.isWindows) {
      final lastError = _winError;
      final open = _win
          .lookupFunction<
            Pointer<Void> Function(Uint32, Int32, Uint32),
            Pointer<Void> Function(int, int, int)
          >('OpenProcess', isLeaf: true);
      final wait = _win
          .lookupFunction<
            Uint32 Function(Pointer<Void>, Uint32),
            int Function(Pointer<Void>, int)
          >('WaitForSingleObject');
      const synchronize = 0x00100000, invalidParameter = 87, signalled = 0;
      final handle = open(synchronize, 0, owner);
      if (handle == nullptr) return lastError() != invalidParameter;
      try {
        return wait(handle, 0) != signalled;
      } finally {
        _closeWin(handle);
      }
    }
    final kill = _posix
        .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
          'kill',
          isLeaf: true,
        );
    final errno = _errno();
    return kill(owner, 0) == 0 || errno.value != 3; // ESRCH
  }

  /// Publishes a fully written marker without replacing a legacy writer's file.
  static LockLink publish(String source, String target) => using((arena) {
    final int code;
    if (Platform.isWindows) {
      final lastError = _winError;
      final link = _win
          .lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>),
            int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>)
          >('CreateHardLinkW', isLeaf: true);
      if (link(
            target.toNativeUtf16(allocator: arena),
            source.toNativeUtf16(allocator: arena),
            nullptr,
          ) !=
          0) {
        return LockLink.created;
      }
      code = lastError();
      if (code == 80 || code == 183 || File(target).existsSync()) {
        return LockLink.exists;
      }
    } else {
      final errno = _errno();
      final link = _posix
          .lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<Utf8>),
            int Function(Pointer<Utf8>, Pointer<Utf8>)
          >('link', isLeaf: true);
      if (link(
            source.toNativeUtf8(allocator: arena),
            target.toNativeUtf8(allocator: arena),
          ) ==
          0) {
        return LockLink.created;
      }
      code = errno.value;
      if (code == 17) return LockLink.exists; // EEXIST
    }
    throw FileSystemException('无法写入打印服务锁', target, OSError('', code));
  });
}
