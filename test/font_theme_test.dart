import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/ui/app_theme.dart';

void main() {
  test('浅色与深色主题的文本样式统一使用内置 HarmonyOS Sans SC', () {
    for (final theme in [AppTheme.light(), AppTheme.dark()]) {
      for (final style in [
        theme.textTheme.bodySmall,
        theme.textTheme.bodyMedium,
        theme.textTheme.bodyLarge,
        theme.textTheme.labelMedium,
        theme.textTheme.labelLarge,
        theme.textTheme.titleSmall,
        theme.textTheme.titleMedium,
        theme.textTheme.titleLarge,
        theme.textTheme.headlineSmall,
        theme.textTheme.headlineMedium,
        theme.textTheme.displaySmall,
        theme.textTheme.displayLarge,
        theme.primaryTextTheme.bodyMedium,
        theme.primaryTextTheme.titleMedium,
      ]) {
        expect(style?.fontFamily, AppTheme.fontFamily);
      }
    }
  });
}
