import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design_tokens.dart';

/// KA Music 的全局视觉基线。
///
/// 结构跟随 Levyra Deepsound 的留白与层级，控件采用 BitChord 的
/// 中性底色、胶囊分段、细描边和克制圆角。主题只提供视觉 token，
/// 页面功能与导航关系仍由各自页面负责。
class AppTheme {
  static const blue = Color(0xFF2B6DE5);
  static const musicRed = Color(0xFFFF2D55);
  static const _lightAccent = Color(0xFF2B6DE5);
  static const _darkAccent = Color(0xFFB7CEFF);

  /// 全局界面字体：随应用打包，避免各平台系统字体回退造成字形与字重不一致。
  static const fontFamily = 'HarmonyOS Sans SC';

  static ThemeData light({
    Color? seedColor,
    bool transparentBackground = false,
  }) {
    return _theme(
      Brightness.light,
      seedColor: seedColor ?? _lightAccent,
      transparentBackground: transparentBackground,
    );
  }

  static ThemeData dark({
    Color? seedColor,
    bool transparentBackground = false,
  }) {
    return _theme(
      Brightness.dark,
      seedColor: seedColor ?? _darkAccent,
      transparentBackground: transparentBackground,
    );
  }

  static ThemeData _theme(
    Brightness brightness, {
    Color seedColor = _lightAccent,
    bool transparentBackground = false,
  }) {
    final isDark = brightness == Brightness.dark;
    final generatedScheme = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: brightness,
    );
    final effectivePrimary = isDark
        ? Color.lerp(seedColor, Colors.white, .28)!
        : seedColor;
    final scheme = generatedScheme.copyWith(
      primary: effectivePrimary,
      onPrimary: isDark ? const Color(0xFF071022) : Colors.white,
      primaryContainer: isDark
          ? Color.lerp(seedColor, Colors.black, .55)!
          : Color.lerp(seedColor, Colors.white, .82)!,
      onPrimaryContainer: isDark
          ? Color.lerp(seedColor, Colors.white, .86)!
          : Color.lerp(seedColor, Colors.black, .68)!,
      secondary: generatedScheme.secondary,
      onSecondary: generatedScheme.onSecondary,
      tertiary: isDark ? const Color(0xFF9ED7B2) : const Color(0xFF287A4B),
      error: isDark ? const Color(0xFFFF8191) : const Color(0xFFD9455F),
      surface: isDark ? const Color(0xFF0D0D0F) : Colors.white,
      onSurface: isDark ? Colors.white : const Color(0xFF111216),
      onSurfaceVariant: isDark
          ? const Color(0xFF96969E)
          : const Color(0xFF6F7178),
      surfaceContainerLowest: isDark
          ? const Color(0xFF050506)
          : const Color(0xFFF7F8FA),
      surfaceContainerLow: isDark
          ? const Color(0xFF111113)
          : const Color(0xFFF0F2F5),
      surfaceContainer: isDark
          ? const Color(0xFF151517)
          : const Color(0xFFE9ECF1),
      surfaceContainerHigh: isDark
          ? const Color(0xFF1B1B1E)
          : const Color(0xFFE3E7ED),
      surfaceContainerHighest: isDark
          ? const Color(0xFF232327)
          : const Color(0xFFDCE2EA),
      outline: isDark ? const Color(0xFF52545C) : const Color(0xFFBFC5CF),
      outlineVariant: isDark
          ? const Color(0xFF2B2C31)
          : const Color(0xFFE3E7ED),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: isDark
          ? const Color(0xFFF5F6F8)
          : const Color(0xFF111216),
      onInverseSurface: isDark ? const Color(0xFF111216) : Colors.white,
      inversePrimary: isDark ? seedColor : _darkAccent,
    );

