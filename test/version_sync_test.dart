import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tool/check_version.dart';

void main() {
  test('当前仓库通过版本真源与密钥防误提交校验', () {
    final result = checkRepository(Directory.current);
    expect(result.passed, isTrue, reason: result.summary);
  });

  test('临时 README 版本错配会被拦截', () {
    final fixture = _createFixture();
    try {
      File.fromUri(fixture.uri.resolve('README.md')).writeAsStringSync(
        _fixtureReadme.replaceFirst('Version-5.0.0', 'Version-4.0.0'),
      );
      final result = checkRepository(fixture, repositoryFiles: _fixtureFiles);
      expect(result.passed, isFalse);
      expect(result.errors.join('\n'), contains('README.md'));
    } finally {
      fixture.deleteSync(recursive: true);
    }
  });

  test('既有 buildKey.keystore 豁免，新签名文件会被拦截', () {
    final fixture = _createFixture();
    try {
      final exempt = checkRepository(fixture, repositoryFiles: _fixtureFiles);
      expect(exempt.passed, isTrue, reason: exempt.summary);

      final newKey = File.fromUri(
        fixture.uri.resolve('release/new-signing.keystore'),
      );
      newKey.parent.createSync(recursive: true);
      newKey.writeAsStringSync('fixture');
      final result = checkRepository(
        fixture,
        repositoryFiles: [..._fixtureFiles, 'release/new-signing.keystore'],
      );
      expect(result.passed, isFalse);
      expect(result.errors.join('\n'), contains('new-signing.keystore'));
      expect(result.errors.join('\n'), isNot(contains('buildKey.keystore')));
    } finally {
      fixture.deleteSync(recursive: true);
    }
  });
}

const _fixtureFiles = <String>[
  'pubspec.yaml',
  'lib/config/app_config.dart',
  'README.md',
  '.fvmrc',
  '.github/workflows/flutter-ci.yml',
  'buildKey.keystore',
];

const _fixtureReadme =
    '<img src="https://img.shields.io/badge/Version-5.0.0-4CAF50" />';

Directory _createFixture() {
  final root = Directory.systemTemp.createTempSync('ka_music_version_test_');
  Directory.fromUri(
    root.uri.resolve('lib/config/'),
  ).createSync(recursive: true);
  Directory.fromUri(
    root.uri.resolve('.github/workflows/'),
  ).createSync(recursive: true);
  File.fromUri(
    root.uri.resolve('pubspec.yaml'),
  ).writeAsStringSync('name: fixture\nversion: 5.0.0\n');
  File.fromUri(
    root.uri.resolve('lib/config/app_config.dart'),
  ).writeAsStringSync(
    "const appVersion = '5.0.0';\nconst appVersionCode = '500';\n",
  );
  File.fromUri(root.uri.resolve('README.md')).writeAsStringSync(_fixtureReadme);
  File.fromUri(
    root.uri.resolve('.fvmrc'),
  ).writeAsStringSync('{"flutter":"3.47.2"}\n');
  File.fromUri(
    root.uri.resolve('.github/workflows/flutter-ci.yml'),
  ).writeAsStringSync("flutter-version: '3.47.2'\n");
  return root;
}
