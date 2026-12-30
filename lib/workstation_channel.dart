import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'workstation_account.dart';

enum LinkState { online, polling, offline }

typedef PulseResult = ({Set<String>? renewed, List<AssignedResource>? items});

/// 断线后按 1–14、5–30、15–60 秒独立取样。只在业务心跳成功后重置。
Duration workstationRetryDelay(int attempt, int Function(int) jitter) {
  final (base, width) = switch (attempt) {
    0 => (1000, 13000),
    1 => (5000, 25000),
    _ => (15000, 45000),
  };
  return Duration(milliseconds: base + jitter(width + 1));
}

/// 每个已登录景区共用一个通道。仅业务心跳成功后才恢复长连接上报。
class WorkstationChannel {
  WorkstationChannel(
    this.account,
    this.site,
    this.sync,
    this.status, {
    this.onJobs,
    this.onResume,
    this.uploadsOnly = false,
    this.timeout = const Duration(seconds: 5),
    int Function(int)? jitter,
  }) : _jitter = jitter ?? Random().nextInt;

  final WorkstationAccount account;
  final String site;
  final void Function() sync;
  final void Function()? onJobs;
  final Future<String> Function(String queue, String pauseId, bool Function() current)? onResume;
  bool _takingResume = false;
  String? _printerScope;
  bool _supportsProgress = false;
  final _receipts = <String, String?>{};
  Future<void>? _sendingReceipt;
  final void Function(LinkState state) status;
  final Duration timeout;
  final bool uploadsOnly;
  static const _protocol = 'lvpai.workstation.v1';
  final int Function(int) _jitter;
  final _lastPulse = Stopwatch();
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  WebSocket? _socket;
  String? _version;
  Timer? _retry;
  Completer<WebSocket?>? _handshake;
  int _attempt = 0, _sequence = 0;
  bool _closed = false, _ready = false, _connecting = false;
  bool get ready => _ready;

  void invalidateAssignments() => _version = null;

  Future<void> start() async {
    if (_closed || _connecting || _socket != null) return;
    final origin = account.origin;
    final token = account.token;
    if (origin == null || token == null) return;
    _connecting = true;
    try {
      final uri = origin.replace(
        scheme: origin.scheme == 'https' ? 'wss' : 'ws',
        path: '/api/operation/workstation-session/stream',
        queryParameters: {'scenicId': site},
      );
      final handshake = _handshake = Completer<WebSocket?>();
      unawaited(
        WebSocket.connect(
          uri.toString(),
          protocols: [_protocol],
          headers: {HttpHeaders.authorizationHeader: 'Bearer $token'},
        ).then<void>(
          (socket) {
            if (handshake.isCompleted) {
              unawaited(socket.close());
            } else {
              handshake.complete(socket);
            }
          },
          onError: (_) {
            if (!handshake.isCompleted) handshake.complete(null);
          },
        ),
      );
      final ws = await handshake.future.timeout(
        timeout,
        onTimeout: () {
          handshake.complete(null);
          return null;
        },
      );
      if (ws == null) {
        _lost();
        return;
      }
      if (_closed || account.token != token || ws.protocol != _protocol) {
        unawaited(ws.close());
        if (!_closed) _lost();
        return;
      }
      _socket = ws;
      ws.listen(
        (event) {
          if (_socket != ws) return;
          try {
            final frame = jsonDecode(event as String) as Map<String, dynamic>;
            if (frame['type'] == 'resumePending') {
              if (_ready && !uploadsOnly && onResume != null && !_takingResume) {
                unawaited(_takeResume(ws));
              }
              return;
            }
            if (frame['type'] == 'jobs') {
              if (_ready && !uploadsOnly) onJobs?.call();
              return;
            }
            if (frame['type'] == 'changed') {
              _version = null;
              sync();
              return;
            }
            if (frame['error'] == 'report_rejected') {
              _pending
                  .remove(frame['id'])
                  ?.completeError(const WorkstationAccountError('设备状态上报未获确认'));
              return;
            }
            final data = frame['data'] as Map<String, dynamic>;
            _pending.remove(frame['id'])?.complete(data);
          } catch (_) {
            _drop(ws);
          }
        },
        onError: (_) => _drop(ws),
        onDone: () => _drop(ws),
      );
      sync();
    } catch (_) {
      if (!_closed) _lost();
    } finally {
      _connecting = false;
      _handshake = null;
    }
  }