    final base = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: transparentBackground
          ? Colors.transparent
          : (isDark ? const Color(0xFF050506) : const Color(0xFFF7F8FA)),
      canvasColor: scheme.surfaceContainerLowest,
      shadowColor: Colors.black.withValues(alpha: isDark ? .42 : .12),
      dividerColor: scheme.outlineVariant,
      splashFactory: InkSparkle.splashFactory,
    );

    final textTheme = base.textTheme
        .copyWith(
          labelSmall: const TextStyle(
            fontSize: 10,
            height: 1.2,
            fontWeight: FontWeight.w600,
          ),
          bodySmall: const TextStyle(fontSize: 12, height: 1.4),
          labelMedium: const TextStyle(
            fontSize: 12,
            height: 1.35,
            fontWeight: FontWeight.w600,
          ),
          bodyMedium: const TextStyle(fontSize: 14, height: 1.45),
          labelLarge: const TextStyle(
            fontSize: 14,
            height: 1.4,
            fontWeight: FontWeight.w700,
          ),
          bodyLarge: const TextStyle(fontSize: 16, height: 1.45),
          titleSmall: const TextStyle(
            fontSize: 15,
            height: 1.35,
            fontWeight: FontWeight.w700,
          ),
          titleMedium: const TextStyle(
            fontSize: 18,
            height: 1.35,
            fontWeight: FontWeight.w700,
          ),
          titleLarge: const TextStyle(
            fontSize: 21,
            height: 1.3,
            fontWeight: FontWeight.w800,
          ),
          headlineSmall: const TextStyle(
            fontSize: 24,
            height: 1.2,
            fontWeight: FontWeight.w800,
          ),
          headlineMedium: const TextStyle(
            fontSize: 30,
            height: 1.14,
            fontWeight: FontWeight.w800,
          ),
          displaySmall: const TextStyle(
            fontSize: 34,
            height: 1.08,
            fontWeight: FontWeight.w800,
          ),
        )
        .apply(
          bodyColor: scheme.onSurface,
          displayColor: scheme.onSurface,
          fontFamily: fontFamily,
        );

    return base.copyWith(
      textTheme: textTheme,
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        foregroundColor: scheme.onSurface,
        titleSpacing: 20,
        titleTextStyle: textTheme.titleLarge?.copyWith(
          color: scheme.onSurface,
          fontWeight: FontWeight.w800,
        ),
        iconTheme: IconThemeData(color: scheme.onSurface, size: 22),
        systemOverlayStyle: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
          statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
          systemNavigationBarColor: isDark
              ? const Color(0xFF050506)
              : const Color(0xFFF7F8FA),
          systemNavigationBarIconBrightness: isDark
              ? Brightness.light
              : Brightness.dark,
        ),
      ),
      iconTheme: IconThemeData(color: scheme.onSurfaceVariant, size: 21),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: scheme.onSurface,
          minimumSize: const Size.square(40),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.md),
          ),
          highlightColor: scheme.onSurface.withValues(alpha: .055),
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        margin: EdgeInsets.zero,
        color: scheme.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 44),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          textStyle: textTheme.labelLarge,
          backgroundColor: scheme.primary,
          foregroundColor: scheme.onPrimary,
          elevation: 0,
          shape: const StadiumBorder(),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(44, 42),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          textStyle: textTheme.labelLarge,
          foregroundColor: scheme.onSurface,
          side: BorderSide(color: scheme.outlineVariant),
          shape: const StadiumBorder(),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: scheme.primary,
          textStyle: textTheme.labelLarge,
          shape: const StadiumBorder(),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? const Color(0xFF19191C) : const Color(0xFFF0F2F5),
        hintStyle: TextStyle(color: scheme.onSurfaceVariant),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 13,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          borderSide: BorderSide(color: scheme.primary, width: 1.3),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
          borderSide: BorderSide(color: scheme.error),
        ),
      ),
      chipTheme: base.chipTheme.copyWith(
        elevation: 0,
        pressElevation: 0,
        backgroundColor: isDark
            ? const Color(0xFF19191C)
            : const Color(0xFFF0F2F5),
        selectedColor: scheme.primary.withValues(alpha: isDark ? .22 : .12),
        side: BorderSide(color: scheme.outlineVariant),
        shape: const StadiumBorder(),
        labelStyle: textTheme.labelMedium?.copyWith(color: scheme.onSurface),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: scheme.onSurfaceVariant,
        textColor: scheme.onSurface,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        minLeadingWidth: 20,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        modalBackgroundColor: scheme.surface,
        modalBarrierColor: Colors.black.withValues(alpha: .56),
        showDragHandle: true,
        dragHandleColor: scheme.outline,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(AppRadius.xl),
          ),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.xl),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: scheme.surfaceContainerLowest,
        indicatorColor: scheme.primary.withValues(alpha: isDark ? .20 : .11),
        selectedIconTheme: IconThemeData(color: scheme.primary, size: 22),
        unselectedIconTheme: IconThemeData(
          color: scheme.onSurfaceVariant,
          size: 21,
        ),
        selectedLabelTextStyle: textTheme.labelSmall?.copyWith(
          color: scheme.onSurface,
          fontWeight: FontWeight.w700,
        ),
        unselectedLabelTextStyle: textTheme.labelSmall?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
        useIndicator: true,
      ),
      navigationBarTheme: NavigationBarThemeData(
        elevation: 0,
        height: 66,
        backgroundColor: scheme.surface,
        indicatorColor: scheme.primary.withValues(alpha: isDark ? .20 : .11),
        labelTextStyle: WidgetStatePropertyAll(
          textTheme.labelSmall?.copyWith(
            color: scheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant,
        thickness: 1,
        space: 1,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: isDark
            ? const Color(0xFF242428)
            : const Color(0xFF15161A),
        contentTextStyle: textTheme.bodyMedium?.copyWith(color: Colors.white),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF2A2A2E) : const Color(0xFF17181C),
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        textStyle: textTheme.bodySmall?.copyWith(color: Colors.white),
      ),
    );
  }
}
