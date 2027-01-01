import 'dart:convert';
import 'dart:io';

final RegExp _semverPattern = RegExp(r'(\d+\.\d+\.\d+)');

class AppVersion {
  const AppVersion(this.major, this.minor, this.patch);

  final int major;
  final int minor;
  final int patch;

  String get text => '$major.$minor.$patch';

  int get code => major * 100 + minor * 10 + patch;

  static AppVersion? parse(String? value) {
    if (value == null) return null;
    final match = _semverPattern.firstMatch(value);
    if (match == null) return null;
    final parts = match.group(1)!.split('.').map(int.parse).toList();
    return AppVersion(parts[0], parts[1], parts[2]);
  }
}

class VersionCheckResult {
  VersionCheckResult({
    required this.errors,
    required this.repositoryFileCount,
    required this.workflowCount,
    required this.flutterVersion,
  });

  final List<String> errors;
  final int repositoryFileCount;
  final int workflowCount;
  final String? flutterVersion;

  bool get passed => errors.isEmpty;

  String get summary {
    final output = StringBuffer();
    if (passed) {
      output.writeln('版本一致性与密钥防误提交校验通过。');
      output.writeln(
        '版本真源：${_versionText ?? '未知'}，Flutter SDK：${flutterVersion ?? '未知'}，'
        '扫描仓库文件：$repositoryFileCount 个，工作流：$workflowCount 个。',
      );
      output.writeln('既有 buildKey.keystore 仅按路径名豁免，未读取文件内容。');
    } else {
      output.writeln('版本一致性与密钥防误提交校验失败。');
      for (final error in errors) {
        output.writeln('错误：$error');
      }
    }
    return output.toString().trimRight();
  }

  String? _versionText;

  void setVersionText(String value) => _versionText = value;
}

/// Checks the release version contract and the repository signing-key guard.
///
/// [repositoryFiles] is intended for isolated tests. When omitted, the list is
/// read from Git using both tracked and standard untracked files.
VersionCheckResult checkRepository(
  Directory root, {
  Iterable<String>? repositoryFiles,
}) {
  final errors = <String>[];
  final files =
      repositoryFiles?.toList(growable: false) ?? _gitFiles(root, errors);

  final pubspec = _readText(root, 'pubspec.yaml', errors);
  final appConfig = _readText(root, 'lib/config/app_config.dart', errors);
  final readme = _readText(root, 'README.md', errors);
  final fvmrc = _readText(root, '.fvmrc', errors);

  AppVersion? sourceVersion;
  if (pubspec != null) {
    final match = RegExp(
      r'^\s*version\s*:\s*([^\s#]+)',
      multiLine: true,
    ).firstMatch(pubspec);
    sourceVersion = AppVersion.parse(match?.group(1));
    if (sourceVersion == null) {
      errors.add('pubspec.yaml 未找到有效的 version: major.minor.patch。');
    }
  }

  String? flutterVersion;
  if (fvmrc != null) {
    try {
      final decoded = jsonDecode(fvmrc);
      final value = decoded is Map<String, dynamic> ? decoded['flutter'] : null;
      if (value is String && AppVersion.parse(value) != null) {
        flutterVersion = AppVersion.parse(value)!.text;
      } else {
        errors.add('.fvmrc 未找到有效的 flutter 版本。');
      }
    } on FormatException {
      errors.add('.fvmrc 不是有效的 JSON。');
    }
  }

  if (sourceVersion != null && appConfig != null) {
    final appVersionMatch = RegExp(
      r'''\bappVersion\s*=\s*['"](\d+\.\d+\.\d+)['"]''',
    ).firstMatch(appConfig);
    final appVersion = AppVersion.parse(appVersionMatch?.group(1));
    if (appVersion == null) {
      errors.add('lib/config/app_config.dart 未找到有效的 appVersion。');
    } else if (appVersion.text != sourceVersion.text) {
      errors.add(
        'lib/config/app_config.dart 的 appVersion=${appVersion.text}，'
        '应为 ${sourceVersion.text}。',
      );
    }

    final codeMatch = RegExp(
      r'''\bappVersionCode\s*=\s*['"]?(\d+)['"]?''',
    ).firstMatch(appConfig);
    final appVersionCode = int.tryParse(codeMatch?.group(1) ?? '');
    if (appVersionCode == null) {
      errors.add('lib/config/app_config.dart 未找到有效的 appVersionCode。');
    } else if (appVersionCode != sourceVersion.code) {
      errors.add(
        'lib/config/app_config.dart 的 appVersionCode=$appVersionCode，'
        '应为 ${sourceVersion.code}。',
      );
    }
  }

  if (sourceVersion != null && readme != null) {
    final badges = RegExp(
      r'Version[-_ ](\d+\.\d+\.\d+)',
      caseSensitive: false,
    ).allMatches(readme).map((match) => match.group(1)!).toList();
    if (badges.isEmpty) {
      errors.add('README.md 未找到 Version 版本标识。');
    } else if (badges.any((badge) => badge != sourceVersion!.text)) {
      errors.add(
        'README.md 的 Version 版本标识为 ${badges.join(', ')}，'
        '应与 ${sourceVersion.text} 一致。',
      );
    }
  }

  final workflowResult = _checkWorkflows(root, flutterVersion, errors);
  _checkSigningKeyNames(files, errors);

  final result = VersionCheckResult(
    errors: errors,
    repositoryFileCount: files.length,
    workflowCount: workflowResult.workflowCount,
    flutterVersion: flutterVersion,
  );
  if (sourceVersion != null) result.setVersionText(sourceVersion.text);
  return result;
}

