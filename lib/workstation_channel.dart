import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'workstation_account.dart';

enum LinkState { online, polling, offline }

typedef PulseResult = ({Set<String>? renewed, List<AssignedResource>? items});

/// 每个已登录景区共用一个通道。仅业务心跳成功后才恢复长连接上报。
class WorkstationChannel {
  WorkstationChannel(
    this.account,
    this.site,
    this.sync,
    this.status, {
    this.onJobs,
    this.timeout = const Duration(seconds: 5),
  });

  final WorkstationAccount account;
  final String site;
  final void Function() sync;
  final void Function()? onJobs;
  final void Function(LinkState state) status;
  final Duration timeout;
  static const _protocol = 'lvpai.workstation.v1';
  static const _delays = [1, 2, 5, 10, 30, 60];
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
            if (frame['type'] == 'jobs') {
              if (_ready) onJobs?.call();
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

  void _lost({bool requestSync = true}) {
    if (_closed || _retry != null) return;
    final seconds = _delays[min(_attempt++, _delays.length - 1)];
    _retry = Timer(
      Duration(
        milliseconds: seconds * 900 + Random().nextInt(seconds * 100 + 1),
      ),
      () {
        _retry = null;
        unawaited(start());
      },
    );
    if (requestSync && _attempt == 1) sync();
  }

  void _drop(WebSocket ws, {bool requestSync = true}) {
    if (_socket != ws) return;
    _socket = null;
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
    Map<String, Object> body,
  ) async {
    final id = ++_sequence;
    final request = Completer<Map<String, dynamic>>();
    _pending[id] = request;
    try {
      ws.add(jsonEncode({'id': id, 'type': type, 'body': body}));
      return await request.future.timeout(timeout);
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
    final body = {'leases': leases};
    final ws = _socket;
    if (ws != null) {
      try {
        final sent = _version;
        final data = await _send(ws, 'pulse', {...body, 'version': ?sent});
        final result = _parse(data, sentVersion: sent);
        if (_socket == ws) {
          if (result.items != null) _version = data['version'] as String?;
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

  Future<void> report(Map<String, Object> body) async {
    final ws = _socket;
    if (ws != null && _ready) {
      try {
        final receipt = await _send(ws, 'report', body);
        if (receipt['accepted'] is! int || receipt['rejected'] != 0) {
          throw const WorkstationAccountError('部分设备未通过监控授权');
        }
        return;
      } on WorkstationAccountError {
        rethrow;
      } catch (_) {
        _drop(ws);
      }
    }
    if (!_closed) await account.reportRuntime(body);
  }

  void dispose() {
    _closed = true;
    if (_handshake?.isCompleted == false) _handshake!.complete(null);
    _retry?.cancel();
    final ws = _socket;
    if (ws != null) _drop(ws);
  }
}
