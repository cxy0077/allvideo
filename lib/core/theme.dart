import 'package:flutter/material.dart';

/// 暗色影院风。视频 App 绝大多数时间背景就是黑的，所以只做一套 dark 主题。
/// [amoled] = 纯黑变体:背景纯黑、表面近黑,AMOLED 屏更省电。
///
/// 注意：这里刻意不设置 `cardTheme` / `dialogTheme` —— 这两个字段在 Flutter
/// 3.27 前后把类型从 `CardTheme` 换成了 `CardThemeData`（`DialogTheme` 同理），
/// 写了容易在升级 SDK 时编译不过。卡片和弹窗的圆角在调用处各自指定。
bool _amoled = false;

ThemeData buildTheme({bool amoled = false}) {
  _amoled = amoled;
  const seed = Color(0xFF00CC36);
  final scheme = ColorScheme.fromSeed(seedColor: seed, brightness: Brightness.dark);

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: amoled ? const Color(0xFF000000) : const Color(0xFF0E0E12),
    appBarTheme: AppBarTheme(
      backgroundColor: amoled ? const Color(0xFF000000) : const Color(0xFF0E0E12),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: const TextStyle(
        color: Colors.white,
        fontSize: 20,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.2,
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: amoled ? const Color(0xFF000000) : const Color(0xFF131318),
      surfaceTintColor: Colors.transparent,
      indicatorColor: scheme.primary.withValues(alpha: 0.22),
      height: 64,
      labelTextStyle: WidgetStateProperty.all(const TextStyle(fontSize: 12)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: amoled ? const Color(0xFF0D0D0D) : const Color(0xFF1B1B22),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 46),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    dividerTheme: const DividerThemeData(space: 1, thickness: 1),
  );
}

/// 全局统一的卡片圆角，替代 ThemeData.cardTheme。
const BorderRadius kCardRadius = BorderRadius.all(Radius.circular(8));

/// 全局统一的弹窗圆角，替代 ThemeData.dialogTheme。
const BorderRadius kDialogRadius = BorderRadius.all(Radius.circular(18));

/// 表面色是 getter 而不是 const(buildTheme 时按 AMOLED 开关取值):
/// AMOLED 下用近黑,和纯黑背景拉开一档,不然卡片看不见。
Color get kSurfaceColor =>
    _amoled ? const Color(0xFF080808) : const Color(0xFF17171D);
Color get kElevatedSurfaceColor =>
    _amoled ? const Color(0xFF0D0D0D) : const Color(0xFF1B1B22);
