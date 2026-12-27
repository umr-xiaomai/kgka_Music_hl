import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 只替换平台提供的路径，导入标记仍由真实文件系统读写。
void useImportDirectory(Directory root) {
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'getApplicationSupportDirectory') return root.path;
    throw MissingPluginException(call.method);
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}
