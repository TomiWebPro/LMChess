import 'package:flutter/material.dart';

/// Shared palette, typography and control shapes for the app.
ThemeData arenaTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final colors =
      ColorScheme.fromSeed(
        seedColor: const Color(0xFF935E88),
        brightness: brightness,
      ).copyWith(
        primary: dark ? const Color(0xFFF0BE9C) : const Color(0xFF753F5A),
        onPrimary: dark ? const Color(0xFF31201C) : Colors.white,
        primaryContainer: dark
            ? const Color(0xFF493345)
            : const Color(0xFFF3DCE9),
        onPrimaryContainer: dark
            ? const Color(0xFFF5DCEB)
            : const Color(0xFF492338),
        secondaryContainer: dark
            ? const Color(0xFF3B3042)
            : const Color(0xFFEFE1EF),
        onSecondaryContainer: dark
            ? const Color(0xFFF4DFEC)
            : const Color(0xFF4A314D),
        surface: dark ? const Color(0xFF191721) : const Color(0xFFFCF8F5),
        surfaceContainerLow: dark
            ? const Color(0xFF221F2C)
            : const Color(0xFFFFFCFA),
        surfaceContainer: dark
            ? const Color(0xFF272332)
            : const Color(0xFFF6EFEE),
        surfaceContainerHighest: dark
            ? const Color(0xFF332E3E)
            : const Color(0xFFEFE5E8),
        onSurface: dark ? const Color(0xFFF6EFF4) : const Color(0xFF271E29),
        onSurfaceVariant: dark
            ? const Color(0xFFC9BCCB)
            : const Color(0xFF615360),
        outlineVariant: dark
            ? const Color(0xFF403847)
            : const Color(0xFFE4D8DC),
      );
  final base = ThemeData(colorScheme: colors, useMaterial3: true);
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
  return base.copyWith(
    scaffoldBackgroundColor: colors.surface,
    dividerTheme: DividerThemeData(
      color: colors.outlineVariant,
      thickness: 1,
      space: 1,
    ),
    textTheme: base.textTheme.copyWith(
      headlineSmall: base.textTheme.headlineSmall?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.5,
      ),
      titleMedium: base.textTheme.titleMedium?.copyWith(
        fontWeight: FontWeight.w700,
      ),
      titleSmall: base.textTheme.titleSmall?.copyWith(
        fontWeight: FontWeight.w600,
      ),
    ),
    cardTheme: CardThemeData(
      color: colors.surfaceContainerLow,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: shape.copyWith(side: BorderSide(color: colors.outlineVariant)),
    ),
    tabBarTheme: TabBarThemeData(
      dividerColor: colors.outlineVariant,
      indicatorSize: TabBarIndicatorSize.tab,
      labelStyle: const TextStyle(fontWeight: FontWeight.w600),
      unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w500),
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: colors.surfaceContainerLow,
      indicatorColor: colors.primaryContainer,
      selectedIconTheme: IconThemeData(color: colors.primary),
      selectedLabelTextStyle: TextStyle(
        color: colors.onSurface,
        fontWeight: FontWeight.w700,
      ),
      unselectedLabelTextStyle: TextStyle(color: colors.onSurfaceVariant),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: colors.surfaceContainerLow,
      indicatorColor: colors.primaryContainer,
      height: 66,
    ),
    inputDecorationTheme: InputDecorationThemeData(
      filled: true,
      fillColor: colors.surfaceContainer,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
  );
}
