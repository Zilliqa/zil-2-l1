import 'package:material_ui/material_ui.dart';

abstract final class ClaimColors {
  static const ink = Color(0xFF121211);
  static const mutedInk = Color(0xA6121211);
  static const brand = Color(0xFFD7352D);
  static const pageBackground = Color(0xFFF3F2EF);
  static const surface = Color(0xFFFFFFFF);
  static const darkSurface = Color(0xFF121211);
  static const darkMutedInk = Color(0xB3F3F2EF);
  static const rule = Color(0x33121211);
  static const accentTint = Color(0x14D7352D);
  static const focusBorder = Color(0x80D7352D);
}

ThemeData buildClaimTheme() {
  const colorScheme = ColorScheme(
    brightness: Brightness.light,
    primary: ClaimColors.brand,
    onPrimary: ClaimColors.surface,
    secondary: ClaimColors.ink,
    onSecondary: ClaimColors.surface,
    error: Color(0xFFB3261E),
    onError: ClaimColors.surface,
    surface: ClaimColors.surface,
    onSurface: ClaimColors.ink,
  );

  return ThemeData(
    useMaterial3: true,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: ClaimColors.pageBackground,
    textTheme: ThemeData.light().textTheme.apply(
      bodyColor: ClaimColors.ink,
      displayColor: ClaimColors.ink,
    ),
    dividerColor: ClaimColors.rule,
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: ClaimColors.brand,
        foregroundColor: ClaimColors.surface,
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: ClaimColors.brand),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: ClaimColors.brand,
        side: const BorderSide(color: ClaimColors.focusBorder),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: ClaimColors.surface,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: ClaimColors.rule),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: ClaimColors.rule),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: ClaimColors.brand, width: 1.5),
      ),
    ),
  );
}
