import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../manual_batch/card_decoder.dart';
import '../manual_batch/card_tail_recognizer.dart';
import 'pickup_card_detector.dart';

/// Prefer the barcode. Only an agreed printed mark on a detected card can be reported.
class AutomaticCardOcr {
  AutomaticCardOcr({
    Future<String?> Function(Uint8List, {required bool cardPhoto})? recognize,
    Future<bool> Function(Uint8List)? detectCardPhoto,
    DateTime Function()? clock,
  }) : _recognize = recognize ?? CardTailRecognizer.shared.recognizePrintedCard,
       _detectCardPhoto =
           detectCardPhoto ?? PickupCardDetector.shared.containsMarker,
       _clock = clock ?? DateTime.now;

  final Future<String?> Function(Uint8List, {required bool cardPhoto})
  _recognize;
  final Future<bool> Function(Uint8List) _detectCardPhoto;
  final DateTime Function() _clock;
  static const _delays = [30, 120, 300];
  DateTime? _retryAt;
  int _failures = 0;
  DateTime? _detectorRetryAt;
  int _detectorFailures = 0;

  Future<
    ({
      String? mark,
      bool unavailable,
      bool failed,
      bool? cardPhoto,
      bool detectorFailed,
    })
  >
  scan(
    File photo, {
    bool barcodeAlreadyReported = false,
    bool barcodeNotFound = false,
    bool scanOcr = true,
    bool? detectedCardPhoto,
  }) async {
    final snapshot = barcodeAlreadyReported ? null : await photo.readAsBytes();
    if (snapshot == null ||
        (!barcodeNotFound &&
            await decodeEndingBarcodeBytes(snapshot) != null)) {
      return (
        mark: null,
        unavailable: false,
        failed: false,
        cardPhoto: false,
        detectorFailed: false,
      );
    }
    bool? cardPhoto = detectedCardPhoto;
    var detectorFailed = false;
    final detectorRetryAt = _detectorRetryAt;
    if (cardPhoto == null &&
        (detectorRetryAt == null || !_clock().isBefore(detectorRetryAt))) {
      try {
        cardPhoto = await _detectCardPhoto(snapshot);
        _detectorRetryAt = null;
        _detectorFailures = 0;
      } catch (error) {
        _detectorRetryAt = _clock().add(
          Duration(seconds: _delays[min(_detectorFailures, 2)]),
        );
        _detectorFailures++;
        detectorFailed = true;
        debugPrint('自动收图卡照检测未完成 (${error.runtimeType})');
      }
    }
    final retryAt = _retryAt;
    final coolingDown = retryAt != null && _clock().isBefore(retryAt);
    if (!scanOcr || coolingDown) {
      return (
        mark: null,
        unavailable: coolingDown,
        failed: false,
        cardPhoto: cardPhoto,
        detectorFailed: detectorFailed,
      );
    }
    try {
      final mark = await _recognize(snapshot, cardPhoto: cardPhoto == true);
      _retryAt = null;
      _failures = 0;
      return (
        mark: mark,
        unavailable: false,
        failed: false,
        cardPhoto: cardPhoto,
        detectorFailed: detectorFailed,
      );
    } catch (error) {
      _retryAt = _clock().add(Duration(seconds: _delays[min(_failures, 2)]));
      _failures++;
      debugPrint('自动收图 OCR 未完成 (${error.runtimeType})');
      return (
        mark: null,
        unavailable: true,
        failed: true,
        cardPhoto: cardPhoto,
        detectorFailed: detectorFailed,
      );
    }
  }
}
