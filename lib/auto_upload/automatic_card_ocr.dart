import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../manual_batch/card_decoder.dart';
import '../manual_batch/card_tail_recognizer.dart';

/// Tries the normal barcode path first and keeps OCR findings local.
class AutomaticCardOcr {
  AutomaticCardOcr({
    Future<String?> Function(Uint8List)? recognize,
    DateTime Function()? clock,
  }) : _recognize = recognize ?? CardTailRecognizer.shared.recognizePrintedCard,
       _clock = clock ?? DateTime.now;

  final Future<String?> Function(Uint8List) _recognize;
  final DateTime Function() _clock;
  DateTime? _retryAt;
  int _failures = 0;

  Future<({String? mark, bool unavailable, bool failed})> scan(
    File photo, {
    bool barcodeAlreadyReported = false,
  }) async {
    if (barcodeAlreadyReported || await decodeEndingBarcode(photo) != null) {
      return (mark: null, unavailable: false, failed: false);
    }
    final retryAt = _retryAt;
    if (retryAt != null && _clock().isBefore(retryAt)) {
      return (mark: null, unavailable: true, failed: false);
    }
    final snapshot = await photo.readAsBytes();
    try {
      final mark = await _recognize(snapshot);
      _retryAt = null;
      _failures = 0;
      return (mark: mark, unavailable: false, failed: false);
    } catch (error) {
      const delays = [30, 120, 300];
      _retryAt = _clock().add(Duration(seconds: delays[min(_failures, 2)]));
      _failures++;
      debugPrint('自动收图 OCR 未完成 (${error.runtimeType})');
      return (mark: null, unavailable: true, failed: true);
    }
  }
}
