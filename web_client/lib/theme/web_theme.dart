import 'package:flutter/material.dart';

/// Unified design tokens and light/dark themes for PasadaNorte Web Command Center.
class WebTheme {
  // Core & Accent Palette (2 core + 1 accent + semantic tokens)
  static const Color brandEmerald = Color(0xFF007A37); // 5.47:1 on white
  static const Color brandEmeraldDeep = Color(0xFF065F46);
  static const Color brandMintSurface = Color(0xFFE8F8EF);

  static const Color inkPrimary = Color(0xFF0F172A);
  static const Color inkSecondary = Color(0xFF475569);
  static const Color inkMuted = Color(0xFF64748B); // 4.76:1 on white

  static const Color surfaceCanvas = Color(0xFFF8FAFC);
  static const Color surfaceCard = Colors.white;
  static const Color borderSubtle = Color(0xFFE2E8F0);

  // Semantic Status Tokens
  static const Color amberText = Color(0xFFB45309);
  static const Color amberFill = Color(0xFFFEF3C7);
  static const Color dangerText = Color(0xFFB91C1C);
  static const Color dangerSolid = Color(0xFFDC2626);
  static const Color dangerFill = Color(0xFFFEE2E2);
  static const Color infoText = Color(0xFF0369A1);
  static const Color infoFill = Color(0xFFE0F2FE);

  // Surface & ink tokens (high-contrast Light Mode)
  static const Color darkBorder = Color(0xFF1F2937);

  static ThemeData get lightTheme {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: surfaceCanvas,
      colorScheme: ColorScheme.fromSeed(
        seedColor: brandEmerald,
        primary: brandEmerald,
        secondary: amberText,
        surface: surfaceCard,
        brightness: Brightness.light,
      ),
      dividerColor: borderSubtle,
      cardTheme: CardThemeData(
        color: surfaceCard,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: borderSubtle),
        ),
      ),
      dataTableTheme: DataTableThemeData(
        headingRowColor: WidgetStateProperty.all(surfaceCanvas),
        dataRowColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.hovered)) {
            return brandMintSurface.withValues(alpha: 0.45);
          }
          return Colors.transparent;
        }),
        dataRowCursor: WidgetStateProperty.all(SystemMouseCursors.click),
      ),
    );
  }
}
