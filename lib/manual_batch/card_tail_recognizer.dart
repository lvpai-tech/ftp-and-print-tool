import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:image/image.dart' as img;

import '../photo_normalizer.dart';
import 'card_decoder.dart' show orientCardPhoto;
import 'printed_card_regions.dart';

const _height = 48;
const _model = 'assets/card-ocr/inference.onnx';
const _dictionary = 'assets/card-ocr/characters.json';

img.Image _decode(Uint8List bytes, String? sourcePath) {
  final photo = img.decodeImage(
    normalizeJpegPrimary(bytes, sourcePath: sourcePath),
  );
  if (photo == null) throw StateError('照片无法解码');
  return orientCardPhoto(photo);
}

/// Preview and inference both use the EXIF-oriented pixel coordinates.
(Uint8List, Size) cardTailPreview(Uint8List bytes, {String? sourcePath}) {
  final photo = _decode(bytes, sourcePath);
  final resized = photo.width <= 1000 && photo.height <= 1000
      ? photo
      : img.copyResize(
          photo,
          width: photo.width >= photo.height ? 1000 : null,
          height: photo.height > photo.width ? 1000 : null,
          interpolation: img.Interpolation.average,
        );
  return (
    img.encodeJpg(resized, quality: 92),
    Size(resized.width.toDouble(), resized.height.toDouble()),
  );
}

List<(Float32List, int)> _inputs((Uint8List, Rect?, String?) request) {
  final (bytes, selection, sourcePath) = request;
  final photo = _decode(bytes, sourcePath);
  if (selection != null) return [_input(photo, selection)];

  // The model reads one line. Scan overlapping bands at two scales so a
  // printed line surrounded by the rest of the photo can still be read.
  return [
    _input(photo, const Rect.fromLTRB(0, 0, 1, 1), capWidth: true),
    for (final left in [0.0, .2, .4])
      for (var row = 8; row >= 0; row--)
        if (photo.height * .2 >= 8 && photo.width * .6 >= 12)
          _input(photo, Rect.fromLTWH(left, row / 10, .6, .2), capWidth: true),
  ];
}

List<(Float32List, int)> _printedInputs((Uint8List, bool) request) {
  final (bytes, cardPhoto) = request;
  // The upload queue already prepared this immutable JPEG/PNG snapshot.
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return [];
  final photo = orientCardPhoto(decoded);
  return [
    if (cardPhoto)
      for (final line in printedTextRegions(photo))
        _input(
          photo,
          line.region,
          angle: line.angle,
          capWidth: true,
          pixelCenters: true,
        ),
    for (final region in printedCardRegions(photo))
      _input(photo, region, capWidth: true, pixelCenters: true),
  ];
}

List<(Float32List, int)> _retryInputs(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return [];
  final photo = enhancePrintedText(orientCardPhoto(decoded));
  return [
    for (final line in printedTextRegions(photo, extendPrefix: true))
      _input(
        photo,
        line.region,
        angle: line.angle,
        capWidth: true,
        pixelCenters: true,
      ),
  ];
}

(Float32List, int) _input(
  img.Image photo,
  Rect selection, {
  bool capWidth = false,
  bool pixelCenters = false,
  int angle = 0,
}) {
  final left = (selection.left * photo.width).floor();
  final top = (selection.top * photo.height).floor();
  final width = (selection.right * photo.width).ceil() - left;
  final height = (selection.bottom * photo.height).ceil() - top;
  final vertical = angle == 90 || angle == 270;
  final lineWidth = vertical ? height : width;
  final lineHeight = vertical ? width : height;
  if (lineWidth < 12 || lineHeight < 8) throw StateError('请框住完整尾号');
  final region = img.copyCrop(
    photo,
    x: left,
    y: top,
    width: width,
    height: height,
  );
  final crop = angle == 0 ? region : img.copyRotate(region, angle: angle);
  final naturalWidth = (lineWidth * _height / lineHeight).ceil();
  if (naturalWidth > 3200 && !capWidth) {
    throw StateError('选区过宽，请重新框选完整尾号');
  }
  final scaledWidth = math.min(naturalWidth, 3200);
  final resized = pixelCenters
      ? _resizePrintedLine(crop, scaledWidth)
      : img.copyResize(
          crop,
          width: scaledWidth,
          height: _height,
          interpolation: img.Interpolation.linear,
        );
  final paddedWidth = math.max(320, scaledWidth);
  final plane = _height * paddedWidth;
  final data = Float32List(3 * plane);
  for (final pixel in resized) {
    final index = pixel.y * paddedWidth + pixel.x;
    data[index] = pixel.bNormalized * 2 - 1;
    data[index + plane] = pixel.gNormalized * 2 - 1;
    data[index + 2 * plane] = pixel.rNormalized * 2 - 1;
  }
  return (data, paddedWidth);
}

img.Image _resizePrintedLine(img.Image crop, int width) {
  final result = img.Image(width: width, height: _height, numChannels: 3);
  for (final destination in result) {
    final x = ((destination.x + .5) * crop.width / width - .5)
        .clamp(0, crop.width - 1)
        .toDouble();
    final y = ((destination.y + .5) * crop.height / _height - .5)
        .clamp(0, crop.height - 1)
        .toDouble();
    final source = crop.getPixelInterpolate(
      x,
      y,
      interpolation: img.Interpolation.linear,
    );
    destination.set(source);
  }
  return result;
}