  // 仅在原打印工作台通过上报鉴权后补传结果。回执丢失不重做恢复动作。
  Future<void> _flushReceipt(WebSocket ws, String scope) async {
    while (_sendingReceipt != null) {
      await _sendingReceipt;
    }
    if (_socket != ws || _printerScope != scope || _closed) return;
    final sending = _sendReceipt(ws, scope);
    _sendingReceipt = sending;
    try {
      await sending;
    } finally {
      _sendingReceipt = null;
    }
  }

  Future<void> _sendReceipt(WebSocket ws, String scope) async {
    if (!_receipts.containsKey(scope)) {
      _receipts[scope] = await account.readPrintReceipt(scope);
    }
    final pending = _receipts[scope];
    if (pending == null || _socket != ws || _printerScope != scope) return;
    final response = await _send(ws, 'resumeAck',
        Map<String, Object>.from(jsonDecode(pending) as Map));
    // 已经处理过的回执也会得到明确答复，连接中断或超时则保留。
    if (response['accepted'] is bool && _receipts[scope] == pending) {
      await account.storePrintReceipt(scope, null);
      _receipts[scope] = null;
    }
  }

  Future<void> _takeResume(WebSocket ws) async {
    final scope = _printerScope;
    if (scope == null) return;
    _takingResume = true;
    final timer = Stopwatch()..start();
    final token = account.token;
    try {
      await _flushReceipt(ws, scope);
      if (_receipts[scope] != null || _socket != ws || _printerScope != scope) return;
      final command = await _send(ws, 'resumeTake', {});
      final id = command['id'];
      final proof = command['receipt'];
      if (id is! String || proof is! String) return;
      final ttl = command['remainingMs'] as int;
      bool current() => !_closed && _ready && _socket == ws && token == account.token &&
          _printerScope == scope && timer.elapsedMilliseconds < ttl;
      var result = 'STALE';
      if (current()) {
        try {
          result = await onResume!(command['queue'] as String,
              command['pauseId'] as String, current);
        } catch (_) {
          result = 'FAILED';
        }
      }
      final payload = jsonEncode({'id': id, 'receipt': proof, 'result': result});
      _receipts[scope] = payload;
      try {
        await account.storePrintReceipt(scope, payload);
      } catch (_) {
        // 凭据存储故障时仍保留内存副本并尝试即时回传。
      }
      await _flushReceipt(ws, scope);
    } catch (_) {
      // 发送结果不明时不重放，服务端等待原回执或超时。
    } finally {
      _takingResume = false;
    }
  }

  void _lost({bool requestSync = true}) {
    if (_closed || _retry != null) return;
    final delay = workstationRetryDelay(_attempt++, _jitter);
    _retry = Timer(delay, () {
      _retry = null;
      unawaited(start());
    });
    // 只错开握手。常规续租由工作台独立驱动，不等重连，未确认或久未续租时立即补一次。
    if (requestSync && _attempt == 1) {
      if (!_lastPulse.isRunning || _lastPulse.elapsed.inSeconds >= 30) {
        sync();
      } else {
        status(LinkState.polling);
      }
    }
  }

  void _drop(WebSocket ws, {bool requestSync = true}) {
    if (_socket != ws) return;
    _socket = null;
    _supportsProgress = false;
    _printerScope = null;
    _version = null;
    _ready = false;
    for (final request in _pending.values) {
      request.completeError(const SocketException('工作台连接已断开'));
    }
    _pending.clear();
    unawaited(ws.close());
    _lost(requestSync: requestSync);
  }

  Future<Map<String, dynamic>> _send(
    WebSocket ws,
    String type,
    Map<String, Object> body, {
    Duration? deadline,
  }) async {
    final id = ++_sequence;
    final request = Completer<Map<String, dynamic>>();
    _pending[id] = request;
    try {
      ws.add(jsonEncode({'id': id, 'type': type, 'body': body}));
      return await request.future.timeout(deadline ?? timeout);
    } finally {
      _pending.remove(id);
    }
  }