String? _readText(Directory root, String relativePath, List<String> errors) {
  final file = File.fromUri(root.uri.resolve(relativePath));
  if (!file.existsSync()) {
    errors.add('$relativePath 不存在。');
    return null;
  }
  try {
    return file.readAsStringSync();
  } on FileSystemException catch (error) {
    errors.add('$relativePath 无法读取：${error.message}。');
    return null;
  }
}

List<String> _gitFiles(Directory root, List<String> errors) {
  final result = <String>[];
  for (final arguments in [
    ['ls-files'],
    ['ls-files', '--others', '--exclude-standard'],
  ]) {
    final process = Process.runSync('git', [
      '-C',
      root.path,
      ...arguments,
    ], runInShell: false);
    if (process.exitCode != 0) {
      errors.add('无法执行 git ${arguments.join(' ')}。');
      continue;
    }
    result.addAll(
      process.stdout
          .toString()
          .split(RegExp(r'\r?\n'))
          .map((path) => path.trim())
          .where((path) => path.isNotEmpty),
    );
  }
  return result.toSet().toList(growable: false);
}

({int workflowCount}) _checkWorkflows(
  Directory root,
  String? expectedFlutterVersion,
  List<String> errors,
) {
  final workflowDirectory = Directory.fromUri(
    root.uri.resolve('.github/workflows/'),
  );
  if (!workflowDirectory.existsSync()) {
    errors.add('.github/workflows 不存在，无法核对 Flutter SDK 版本。');
    return (workflowCount: 0);
  }
  final workflows = workflowDirectory.listSync().whereType<File>().where((
    file,
  ) {
    final name = file.path.toLowerCase();
    return name.endsWith('.yml') || name.endsWith('.yaml');
  }).toList()..sort((a, b) => a.path.compareTo(b.path));
  if (workflows.isEmpty) {
    errors.add('.github/workflows 未找到 yml/yaml 工作流。');
  }

  for (final workflow in workflows) {
    final relative = _relativePath(root, workflow);
    final content = workflow.readAsStringSync();
    final versions = <String>{};
    var usesFvmFile = false;
    var hasFlutterVersionSetting = false;

    for (final line in content.split(RegExp(r'\r?\n'))) {
      if (RegExp(
            r'flutter-version-file\s*:',
            caseSensitive: false,
          ).hasMatch(line) &&
          line.contains('.fvmrc')) {
        usesFvmFile = true;
        hasFlutterVersionSetting = true;
      }
      final setting = RegExp(
        r'flutter-version\s*:\s*(.+)',
        caseSensitive: false,
      ).firstMatch(line);
      if (setting == null) continue;
      hasFlutterVersionSetting = true;
      final value = setting.group(1)!;
      final direct = _semverPattern.firstMatch(value)?.group(1);
      if (direct != null) {
        versions.add(direct);
        continue;
      }
      final reference = RegExp(
        r'(?:env|vars|matrix|inputs)\.([A-Za-z0-9_.-]+)',
      ).firstMatch(value)?.group(1);
      if (reference != null) {
        final escaped = RegExp.escape(reference);
        final referencedValue = RegExp(
          '(?s)\\b$escaped\\b.{0,240}?${_semverPattern.pattern}',
        ).firstMatch(content);
        if (referencedValue != null) {
          versions.add(
            _semverPattern.firstMatch(referencedValue.group(0)!)!.group(1)!,
          );
        }
      }
    }

    if (!hasFlutterVersionSetting) continue;
    if (usesFvmFile) {
      if (expectedFlutterVersion == null) {
        errors.add('$relative 使用 .fvmrc，但 .fvmrc 版本无效。');
      }
    } else if (versions.isEmpty) {
      errors.add('$relative 的 Flutter 版本配置无法解析。');
    } else if (expectedFlutterVersion == null ||
        versions.any((version) => version != expectedFlutterVersion)) {
      errors.add(
        '$relative 的 Flutter 版本为 ${versions.join(', ')}，'
        '应与 .fvmrc 的 ${expectedFlutterVersion ?? '未知'} 一致。',
      );
    }
  }
  return (workflowCount: workflows.length);
}

String _relativePath(Directory root, File file) {
  final rootPath = root.absolute.path.endsWith(Platform.pathSeparator)
      ? root.absolute.path
      : '${root.absolute.path}${Platform.pathSeparator}';
  final absolute = file.absolute.path;
  return absolute.startsWith(rootPath)
      ? absolute
            .substring(rootPath.length)
            .replaceAll(Platform.pathSeparator, '/')
      : file.path;
}

void _checkSigningKeyNames(Iterable<String> files, List<String> errors) {
  final blocked = <String>[];
  for (final file in files) {
    final normalized = file.replaceAll('\\', '/');
    final lower = normalized.toLowerCase();
    if (normalized == 'buildKey.keystore') continue;
    if (lower.endsWith('.keystore') ||
        lower.endsWith('.jks') ||
        lower.endsWith('.p12') ||
        lower.endsWith('.pfx') ||
        lower.endsWith('.pem') ||
        lower.endsWith('/key.properties') ||
        lower == 'key.properties') {
      blocked.add(normalized);
    }
  }
  blocked.sort();
  for (final file in blocked) {
    errors.add('发现疑似签名密钥文件 $file，请移除或确认后再继续。');
  }
}

void main(List<String> arguments) {
  if (arguments.length > 1) {
    stderr.writeln('用法：dart run tool/check_version.dart [仓库根目录]');
    exitCode = 2;
    return;
  }
  final root = Directory(
    arguments.isEmpty ? Directory.current.path : arguments.single,
  );
  final result = checkRepository(root);
  final output = result.summary;
  (result.passed ? stdout : stderr).writeln(output);
  exitCode = result.passed ? 0 : 1;
}
