import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// Fixed, read-only SNMPv1 request for the L8050's ifPhysAddress.1,
// hrPrinterStatus.1 and hrPrinterDetectedErrorState.1 (RFC 2790).
const _macOid = [43, 6, 1, 2, 1, 2, 2, 1, 6, 1];
const _statusOid = [43, 6, 1, 2, 1, 25, 3, 5, 1, 1, 1];
const _errorOid = [43, 6, 1, 2, 1, 25, 3, 5, 1, 2, 1];

List<int> _field(int tag, List<int> data) => [tag, data.length, ...data];

List<int> _binding(List<int> oid, List<int> value) =>
    _field(0x30, [..._field(6, oid), ...value]);

Uint8List _message(List<int> id, int type, List<int> bindings) =>
    Uint8List.fromList(
      _field(0x30, [
        ..._field(2, [0]),
        ..._field(4, 'public'.codeUnits),
        ..._field(type, [
          ..._field(2, id),
          ..._field(2, [0]),
          ..._field(2, [0]),
          ..._field(0x30, bindings),
        ]),
      ]),
    );

Uint8List epsonStatusRequest(List<int> id) => _message(id, 0xa0, [
  for (final oid in [_macOid, _statusOid, _errorOid]) ..._binding(oid, [5, 0]),
]);

// Only accept the exact short-form BER layout returned by this model.
// Rebuild the expected response with the observed status and 1–2 flag
// bytes so every tag, length, OID, request ID and device address is checked.
String epsonStatusResult(Uint8List packet, List<int> id, List<int> mac,
    {void Function(String)? diagnostic}) {
  for (final count in [1, 2]) {
    if (packet.length < count) continue;
    final flags = packet.sublist(packet.length - count);
    final errorBinding = _binding(_errorOid, _field(4, flags));
    final statusIndex = packet.length - errorBinding.length - 1;
    if (statusIndex < 0) continue;
    final status = packet[statusIndex];
    final expected = _message(id, 0xa2, [
      ..._binding(_macOid, _field(4, mac)),
      ..._binding(_statusOid, _field(2, [status])),
      ...errorBinding,
    ]);
    if (packet.length != expected.length ||
        expected.asMap().entries.any((e) => packet[e.key] != e.value)) {
      continue;
    }
    diagnostic?.call('status_${status}_flags_${flags.join('_')}');
    if (flags.first & 0x40 != 0 || (count == 2 && flags.last & 4 != 0)) {
      return 'PAPER_OUT';
    }
    if (flags.first & 4 != 0) return 'PAPER_JAM';
    if (flags.first & 2 != 0) return 'OFFLINE';
    if (flags.every((byte) => byte == 0)) {
      if (status == 3) return 'READY';
      if (status == 4) return 'PRINTING';
    }
    return 'NOT_READY';
  }
  diagnostic?.call('invalid_reply');
  return 'NOT_READY';
}

Future<String> readEpsonStatus(String ip, String mac,
    {void Function(String)? diagnostic}) async {
  final address = InternetAddress.tryParse(ip);
  if (address == null ||
      address.type != InternetAddressType.IPv4 ||
      address.isLoopback ||
      address.isMulticast ||
      address.rawAddress.first == 0 ||
      address.rawAddress.first >= 240 ||
      !RegExp(r'^[0-9A-Fa-f]{12}$').hasMatch(mac)) {
    diagnostic?.call('invalid_target');
    return 'NOT_READY';
  }
  final identity = [
    for (var i = 0; i < 12; i += 2)
      int.parse(mac.substring(i, i + 2), radix: 16),
  ];
  final random = Random.secure();
  final id = [
    1 + random.nextInt(127),
    for (var i = 0; i < 3; i++) random.nextInt(256),
  ];
  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  final timer = Timer(const Duration(seconds: 2), socket.close);
  try {
    socket.writeEventsEnabled = false;
    final request = epsonStatusRequest(id);
    if (socket.send(request, address, 161) != request.length) {
      diagnostic?.call('send_failed');
      return 'NOT_READY';
    }
    await for (final event in socket) {
      if (event != RawSocketEvent.read) continue;
      final packet = socket.receive();
      if (packet == null || packet.port != 161 || packet.address != address) {
        continue;
      }
      return epsonStatusResult(packet.data, id, identity, diagnostic: diagnostic);
    }
    diagnostic?.call('no_reply');
    return 'NOT_READY';
  } finally {
    timer.cancel();
    socket.close();
  }
}
