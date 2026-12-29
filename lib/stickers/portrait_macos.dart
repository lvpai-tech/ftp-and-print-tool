import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'portrait.dart';

// Runner/PortraitUSB.m exports these in both Debug and Release. Resolve them
// only on macOS in the same isolate that owns the exclusive USB interface.
@Native<Int32 Function(Pointer<Pointer<Void>>)>(symbol: 'ZJPortraitOpen')
external int _open(Pointer<Pointer<Void>> handle);

@Native<Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32)>(
  symbol: 'ZJPortraitWrite',
)
external int _write(Pointer<Void> handle, Pointer<Uint8> data, int length);

@Native<Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint32>, Uint32)>(
  symbol: 'ZJPortraitRead',
)
external int _read(
  Pointer<Void> handle,
  Pointer<Uint8> data,
  Pointer<Uint32> length,
  int timeout,
);

@Native<Void Function(Pointer<Void>)>(symbol: 'ZJPortraitClose')
external void _close(Pointer<Void> handle);

String _code(int result) => '0x${result.toUnsigned(32).toRadixString(16)}';

class _MacUsb implements CutterPort {
  _MacUsb(this.handle);
  final Pointer<Void> handle;

  @override
  void send(String data) => using((arena) {
    final bytes = ascii.encode(data);
    final buffer = arena<Uint8>(bytes.length);
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    final result = _write(handle, buffer, bytes.length);
    if (result != 0) throw StateError('USB 发送失败（${_code(result)}）');
  });

  @override
  String query(String data, {int timeout = 3000}) => using((arena) {
    send(data);
    final buffer = arena<Uint8>(512);
    final length = arena<Uint32>();
    return readPortraitReply(timeout, (remaining) {
      length.value = 512;
      final result = _read(handle, buffer, length, remaining);
      if (result != 0) throw StateError('USB 读取超时或中断（${_code(result)}）');
      return buffer.asTypedList(length.value);
    });
  });
}

// A reply may span several USB reads. Never restart the timeout or resend
// the request: in particular TB123 would initiate another registration scan.
String readPortraitReply(int timeout, List<int> Function(int) read) {
  final watch = Stopwatch()..start();
  final reply = <int>[];
  while (reply.length < 512) {
    final remaining = timeout - watch.elapsedMilliseconds;
    if (remaining <= 0) throw StateError('切割机回复超时');
    final chunk = read(remaining);
    if (chunk.isEmpty) throw StateError('切割机未回复');
    reply.addAll(chunk);
    final end = reply.indexOf(3);
    if (end < 0) continue;
    if (end != reply.length - 1 || reply.length > 512) {
      throw StateError('切割机回复异常，请检查是否有其他软件占用设备');
    }
    // Registration success contains leading spaces. Never trim the frame.
    return ascii.decode(reply.sublist(0, end));
  }
  throw StateError('切割机回复不完整');
}

String portraitMacUsb(CutJob? job) => using((arena) {
  final handle = arena<Pointer<Void>>();
  final result = _open(handle);
  if (result != 0 || handle.value == nullptr) {
    throw StateError(switch (result) {
      -101 => '未发现 Portrait 4，请检查电源和 USB 线',
      -102 => '请只连接一台 Portrait 4',
      -103 => '未找到 Portrait 4 双向 USB 接口',
      _ => '无法打开 Portrait 4（${_code(result)}），请退出 Silhouette Studio 并检查 USB 权限',
    });
  }
  try {
    return runPortrait(_MacUsb(handle.value), job);
  } finally {
    _close(handle.value);
  }
});
