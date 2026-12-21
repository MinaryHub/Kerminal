import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// User-configurable app settings.
class AppSettings {
  const AppSettings({
    this.themeMode = ThemeMode.dark,
    this.fontSize = 14,
    this.terminalPaletteId = 'default',
    this.sidebarWidth = defaultSidebarWidth,
    this.reopenTabs = true,
    this.appLock = false,
    this.lockAfter = defaultLockAfter,
    this.showDesktopToolbar = false,
  });

  /// Ask for the device's fingerprint / face / PIN to open the app.
  final bool appLock;

  /// How long the app may be in the background before it locks again.
  final Duration lockAfter;
  static const defaultLockAfter = Duration(minutes: 1);
  static const lockAfterChoices = [
    Duration.zero,
    Duration(minutes: 1),
    Duration(minutes: 5),
    Duration(minutes: 15),
  ];

  /// Reopen the tabs of saved servers that were open when the app last
  /// closed (or was closed by the system in the background).
  final bool reopenTabs;

  /// Whether to show the on-screen special-key toolbar on desktop/web where a
  /// hardware keyboard is available. Hidden by default to reclaim terminal rows.
  final bool showDesktopToolbar;

  /// Width of the host-list sidebar beside the terminal on wide screens.
  final double sidebarWidth;
  static const defaultSidebarWidth = 300.0;
  static const minSidebarWidth = 220.0;
  static const maxSidebarWidth = 640.0;

  final ThemeMode themeMode;
  final double fontSize;

  /// Id of the selected terminal colour scheme (see `TerminalPalette`). Stored
  /// as a string rather than an index so reordering the list can't silently
  /// change everyone's choice.
  final String terminalPaletteId;

  AppSettings copyWith({
    ThemeMode? themeMode,
    double? fontSize,
    String? terminalPaletteId,
    double? sidebarWidth,
    bool? reopenTabs,
    bool? appLock,
    Duration? lockAfter,
    bool? showDesktopToolbar,
  }) =>
      AppSettings(
        themeMode: themeMode ?? this.themeMode,
        fontSize: fontSize ?? this.fontSize,
        terminalPaletteId: terminalPaletteId ?? this.terminalPaletteId,
        sidebarWidth: sidebarWidth ?? this.sidebarWidth,
        reopenTabs: reopenTabs ?? this.reopenTabs,
        appLock: appLock ?? this.appLock,
        lockAfter: lockAfter ?? this.lockAfter,
        showDesktopToolbar: showDesktopToolbar ?? this.showDesktopToolbar,
      );
}

/// Provides the [SharedPreferences] instance. Overridden in `main` with the
/// preloaded instance so the settings controller can read synchronously.
final sharedPreferencesProvider = Provider<SharedPreferences>(
  (ref) => throw UnimplementedError('sharedPreferencesProvider must be overridden'),
);

/// Loads and persists [AppSettings].
class SettingsController extends Notifier<AppSettings> {
  static const _kTheme = 'settings.themeMode';
  static const _kFont = 'settings.fontSize';
  static const _kPalette = 'settings.terminalPalette';
  static const _kSidebar = 'settings.sidebarWidth';
  static const _kReopenTabs = 'settings.reopenTabs';
  static const _kAppLock = 'settings.appLock';
  static const _kLockAfter = 'settings.lockAfterSeconds';
  static const _kDesktopToolbar = 'settings.showDesktopToolbar';

  SharedPreferences get _prefs => ref.read(sharedPreferencesProvider);

  @override
  AppSettings build() {
    final themeIdx = _prefs.getInt(_kTheme) ?? ThemeMode.dark.index;
    final font = _prefs.getDouble(_kFont) ?? 14.0;
    return AppSettings(
      // A stored index out of range (downgrade after a Flutter change) must not
      // crash the app on start.
      themeMode: themeIdx >= 0 && themeIdx < ThemeMode.values.length
          ? ThemeMode.values[themeIdx]
          : ThemeMode.dark,
      fontSize: font,
      terminalPaletteId: _prefs.getString(_kPalette) ?? 'default',
      sidebarWidth: (_prefs.getDouble(_kSidebar) ?? AppSettings.defaultSidebarWidth)
          .clamp(AppSettings.minSidebarWidth, AppSettings.maxSidebarWidth),
      reopenTabs: _prefs.getBool(_kReopenTabs) ?? true,
      appLock: _prefs.getBool(_kAppLock) ?? false,
      lockAfter: Duration(
        seconds: (_prefs.getInt(_kLockAfter) ??
                AppSettings.defaultLockAfter.inSeconds)
            .clamp(0, 24 * 3600),
      ),
      showDesktopToolbar: _prefs.getBool(_kDesktopToolbar) ?? false,
    );
  }

  /// Turn app lock on or off. Call through `AppLockController`, which checks
  /// the user first.
  Future<void> setAppLock(bool on) async {
    await _prefs.setBool(_kAppLock, on);
    state = state.copyWith(appLock: on);
  }

  Future<void> setLockAfter(Duration after) async {
    await _prefs.setInt(_kLockAfter, after.inSeconds);
    state = state.copyWith(lockAfter: after);
  }

  Future<void> setReopenTabs(bool on) async {
    await _prefs.setBool(_kReopenTabs, on);
    state = state.copyWith(reopenTabs: on);
  }

  Future<void> setShowDesktopToolbar(bool on) async {
    await _prefs.setBool(_kDesktopToolbar, on);
    state = state.copyWith(showDesktopToolbar: on);
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    await _prefs.setInt(_kTheme, mode.index);
    state = state.copyWith(themeMode: mode);
  }

  Future<void> setFontSize(double size) async {
    final clamped = size.clamp(8.0, 28.0);
    await _prefs.setDouble(_kFont, clamped);
    state = state.copyWith(fontSize: clamped);
  }

  Future<void> setSidebarWidth(double width) async {
    final clamped =
        width.clamp(AppSettings.minSidebarWidth, AppSettings.maxSidebarWidth);
    await _prefs.setDouble(_kSidebar, clamped);
    state = state.copyWith(sidebarWidth: clamped);
  }

  Future<void> setTerminalPalette(String id) async {
    await _prefs.setString(_kPalette, id);
    state = state.copyWith(terminalPaletteId: id);
  }
}

final settingsProvider =
    NotifierProvider<SettingsController, AppSettings>(SettingsController.new);
