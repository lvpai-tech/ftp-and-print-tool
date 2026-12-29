import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win;

import 'portrait.dart';
import 'portrait_macos.dart';

// Enumerate active USBPRINT interfaces only. Never open a generic print queue.
String _portraitPath() => using((arena) {
  final list = DynamicLibrary.open('cfgmgr32.dll')
      .lookupFunction<
        Uint32 Function(
          Pointer<win.GUID>,
          Pointer<Utf16>,
          Pointer<Uint16>,
          Uint32,
          Uint32,
        ),
        int Function(
          Pointer<win.GUID>,
          Pointer<Utf16>,
          Pointer<Uint16>,
          int,
          int,
        )
      >('CM_Get_Device_Interface_ListW');
  final guid = arena<win.GUID>();
  guid.ref.setGUID('{28d78fad-5a12-11d1-ae5b-0000f803a8c2}');
  const capacity = 32768;
  final paths = arena<Uint16>(capacity);
  final code = list(guid, nullptr, paths, capacity, 0);
  if (code != 0) throw StateError('无法列出 USB 设备（CM $code）');
  final matches = <String>[];
  for (int i = 0; i < capacity && paths[i] != 0;) {
    final path = (paths + i).cast<Utf16>().toDartString();
    if (path.toUpperCase().startsWith(r'\\?\USB#VID_0B4D&PID_113F#')) {
      matches.add(path);
    }
    i += path.length + 1;
  }
  if (matches.isEmpty) throw StateError('未发现 Portrait 4，请检查电源和 USB 线');
  if (matches.length != 1) throw StateError('请只连接一台 Portrait 4');
  return matches.single;
});

class _Usb implements CutterPort {
  _Usb(this.handle);
  final win.HANDLE handle;

  String _transfer(String? outbound, int timeout) => using((arena) {
    final bytes = outbound == null ? null : ascii.encode(outbound);
    final length = bytes?.length ?? 128;
    final data = arena<Uint8>(length);
    final count = arena<Uint32>();
    final op = arena<win.OVERLAPPED>();
    final event = win.CreateEvent(null, true, false, null);
    if (!event.value.isValid) throw StateError('无法创建 USB 事件（${event.error}）');
    op.ref.hEvent = event.value;
    try {
      if (bytes != null) data.asTypedList(length).setAll(0, bytes);
      final start = bytes == null
          ? win.ReadFile(handle, data, length, count, op)
          : win.WriteFile(handle, data, length, count, op);
      if (!start.value && start.error != win.ERROR_IO_PENDING) {
        throw StateError('USB 传输失败（${start.error}）');
      }
      if (!start.value) {
        final result = win.GetOverlappedResultEx(
          handle,
          op,
          count,
          timeout,
          false,
        );
        if (!result.value) {
          // Drain the cancelled operation before releasing its native buffer.
          win.CancelIoEx(handle, op);
          win.GetOverlappedResult(handle, op, count, true);
          throw StateError('USB 通信超时或中断（${result.error}），请检查设备');
        }
      }
      if (bytes != null) {
        if (count.value != length) throw StateError('USB 指令未完整发送');
        return '';
      }
      if (count.value == 0) throw StateError('切割机未回复');
      return ascii.decode(data.asTypedList(count.value));
    } finally {
      win.CloseHandle(event.value);
    }
  });

  @override
  void send(String data) {
    _transfer(data, 4000);
  }

  @override
  String query(String data, {int timeout = 3000}) {
    send(data);
    final response = _transfer(null, timeout);
    if (!response.endsWith('\x03')) throw StateError('切割机回复不完整');
    return response.substring(0, response.length - 1);
  }
}

// Called in a worker isolate. Keep exclusive access through the entire job.
String portraitUsb(CutJob? job) => using((arena) {
  if (Platform.isMacOS) return portraitMacUsb(job);
  if (!Platform.isWindows) throw UnsupportedError('当前平台不支持 Portrait 4 USB');
  final file = win.CreateFile(
    win.PCWSTR(_portraitPath().toNativeUtf16(allocator: arena)),
    0xc0000000,
    const win.FILE_SHARE_MODE(0),
    null,
    win.OPEN_EXISTING,
    win.FILE_FLAG_OVERLAPPED,
    null,
  );
  if (!file.value.isValid) {
    throw StateError('无法打开 Portrait 4（${file.error}），请关闭占用设备的软件');
  }
  try {
    return runPortrait(_Usb(file.value), job);
  } finally {
    win.CloseHandle(file.value);
  }
});
