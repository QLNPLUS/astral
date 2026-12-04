import 'dart:async';
import 'dart:io';
import 'package:astral/core/perf/perf_flags.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

/// 文件日志管理器 - 输出到 exe 目录下的 log 文件
class FileLogger {
  static FileLogger? _instance;
  File? _logFile;
  IOSink? _logSink;
  final int _maxFileSize = 10 * 1024 * 1024; // 10MB
  bool _isInitialized = false;
  bool _enabled = false;
  final _logQueue = <String>[];
  Timer? _flushTimer;

  // 工厂构造函数，获取单例实例
  factory FileLogger() {
    _instance ??= FileLogger._internal();
    return _instance!;
  }

  /// 日志目录（exe 同目录下的 log/），供设置页展示
  String get logDirectoryPath => path.join(
    File(Platform.resolvedExecutable).parent.path,
    'log',
  );

  FileLogger._internal();

  /// 初始化文件日志系统
  Future<void> init() async {
    if (_isInitialized) return;

    // Debug 构建始终写文件；Release 下只有开启「诊断日志」开关才写
    _enabled = kDebugMode || PerfFlags.instance.diagFileLog.value;
    if (!_enabled) {
      _isInitialized = true; // 标记为已初始化，但不创建文件
      return;
    }

    try {
      // 获取可执行文件所在目录
      final executablePath = Platform.resolvedExecutable;
      final executableDir = Directory(executablePath).parent.path;
      final logDir = Directory(path.join(executableDir, 'log'));

      // 确保日志目录存在
      if (!await logDir.exists()) {
        await logDir.create(recursive: true);
      }

      // 日志文件路径
      final logFilePath = path.join(
        logDir.path,
        'astral_${DateTime.now().toString().split(' ')[0]}.log',
      );

      _logFile = File(logFilePath);

      // Debug 下每次启动清空；Release 开启诊断时保留历史，便于回溯上次会话
      if (kDebugMode && await _logFile!.exists()) {
        await _logFile!.delete();
      }
      await _logFile!.create();

      // 打开写入流
      _logSink = _logFile!.openWrite(mode: FileMode.append);

      // 写入启动信息
      await _writeLog('=' * 80);
      await _writeLog('应用启动时间: ${DateTime.now()}');
      await _writeLog('可执行文件: $executablePath');
      await _writeLog('日志文件: $logFilePath');
      await _writeLog('=' * 80);

      _isInitialized = true;

      // 设置定时刷新（每秒）
      _flushTimer?.cancel();
      _flushTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        _flushQueue();
      });

    } catch (e) {
      debugPrint('Failed to initialize FileLogger: $e');
    }
  }

  /// 运行时开关文件日志（设置页切换「诊断日志」时调用，无需重启）
  Future<void> setEnabled(bool value) async {
    if (_enabled == value) return;
    _enabled = value;
    if (value) {
      _isInitialized = false;
      await init();
    } else {
      _flushTimer?.cancel();
      _flushTimer = null;
      try {
        await _logSink?.flush();
        await _logSink?.close();
      } catch (_) {
        // 关闭失败不影响后续流程
      }
      _logSink = null;
    }
  }

  /// 无条件的崩溃日志：不依赖任何开关与初始化状态，
  /// 只有真正出错时才会写，正常运行时零成本。
  Future<void> writeCrashLog(String message, {StackTrace? stackTrace}) async {
    try {
      final executableDir = File(Platform.resolvedExecutable).parent.path;
      final logDir = Directory(path.join(executableDir, 'log'));
      if (!await logDir.exists()) {
        await logDir.create(recursive: true);
      }
      final crashFile = File(path.join(logDir.path, 'crash.log'));
      if (await crashFile.exists() &&
          await crashFile.length() > 2 * 1024 * 1024) {
        await crashFile.writeAsString('');
      }
      final entry = StringBuffer()
        ..writeln('[${DateTime.now()}] $message')
        ..writeln('可执行文件: ${Platform.resolvedExecutable}');
      if (stackTrace != null) {
        entry.writeln('Stack Trace:\n$stackTrace');
      }
      await crashFile.writeAsString(
        entry.toString(),
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
      // 崩溃日志写入失败时不能再抛异常
    }
  }

  static int _levelPriority(String level) => switch (level) {
    'ERROR' => LogLevel.error.priority,
    'WARNING' => LogLevel.warn.priority,
    'INFO' => LogLevel.info.priority,
    'DEBUG' => LogLevel.debug.priority,
    _ => LogLevel.info.priority,
  };

  /// 记录日志（带级别）
  Future<void> log(
    String level,
    String message, {
    StackTrace? stackTrace,
  }) async {
    if (!_isInitialized || !_enabled) return;

    // Debug 构建输出全部；Release 按「诊断日志级别」过滤
    final threshold =
        kDebugMode
            ? LogLevel.debug.priority
            : PerfFlags.instance.diagLevel.value.priority;
    if (_levelPriority(level) > threshold) return;

    final timestamp = DateTime.now().toString();
    final logEntry = '[$timestamp] [$level] $message';

    _logQueue.add(logEntry);

    if (stackTrace != null) {
      _logQueue.add('Stack Trace:\n$stackTrace');
    }

    // 如果队列过大，立即刷新
    if (_logQueue.length > 10) {
      await _flushQueue();
    }
  }

  /// 记录信息日志
  Future<void> info(String message) => log('INFO', message);

  /// 记录警告日志
  Future<void> warning(String message) => log('WARNING', message);

  /// 记录错误日志
  Future<void> error(String message, {StackTrace? stackTrace}) =>
      log('ERROR', message, stackTrace: stackTrace);

  /// 记录调试日志
  Future<void> debug(String message) => log('DEBUG', message);

  /// 刷新队列中的日志到文件
  Future<void> _flushQueue() async {
    if (_logQueue.isEmpty || _logSink == null) return;

    try {
      // 检查文件大小
      if (_logFile != null && await _logFile!.exists()) {
        final fileSize = await _logFile!.length();
        if (fileSize >= _maxFileSize) {
          // 文件超过10MB，轮转日志
          await _rotateLog();
        }
      }

      // 批量写入
      final logsToWrite = List<String>.from(_logQueue);
      _logQueue.clear();

      for (final log in logsToWrite) {
        _logSink!.writeln(log);
      }

      await _logSink!.flush();
    } catch (e) {
      debugPrint('Failed to flush log queue: $e');
    }
  }

  /// 轮转日志文件（超过10MB时）
  Future<void> _rotateLog() async {
    try {
      await _logSink?.close();

      // 重命名旧文件
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final oldPath = _logFile!.path;
      final newPath = oldPath.replaceFirst('.log', '_$timestamp.log');
      await _logFile!.rename(newPath);

      // 创建新文件
      _logFile = File(oldPath);
      await _logFile!.create();
      _logSink = _logFile!.openWrite(mode: FileMode.append);

      // 清理旧日志（保留最近5个）
      await _cleanOldLogs();
    } catch (e) {
      debugPrint('Failed to rotate log file: $e');
    }
  }

  /// 清理旧日志文件，只保留最近的5个
  Future<void> _cleanOldLogs() async {
    try {
      final logDir = _logFile!.parent;
      final logFiles =
          await logDir
              .list()
              .where((entity) => entity is File && entity.path.endsWith('.log'))
              .cast<File>()
              .toList();

      if (logFiles.length > 5) {
        // 按修改时间排序
        logFiles.sort(
          (a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()),
        );

        // 删除最旧的文件
        for (var i = 0; i < logFiles.length - 5; i++) {
          await logFiles[i].delete();
        }
      }
    } catch (e) {
      debugPrint('Failed to clean old logs: $e');
    }
  }

  /// 直接写入日志（不经过队列）
  /// 写入一条不受日志级别过滤的诊断行（只要文件日志处于开启状态）。
  ///
  /// 用于 `[PERF]` 这类需要稳定留痕的周期性摘要：即使级别设为「仅错误」，
  /// 只要用户主动开了文件日志，也能在文件里看到优化是否生效。
  Future<void> writeDiagnostic(String message) async {
    if (!_isInitialized || !_enabled || _logSink == null) return;
    final timestamp = DateTime.now().toString();
    await _writeLog('[$timestamp] $message');
  }

  Future<void> _writeLog(String message) async {
    try {
      _logSink?.writeln(message);
      await _logSink?.flush();
    } catch (e) {
      debugPrint('Failed to write log: $e');
    }
  }
}