  PulseResult _parse(Map<String, dynamic> data, {String? sentVersion}) {
    final renewed = (data['renewed'] as List).cast<String>().toSet();
    if (data['changed'] == false) {
      if (sentVersion == null || data['version'] != sentVersion) {
        throw const FormatException('拍摄点分配版本不一致');
      }
      return (renewed: renewed, items: null);
    }
    final items = (data['items'] as List)
        .map((row) => AssignedResource(site, row as Map))
        .toList();
    return (renewed: renewed, items: items);
  }

  Future<PulseResult> pulse(List<Map<String, String>> leases) async {
    final body = {'leases': leases, if (uploadsOnly) 'uploadsOnly': true};
    final ws = _socket;
    if (ws != null) {
      try {
        final sent = _version;
        final data = await _send(ws, 'pulse', {...body, 'version': ?sent});
        final result = _parse(data, sentVersion: sent);
        if (_socket == ws) {
          if (result.items != null) {
            _version = data['version'] as String?;
            _supportsProgress = data['printProgress'] == true;
          }
          _lastPulse
            ..reset()
            ..start();
          _attempt = 0;
          _ready = true;
          status(LinkState.online);
          return result;
        }
      } catch (_) {
        _drop(ws, requestSync: false);
      }
    }
    if (_closed) throw const SocketException('工作台已退出');
    try {
      PulseResult result;
      try {
        result = _parse(await account.pulse(site, body).timeout(timeout));
      } on WorkstationAccountError catch (error) {
        if (!error.notFound) rethrow;
        // 旧版没有批量接口。只读取分配，交由调用方逐一续期。
        result = (
          renewed: null,
          items: await account.assignments(site).timeout(timeout),
        );
      }
      if (!_closed) status(LinkState.polling);
      return result;
    } catch (_) {
      if (!_closed) status(LinkState.offline);
      rethrow;
    }
  }

  String _scope(String token) => sha256
      .convert(utf8.encode(jsonEncode([account.origin?.origin, site, token])))
      .toString();

  /// 仅使用同源且已绑定当前打印设备的连接。超时只清除此帧，不打断心跳。
  Future<bool> printProgress(
    String origin,
    String token,
    String jobId,
    int attempt,
    int count,
  ) async {
    final ws = _socket;
    if (ws == null || !_ready || !_supportsProgress || uploadsOnly ||
        origin != account.origin?.origin || _printerScope != _scope(token)) {
      return false;
    }
    final ack = await _send(ws, 'printProgress', {
      'token': token,
      'jobId': jobId,
      'attempt': attempt,
      'completedSheets': count,
    }, deadline: const Duration(seconds: 2));
    return ack['accepted'] == true &&
        ack['jobId'] == jobId &&
        ack['attempt'] == attempt &&
        ack['completedSheets'] == count;
  }

  Future<void> report(Map<String, Object> body) async {
    final ws = _socket;
    if (ws != null && _ready) {
      try {
        final printer = (body['print'] as Map?)?['token'];
        final scope = !uploadsOnly && onResume != null && printer is String &&
                body['stopped'] != true && (body['host'] as Map?)?['mode'] != 'PAUSED'
            ? _scope(printer)
            : null;
        _printerScope = scope;
        final receipt = await _send(ws, 'report', body);
        if (receipt['accepted'] is! int || receipt['rejected'] != 0) {
          _printerScope = null;
          throw const WorkstationAccountError('部分设备未通过监控授权');
        }
        if (scope != null && !_takingResume) {
          unawaited(_flushReceipt(ws, scope).catchError((_) {
            // 下次成功上报后再传，不能让回执故障阻断设备监控。
          }));
        }
        return;
      } on WorkstationAccountError {
        rethrow;
      } catch (_) {
        _drop(ws);
      }
    }
    if (_closed) throw const SocketException('工作台已退出');
    await account.reportRuntime(body);
  }

  void dispose() {
    _closed = true;
    if (_handshake?.isCompleted == false) _handshake!.complete(null);
    _retry?.cancel();
    final ws = _socket;
    if (ws != null) _drop(ws);
  }
}
