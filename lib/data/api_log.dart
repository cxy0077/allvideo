import 'package:flutter/foundation.dart';

enum ApiLogPurpose { search, detail }

/// 一条接口请求记录。
class ApiLogEntry {
  ApiLogEntry({
    required this.at,
    required this.url,
    required this.purpose,
    this.sourceName,
    this.statusCode,
    required this.elapsed,
    this.error,
    this.rawBody,
    this.truncated = false,
    this.itemsFound = 0,
    this.titles = const [],
  });

  final DateTime at;
  final String url;
  final ApiLogPurpose purpose;
  final String? sourceName;
  final int? statusCode;
  final Duration elapsed;
  final String? error;

  /// 原始响应体。为了内存只保留前 [ApiLog.maxBodyChars] 个字符。
  final String? rawBody;
  final bool truncated;

  /// sniffer 从这份响应里认出了几条条目，以及前几条的标题。
  final int itemsFound;
  final List<String> titles;

  bool get ok => error == null;
}

/// 进程内的接口调试日志（就是你要的那个 vConsole 的等价物）。
///
/// 只记录**本 App 自己发出的请求**，纯内存、不落盘、不上报，杀进程即清空。
/// 用途是配源的时候看响应结构：状态码、耗时、原始 JSON、sniffer 认出了什么。
class ApiLog extends ChangeNotifier {
  ApiLog._();
  static final ApiLog instance = ApiLog._();

  static const int maxEntries = 60;
  static const int maxBodyChars = 20000;

  final List<ApiLogEntry> _entries = [];

  List<ApiLogEntry> get entries => List.unmodifiable(_entries);

  void add(ApiLogEntry e) {
    _entries.insert(0, e);
    if (_entries.length > maxEntries) {
      _entries.removeRange(maxEntries, _entries.length);
    }
    notifyListeners();
  }

  void clear() {
    _entries.clear();
    notifyListeners();
  }
}