/// Greedy CTC over the original vocabulary, then validate the complete string.
String? decodeCardTail(
  List<num> scores,
  List<String> labels, {
  bool wholeImage = false,
}) {
  final candidate = _decodeLine(scores, labels);
  if (candidate == null) return null;
  final pattern = wholeImage
      ? RegExp(r'^(?:[A-Z]{1,10}-)?([0-9]{6})$')
      : RegExp(r'^([0-9]{6})$');
  return pattern.firstMatch(candidate)?.group(1);
}

String? _decodeLine(List<num> scores, List<String> labels) {
  final classes = labels.length;
  if (classes < 2 || scores.isEmpty || scores.length % classes != 0) {
    throw StateError('尾号模型输出尺寸不匹配');
  }
  final text = StringBuffer();
  var previous = 0;
  for (var offset = 0; offset < scores.length; offset += classes) {
    var best = 0;
    for (var index = 1; index < classes; index++) {
      if (scores[offset + index] > scores[offset + best]) best = index;
    }
    if (best != 0 && best != previous) {
      final confidence = scores[offset + best];
      if (!confidence.isFinite || confidence < 0.8) return null;
      text.write(labels[best]);
    }
    previous = best;
  }
  return text.toString();
}

class CardTailRecognizer {
  static final shared = CardTailRecognizer._();
  CardTailRecognizer._();

  OrtSession? _session;
  List<String>? _labels;
  Completer<void>? _scanInProgress;
  static final _printedMark = RegExp(r'^[A-Z]{1,10}-[0-9]{6}$');
  static const ambiguousPrintedMark = 'AMBIGUOUS';

  Future<String?> recognize(
    Uint8List bytes,
    Rect? selection, {
    String? sourcePath,
  }) async {
    if (_scanInProgress != null) throw StateError('上一张照片仍在识别，请稍后重试');
    final finished = _scanInProgress = Completer<void>();
    try {
      final inputs = await compute(_inputs, (bytes, selection, sourcePath));
      String? candidate;
      final pattern = selection == null
          ? RegExp(r'^(?:[A-Z]{1,10}-)?([0-9]{6})$')
          : RegExp(r'^([0-9]{6})$');
      for (final input in inputs) {
        final text = await _readLine(input);
        final tail = text == null ? null : pattern.firstMatch(text)?.group(1);
        if (tail != null) {
          if (candidate != null && candidate != tail) return null;
          candidate = tail;
        }
      }
      return candidate;
    } finally {
      _scanInProgress = null;
      finished.complete();
    }
  }

  /// 相邻选区可能漏掉前缀中的字母。只保留实际读到的最长印刷号，
  /// 由服务端核验制卡前缀和景区内尾号唯一性。
  static String? resolvePrintedMark(Iterable<String?> readings) {
    final marks = <String>[];
    for (final reading in readings) {
      final mark = reading?.toUpperCase();
      if (mark == null || !_printedMark.hasMatch(mark)) continue;
      marks.add(mark);
    }
    if (marks.length < 2) return null;
    final longest = marks.reduce((a, b) => a.length >= b.length ? a : b);
    final prefix = longest.split('-').first;
    final suffix = longest.substring(prefix.length);
    for (final mark in marks) {
      if (!mark.endsWith(suffix)) return ambiguousPrintedMark;
      var next = 0;
      for (final letter in mark.split('-').first.split('')) {
        final index = prefix.indexOf(letter, next);
        if (index < 0) return ambiguousPrintedMark;
        next = index + 1;
      }
    }
    return longest;
  }

  static Future<String?> resolveWithRetry(
    List<String?> first, {
    required bool cardPhoto,
    required Future<List<String?>> Function() retry,
  }) async {
    final mark = resolvePrintedMark(first);
    if (!cardPhoto || mark != null) return mark;
    // Require two agreeing crops in the enhanced pass itself. An earlier
    // conflicting reading still blocks automatic assignment.
    final second = await retry();
    final combined = resolvePrintedMark([...first, ...second]);
    if (combined == ambiguousPrintedMark) return combined;
    return resolvePrintedMark(second) == null ? null : combined;
  }

  Future<String?> recognizePrintedCard(
    Uint8List bytes, {
    bool cardPhoto = false,
  }) async {
    final inputs = await compute(_printedInputs, (bytes, cardPhoto));
    if (inputs.isEmpty && !cardPhoto) return null;
    while (true) {
      final active = _scanInProgress;
      if (active == null) break;
      await active.future;
    }
    final finished = _scanInProgress = Completer<void>();
    try {
      return await resolveWithRetry(
        [for (final input in inputs) await _readLine(input)],
        cardPhoto: cardPhoto,
        retry: () async => [
          for (final input in await compute(_retryInputs, bytes))
            await _readLine(input),
        ],
      );
    } finally {
      _scanInProgress = null;
      finished.complete();
    }
  }

  Future<String?> _readLine((Float32List, int) line) async {
    final labels = _labels ??= List<String>.from(
      jsonDecode(await rootBundle.loadString(_dictionary)) as List,
    );
    final session = _session ??= await OnnxRuntime().createSessionFromAsset(
      _model,
      options: OrtSessionOptions(intraOpNumThreads: 1, interOpNumThreads: 1),
    );
    final (data, width) = line;
    final input = await OrtValue.fromList(data, [1, 3, _height, width]);
    try {
      final outputs = await session.run({session.inputNames.single: input});
      try {
        final output = outputs.values.single;
        if (output.shape.length != 3 ||
            output.shape.first != 1 ||
            output.shape.last != labels.length) {
          throw StateError('取片卡 OCR 模型输出格式不匹配');
        }
        return _decodeLine(
          (await output.asFlattenedList()).cast<num>(),
          labels,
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
