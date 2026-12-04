import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:signals_flutter/signals_flutter.dart';

/// 诊断日志级别（仅用于文件日志过滤）
enum LogLevel {
  error,
  warn,
  info,
  debug;

  int get priority => index;

  String get key => switch (this) {
    LogLevel.error => 'error',
    LogLevel.warn => 'warn',
    LogLevel.info => 'info',
    LogLevel.debug => 'debug',
  };

  String get label => switch (this) {
    LogLevel.error => '仅错误',
    LogLevel.warn => '警告及以上',
    LogLevel.info => '信息及以上',
    LogLevel.debug => '全部（调试）',
  };

  static LogLevel fromKey(String? value) => switch (value) {
    'warn' => LogLevel.warn,
    'info' => LogLevel.info,
    'debug' => LogLevel.debug,
    _ => LogLevel.error,
  };
}

/// 性能与诊断开关。
///
/// 设计约束：**默认全部关闭**，此时所有接入点都走原有代码路径，
/// 行为与未引入这些开关时完全一致；只有显式开启后才改变行为，
/// 便于出问题时一键回退、也便于逐项对比效果。
///
/// 配置存放在 `<exe>/data/perf_flags.json`：
/// - 文件不存在或解析失败 → 全部使用默认值（全关）；
/// - 删除该文件并重启 → 恢复全关；
/// - 启动参数 `--safe-perf` 会强制全关且不读取文件，用于自救。
class PerfFlags {
  PerfFlags._internal();

  static final PerfFlags instance = PerfFlags._internal();

  // ===== 性能优化（默认关）=====

  /// 优化 1：IPv4 值没有变化时不写数据库
  final ipv4WriteDedupe = signal(false);

  /// 优化 2：连接状态轮询 1s -> 3s（连接建立后的前 10 秒仍为 1s）
  final pollingThrottle = signal(false);

  /// 优化 3：窗口隐藏到托盘时轮询降到 10s，并跳过纯 UI 用的信号刷新
  final backgroundThrottle = signal(false);

  /// 优化 4：服务器在线探测只在「服务器」页可见时运行，间隔 30s -> 60s
  final serverProbeVisibility = signal(false);

  // ===== 诊断日志（默认关）=====

  /// Release 构建也写 `<exe>/log/astral_<date>.log`
  final diagFileLog = signal(false);

  /// 把 Rust 侧 UDP 日志同步落盘到 `<exe>/log/udp.log`
  final diagUdpToFile = signal(false);

  /// 文件日志级别
  final diagLevel = signal(LogLevel.error);

  bool _loaded = false;
  bool _safeMode = false;

  bool get loaded => _loaded;

  bool get safeMode => _safeMode;

  /// 是否至少开启了一项性能优化（设置页用来提示）
  bool get anyOptimizationEnabled =>
      ipv4WriteDedupe.value ||
      pollingThrottle.value ||
      backgroundThrottle.value ||
      serverProbeVisibility.value;

  String get configPath => p.join(
    File(Platform.resolvedExecutable).parent.path,
    'data',
    'perf_flags.json',
  );

  /// 启动时调用一次；[safeMode] 为 true 时强制全关并且不读取配置。
  Future<void> load({bool safeMode = false}) async {
    if (_loaded) return;
    _loaded = true;
    _safeMode = safeMode;

    if (safeMode) {
      _applyDefaults();
      return;
    }

    try {
      final file = File(configPath);
      if (!await file.exists()) return;

      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return;

      final optimizations = raw['optimizations'];
      if (optimizations is Map) {
        ipv4WriteDedupe.value = _asBool(optimizations['ipv4WriteDedupe']);
        pollingThrottle.value = _asBool(optimizations['pollingThrottle']);
        backgroundThrottle.value = _asBool(optimizations['backgroundThrottle']);
        serverProbeVisibility.value = _asBool(
          optimizations['serverProbeVisibility'],
        );
      }

      final diagnostics = raw['diagnostics'];
      if (diagnostics is Map) {
        diagFileLog.value = _asBool(diagnostics['fileLog']);
        diagUdpToFile.value = _asBool(diagnostics['udpToFile']);
        diagLevel.value = LogLevel.fromKey(diagnostics['level'] as String?);
      }
    } catch (e) {
      // 配置损坏时按「全关」处理，不影响启动
      debugPrint('Failed to load perf flags: $e');
      _applyDefaults();
    }
  }

  void _applyDefaults() {
    ipv4WriteDedupe.value = false;
    pollingThrottle.value = false;
    backgroundThrottle.value = false;
    serverProbeVisibility.value = false;
    diagFileLog.value = false;
    diagUdpToFile.value = false;
    diagLevel.value = LogLevel.error;
  }

  static bool _asBool(Object? value) => value is bool ? value : false;

  Map<String, Object> toJson() => {
    'version': 1,
    'optimizations': {
      'ipv4WriteDedupe': ipv4WriteDedupe.value,
      'pollingThrottle': pollingThrottle.value,
      'backgroundThrottle': backgroundThrottle.value,
      'serverProbeVisibility': serverProbeVisibility.value,
    },
    'diagnostics': {
      'fileLog': diagFileLog.value,
      'udpToFile': diagUdpToFile.value,
      'level': diagLevel.value.key,
    },
  };

  /// 原子写入（先写临时文件再改名），避免写到一半留下坏配置。
  Future<bool> save() async {
    if (_safeMode) return false;
    File? temp;
    try {
      final target = File(configPath);
      final dir = target.parent;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      temp = File('${target.path}.tmp');
      await temp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(toJson()),
        flush: true,
      );
      await temp.rename(target.path);
      return true;
    } catch (e) {
      debugPrint('Failed to save perf flags: $e');
      try {
        await temp?.delete();
      } catch (_) {
        // 忽略清理失败
      }
      return false;
    }
  }

  Future<bool> setIpv4WriteDedupe(bool value) async {
    ipv4WriteDedupe.value = value;
    return save();
  }

  Future<bool> setPollingThrottle(bool value) async {
    pollingThrottle.value = value;
    return save();
  }

  Future<bool> setBackgroundThrottle(bool value) async {
    backgroundThrottle.value = value;
    return save();
  }

  Future<bool> setServerProbeVisibility(bool value) async {
    serverProbeVisibility.value = value;
    return save();
  }

  Future<bool> setDiagFileLog(bool value) async {
    diagFileLog.value = value;
    return save();
  }

  Future<bool> setDiagUdpToFile(bool value) async {
    diagUdpToFile.value = value;
    return save();
  }

  Future<bool> setDiagLevel(LogLevel value) async {
    diagLevel.value = value;
    return save();
  }

  /// 一键关闭所有开关（含诊断），用于快速回退。
  Future<bool> disableAll() async {
    _applyDefaults();
    return save();
  }
}
