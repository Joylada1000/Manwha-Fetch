import 'package:flutter/material.dart';

/// Ink-black pages with one warm accent, so covers carry the colour.
const ink = Color(0xFF0F1014);
const paper = Color(0xFF191A21);
const line = Color(0xFF282A34);
const accent = Color(0xFFFF7A59);
const text = Color(0xFFF2EFE9);
const faint = Color(0xFF9A98A3);

final appTheme = () {
  final theme = ThemeData(
    useMaterial3: true,
    scaffoldBackgroundColor: ink,
    colorScheme: const ColorScheme.dark(
      primary: accent,
      onPrimary: ink,
      secondary: accent,
      onSecondary: ink,
      secondaryContainer: Color(0xFF3A2620),
      onSecondaryContainer: accent,
      surface: ink,
      onSurface: text,
      surfaceContainer: paper,
      surfaceContainerHigh: paper,
      surfaceContainerHighest: line,
      onSurfaceVariant: faint,
      outline: line,
      outlineVariant: line,
      error: Color(0xFFFF5D73),
      onError: ink,
    ),
  );
  return theme.copyWith(
    appBarTheme: const AppBarTheme(backgroundColor: ink, scrolledUnderElevation: 0, centerTitle: false),
    navigationBarTheme: const NavigationBarThemeData(backgroundColor: paper, indicatorColor: Color(0xFF3A2620)),
    cardTheme: CardThemeData(
      color: paper,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: paper,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(28), borderSide: BorderSide.none),
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
    ),
  );
}();
