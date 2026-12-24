import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import 'macos_system_service.dart';

/// 跨平台目录选择与文件导出统一入口。
///
/// macOS 直接使用原生 `MacOSPlatformBridge`（`NSOpenPanel` / `NSSavePanel`），
/// 规避 `file_picker` 12.x 与 `file_picker_darwin` 1.x 的方法名不匹配、
/// 免沙盒权限误判以及保存面板未落盘字节的问题；其他平台继续走 `file_picker`。
class PlatformFileDialog {
  const PlatformFileDialog._();

  static Future<String?> pickDirectory({String? dialogTitle}) {
    if (MacosSystemService.isMacOS) {
      return MacosSystemService.pickDirectory(title: dialogTitle);
    }
    return FilePicker.getDirectoryPath(dialogTitle: dialogTitle);
  }

  static Future<String?> saveFile({
    required String fileName,
    required Uint8List bytes,
    String mimeType = 'application/octet-stream',
    String? dialogTitle,
  }) async {
    if (MacosSystemService.isMacOS) {
      return MacosSystemService.saveFile(
        fileName: fileName,
        bytes: bytes,
        title: dialogTitle,
      );
    }
    final uri = await FilePicker.saveFile(
      fileName: fileName,
      bytes: bytes,
      mimeType: mimeType,
      dialogTitle: dialogTitle,
    );
    return uri?.toString();
  }
}
