import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Ecosystem's look: one dark palette, one type scale, one set of shapes.
/// Screens use these (and the components in components.dart) instead of
/// colours and sizes of their own, so everything reads as one app.
abstract final class AppColors {
  static const bg = Color(0xFF0B0D12); // window / page background
  static const surface = Color(0xFF12151C); // cards, panels, sidebar
  static const raised = Color(0xFF181C26); // menus, dialogs, sheets, hover
  static const field = Color(0xFF1E2330); // inputs, tracks, chips
  static const border = Color(0xFF232836);
  static const borderStrong = Color(0xFF323A4D);

  static const text = Color(0xFFE8EAF0);
  static const textMuted = Color(0xFF9AA2B3);
  static const textFaint = Color(0xFF687087);

  static const accent = Color(0xFF6366F1); // fills: buttons, selection
  static const accentBright = Color(0xFF8E92FA); // icons and text on dark
  static const accentSoft = Color(0x296366F1); // tinted backgrounds

  static const success = Color(0xFF22C55E);
  static const successText = Color(0xFF4ADE80);
  static const warning = Color(0xFFF59E0B);
  static const warningText = Color(0xFFFBBF24);
  static const danger = Color(0xFFEF4444);
  static const dangerText = Color(0xFFF87171);
  static const info = Color(0xFF38BDF8);

  /// Over video: toolbars and overlays that must stay readable on any picture.
  static const scrim = Color(0xE60B0D12);
  static const overlay = Color(0xF0141820);
}

/// Spacing scale (logical px).
abstract final class Space {
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 24.0;
  static const xxl = 32.0;
}

abstract final class Radii {
  static const sm = 8.0;
  static const md = 10.0;
  static const lg = 14.0;
  static const xl = 20.0;
}

/// Semantic tones for status pills, icon tiles and callouts.
enum Tone { neutral, accent, success, warning, danger, info }

extension ToneColors on Tone {
  Color get color => switch (this) {
        Tone.neutral => AppColors.textMuted,
        Tone.accent => AppColors.accentBright,
        Tone.success => AppColors.successText,
        Tone.warning => AppColors.warningText,
        Tone.danger => AppColors.dangerText,
        Tone.info => AppColors.info,
      };

  Color get dot => switch (this) {
        Tone.neutral => AppColors.textFaint,
        Tone.accent => AppColors.accent,
        Tone.success => AppColors.success,
        Tone.warning => AppColors.warning,
        Tone.danger => AppColors.danger,
        Tone.info => AppColors.info,
      };

  Color get soft => switch (this) {
        Tone.neutral => const Color(0x149AA2B3),
        Tone.accent => AppColors.accentSoft,
        Tone.success => const Color(0x1F22C55E),
        Tone.warning => const Color(0x1FF59E0B),
        Tone.danger => const Color(0x1FEF4444),
        Tone.info => const Color(0x1F38BDF8),
      };
}

/// What the UI is laid out for. Tests set [debugPhone] to see the phone layout on a PC.
abstract final class Plat {
  static bool? debugPhone;
  static bool get phone => debugPhone ?? Platform.isAndroid;
  static bool get windows => !(debugPhone ?? false) && Platform.isWindows;
}

/// Numbers that line up in columns (stats, sizes, codes).
const tabular = [FontFeature.tabularFigures()];

