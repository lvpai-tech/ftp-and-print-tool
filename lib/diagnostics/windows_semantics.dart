import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';

/// A Windows hot restart replaces Dart's node IDs but retains the native AX
/// bridge. Send a childless root before the first frame can reuse old IDs.
bool resetWindowsSemantics() {
  if (!kDebugMode || !Platform.isWindows) return false;
  final dispatcher = ui.PlatformDispatcher.instance;
  final view = dispatcher.implicitView;
  if (!dispatcher.semanticsEnabled ||
      view == null ||
      view.physicalSize.isEmpty) {
    return false;
  }

  final owner = SemanticsOwner(onSemanticsUpdate: view.updateSemantics);
  try {
    SemanticsNode.root(owner: owner).rect = ui.Offset.zero & view.physicalSize;
    owner.sendSemanticsUpdate();
    return true;
  } finally {
    owner.dispose();
  }
}
