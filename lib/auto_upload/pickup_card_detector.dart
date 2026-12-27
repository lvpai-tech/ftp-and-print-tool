import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:image/image.dart' as img;

import '../manual_batch/card_decoder.dart' show orientCardPhoto;

const _size = 320;
const _plane = _size * _size;
const _points = 2100;
const _row = 7;
const _threshold = .30;

/// Matches the YOLOX-Nano export: EXIF orientation, top-left letterbox, BGR 0–255.
Float32List _input(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw const FormatException('卡照检测无法读取照片');
  final photo = orientCardPhoto(decoded);
  final scale = _size / math.max(photo.width, photo.height);
  final width = math.max(1, (photo.width * scale).floor());
  final height = math.max(1, (photo.height * scale).floor());
  final data = Float32List(3 * _plane)..fillRange(0, 3 * _plane, 114);
  for (var y = 0; y < height; y++) {
    final sourceY = ((y + .5) * photo.height / height - .5).clamp(
      0.0,
      photo.height - 1.0,
    );
    for (var x = 0; x < width; x++) {
      final sourceX = ((x + .5) * photo.width / width - .5).clamp(
        0.0,
        photo.width - 1.0,
      );
      final pixel = photo.getPixelInterpolate(
        sourceX,
        sourceY,
        interpolation: img.Interpolation.linear,
      );
      final offset = y * _size + x;
      data[offset] = pixel.b.toDouble();
      data[offset + _plane] = pixel.g.toDouble();
      data[offset + 2 * _plane] = pixel.r.toDouble();
    }
  }
  return data;
}

/// The last three columns are objectness, sun-code score and 1D barcode score.
@visibleForTesting
bool hasPickupCardMarker(List<num> values) {
  if (values.length != _points * _row) {
    throw StateError('卡照检测模型输出尺寸不匹配');
  }
  for (var i = 0; i < values.length; i += _row) {
    final score = values[i + 4] * math.max(values[i + 5], values[i + 6]);
    if (score >= _threshold) return true;
  }
  return false;
}

/// A card-photo observation, independent of decoding a pickup credential.
class PickupCardDetector {
  PickupCardDetector._();

  static final shared = PickupCardDetector._();
  static const _asset = 'assets/pickup-card-detector/yolox-nano.onnx';

  Future<OrtSession>? _session;

  Future<bool> containsMarker(Uint8List bytes) async {
    final data = await compute(_input, bytes);
    final pending = _session ??= OnnxRuntime().createSessionFromAsset(
      _asset,
      options: OrtSessionOptions(intraOpNumThreads: 1, interOpNumThreads: 1),
    );
    late final OrtSession session;
    try {
      session = await pending;
    } catch (_) {
      if (identical(_session, pending)) _session = null;
      rethrow;
    }
    final input = await OrtValue.fromList(data, [1, 3, _size, _size]);
    try {
      final outputs = await session.run({session.inputNames.single: input});
      try {
        final output = outputs.values.single;
        if (!listEquals(output.shape, const [1, _points, _row])) {
          throw StateError('卡照检测模型输出格式不匹配');
        }
        return hasPickupCardMarker(
          (await output.asFlattenedList()).cast<num>(),
        );
      } finally {
        for (final output in outputs.values) {
          await output.dispose();
        }
      }
    } finally {
      await input.dispose();
    }
  }
}