ThemeData buildAppTheme() {
  const scheme = ColorScheme(
    brightness: Brightness.dark,
    primary: AppColors.accent,
    onPrimary: Colors.white,
    primaryContainer: Color(0xFF2A2C6B),
    onPrimaryContainer: Color(0xFFE1E2FF),
    secondary: AppColors.accentBright,
    onSecondary: AppColors.bg,
    secondaryContainer: Color(0xFF242842),
    onSecondaryContainer: AppColors.text,
    tertiary: AppColors.info,
    onTertiary: AppColors.bg,
    error: AppColors.danger,
    onError: Colors.white,
    errorContainer: Color(0xFF3B1619),
    onErrorContainer: Color(0xFFFFDAD6),
    surface: AppColors.surface,
    onSurface: AppColors.text,
    onSurfaceVariant: AppColors.textMuted,
    surfaceContainerLowest: AppColors.bg,
    surfaceContainerLow: Color(0xFF0F1218),
    surfaceContainer: AppColors.surface,
    surfaceContainerHigh: AppColors.raised,
    surfaceContainerHighest: AppColors.field,
    outline: AppColors.borderStrong,
    outlineVariant: AppColors.border,
    shadow: Colors.black,
    scrim: Colors.black,
    inverseSurface: AppColors.text,
    onInverseSurface: AppColors.bg,
    inversePrimary: AppColors.accent,
    surfaceTint: Colors.transparent,
  );

  final base = ThemeData(brightness: Brightness.dark, useMaterial3: true, colorScheme: scheme);
  final t = base.textTheme;
  final text = t.copyWith(
    headlineMedium: t.headlineMedium?.copyWith(fontSize: 26, fontWeight: FontWeight.w600, letterSpacing: -0.4, height: 1.2),
    headlineSmall: t.headlineSmall?.copyWith(fontSize: 22, fontWeight: FontWeight.w600, letterSpacing: -0.3, height: 1.25),
    titleLarge: t.titleLarge?.copyWith(fontSize: 18, fontWeight: FontWeight.w600, letterSpacing: -0.1),
    titleMedium: t.titleMedium?.copyWith(fontSize: 15, fontWeight: FontWeight.w600, letterSpacing: 0),
    titleSmall: t.titleSmall?.copyWith(fontSize: 13.5, fontWeight: FontWeight.w600, letterSpacing: 0),
    bodyLarge: t.bodyLarge?.copyWith(fontSize: 15, height: 1.4, letterSpacing: 0),
    bodyMedium: t.bodyMedium?.copyWith(fontSize: 14, height: 1.4, letterSpacing: 0),
    bodySmall: t.bodySmall?.copyWith(fontSize: 12.5, height: 1.35, letterSpacing: 0, color: AppColors.textMuted),
    labelLarge: t.labelLarge?.copyWith(fontSize: 14, fontWeight: FontWeight.w600, letterSpacing: 0),
    labelMedium: t.labelMedium?.copyWith(fontSize: 12.5, fontWeight: FontWeight.w500, letterSpacing: 0),
    labelSmall: t.labelSmall?.copyWith(fontSize: 11, fontWeight: FontWeight.w600, letterSpacing: 0.8),
  ).apply(bodyColor: AppColors.text, displayColor: AppColors.text);

  OutlinedBorder rounded([double r = Radii.md]) => RoundedRectangleBorder(borderRadius: BorderRadius.circular(r));
  const buttonSize = Size(0, 40);
  const buttonPad = EdgeInsets.symmetric(horizontal: 16);

  return base.copyWith(
    textTheme: text,
    scaffoldBackgroundColor: AppColors.bg,
    canvasColor: AppColors.bg,
    dividerColor: AppColors.border,
    hoverColor: const Color(0x0DFFFFFF),
    focusColor: const Color(0x1AFFFFFF),
    highlightColor: Colors.transparent,
    appBarTheme: AppBarTheme(
      backgroundColor: AppColors.bg,
      foregroundColor: AppColors.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      toolbarHeight: 60,
      titleTextStyle: text.titleLarge,
      iconTheme: const IconThemeData(color: AppColors.textMuted, size: 22),
      actionsIconTheme: const IconThemeData(color: AppColors.textMuted, size: 22),
      systemOverlayStyle: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: AppColors.bg,
        systemNavigationBarIconBrightness: Brightness.light,
      ),
    ),
    cardTheme: CardThemeData(
      color: AppColors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.lg),
        side: const BorderSide(color: AppColors.border),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: buttonSize,
        padding: buttonPad,
        shape: rounded(),
        textStyle: text.labelLarge,
        disabledBackgroundColor: AppColors.field,
        disabledForegroundColor: AppColors.textFaint,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: buttonSize,
        padding: buttonPad,
        shape: rounded(),
        foregroundColor: AppColors.text,
        side: const BorderSide(color: AppColors.borderStrong),
        textStyle: text.labelLarge,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        shape: rounded(),
        foregroundColor: AppColors.accentBright,
        textStyle: text.labelLarge,
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: AppColors.textMuted,
        shape: rounded(),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: AppColors.field,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      hintStyle: text.bodyMedium?.copyWith(color: AppColors.textFaint),
      labelStyle: text.bodyMedium?.copyWith(color: AppColors.textMuted),
      prefixIconColor: AppColors.textMuted,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Radii.md),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Radii.md),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(Radii.md),
        borderSide: const BorderSide(color: AppColors.accent, width: 1.5),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        backgroundColor: AppColors.surface,
        foregroundColor: AppColors.textMuted,
        selectedBackgroundColor: AppColors.accentSoft,
        selectedForegroundColor: AppColors.text,
        side: const BorderSide(color: AppColors.border),
        shape: rounded(),
        textStyle: text.labelMedium?.copyWith(fontWeight: FontWeight.w600),
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? Colors.white : AppColors.textMuted),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? AppColors.accent : AppColors.field),
      trackOutlineColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? AppColors.accent : AppColors.borderStrong),
    ),
    sliderTheme: SliderThemeData(
      activeTrackColor: AppColors.accent,
      inactiveTrackColor: AppColors.field,
      thumbColor: Colors.white,
      overlayColor: AppColors.accentSoft,
      trackHeight: 4,
      showValueIndicator: ShowValueIndicator.never,
      tickMarkShape: SliderTickMarkShape.noTickMark,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8, elevation: 1),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      side: const BorderSide(color: AppColors.borderStrong, width: 1.5),
      fillColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? AppColors.accent : null),
      checkColor: const WidgetStatePropertyAll(Colors.white),
    ),
    dividerTheme: const DividerThemeData(color: AppColors.border, thickness: 1, space: 1),
    listTileTheme: ListTileThemeData(
      iconColor: AppColors.textMuted,
      textColor: AppColors.text,
      titleTextStyle: text.bodyLarge?.copyWith(fontWeight: FontWeight.w500),
      subtitleTextStyle: text.bodySmall,
      contentPadding: const EdgeInsets.symmetric(horizontal: Space.lg),
      minLeadingWidth: 24,
      shape: rounded(),
      selectedColor: AppColors.text,
      selectedTileColor: AppColors.accentSoft,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.raised,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.xl),
        side: const BorderSide(color: AppColors.border),
      ),
      titleTextStyle: text.titleLarge,
      contentTextStyle: text.bodyMedium?.copyWith(color: AppColors.textMuted),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: AppColors.raised,
      surfaceTintColor: Colors.transparent,
      modalBackgroundColor: AppColors.raised,
      showDragHandle: true,
      dragHandleColor: AppColors.borderStrong,
      dragHandleSize: Size(36, 4),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(Radii.xl))),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: const Color(0xFF252A38),
      contentTextStyle: text.bodyMedium,
      actionTextColor: AppColors.accentBright,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.md),
        side: const BorderSide(color: AppColors.borderStrong),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: const Color(0xFF252A38),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.borderStrong),
      ),
      textStyle: text.bodySmall?.copyWith(color: AppColors.text, fontSize: 12),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      waitDuration: const Duration(milliseconds: 400),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: AppColors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      height: 66,
      indicatorColor: AppColors.accentSoft,
      indicatorShape: const StadiumBorder(),
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      iconTheme: WidgetStateProperty.resolveWith((s) => IconThemeData(
            size: 22,
            color: s.contains(WidgetState.selected) ? AppColors.accentBright : AppColors.textMuted,
          )),
      labelTextStyle: WidgetStateProperty.resolveWith((s) => text.labelMedium?.copyWith(
            color: s.contains(WidgetState.selected) ? AppColors.text : AppColors.textMuted,
            fontWeight: s.contains(WidgetState.selected) ? FontWeight.w600 : FontWeight.w500,
          )),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: AppColors.raised,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      textStyle: text.bodyMedium,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.md),
        side: const BorderSide(color: AppColors.borderStrong),
      ),
    ),
    menuTheme: const MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(AppColors.raised),
        surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
      ),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: AppColors.accent,
      linearTrackColor: AppColors.field,
      circularTrackColor: Colors.transparent,
    ),
    badgeTheme: const BadgeThemeData(backgroundColor: AppColors.accent, textColor: Colors.white),
    chipTheme: ChipThemeData(
      backgroundColor: AppColors.field,
      side: const BorderSide(color: AppColors.border),
      shape: rounded(),
      labelStyle: text.labelMedium?.copyWith(color: AppColors.text),
      iconTheme: const IconThemeData(color: AppColors.textMuted, size: 18),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: const WidgetStatePropertyAll(6.0),
      radius: const Radius.circular(3),
      thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.dragged) || s.contains(WidgetState.hovered) ? AppColors.textFaint : AppColors.borderStrong),
    ),
  );
}
