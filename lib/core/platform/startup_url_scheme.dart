import 'dart:io';
import 'package:astral/core/bootstrap/file_logger.dart';

const _taskName = 'Astral';
const _runKeyPath = 'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run';
const _runValueName = 'Astral';

/// 由 main.dart 在启动时设置，标记当前是否为自动启动
bool isAutostart = false;

/// 开机自启的注册结果，用于给用户明确的成功/失败反馈
enum StartupRegistrationStatus {
  /// 已通过任务计划程序（ONLOGON 触发器）注册
  taskScheduler,

  /// 任务计划程序不可用（通常是当前进程未提权），已回退到 HKCU Run 键
  runKey,

  /// 已取消开机自启
  disabled,

  /// 当前平台不支持
  notSupported,

  /// 注册/注销失败
  failed,
}

class StartupRegistrationResult {
  const StartupRegistrationResult(this.status, [this.error]);

  final StartupRegistrationStatus status;

  /// 系统返回的原始错误信息，仅用于日志，不直接展示给用户
  final String? error;

  bool get succeeded => status != StartupRegistrationStatus.failed;

  @override
  String toString() => 'StartupRegistrationResult($status, $error)';
}

class _CommandOutcome {
  const _CommandOutcome(this.ok, this.error);

  final bool ok;
  final String? error;
}

/// 系统命令输出在中文 Windows 上多为 GBK，按 UTF-8 解码会乱码，
/// 因此这里只附加退出码，错误文本统一写日志、由 UI 使用本地化文案。
String _describeCommand(String name, ProcessResult result) {
  final text = '${result.stdout} ${result.stderr}'.trim();
  if (text.isEmpty) return '$name exit=${result.exitCode}';
  return '$name exit=${result.exitCode}: $text';
}

Future<void> _removeLegacyStartupShortcut() async {
  if (!Platform.isWindows) return;

  try {
    final startupFolder =
        '${Platform.environment['APPDATA']}\\Microsoft\\Windows\\Start Menu\\Programs\\Startup';
    final shortcutPath = '$startupFolder\\Astral.lnk';
    final shortcut = File(shortcutPath);
    if (await shortcut.exists()) {
      await shortcut.delete();
    }
  } catch (e) {
    FileLogger().warning('Failed to remove legacy startup shortcut: $e');
  }
}

/// 删除 HKCU Run 键（旧实现用过的方案，现在仅作为回退方案使用）
Future<void> _deleteRunKey() async {
  try {
    await Process.run('reg', [
      'delete',
      _runKeyPath,
      '/v',
      _runValueName,
      '/f',
    ]);
  } catch (e) {
    FileLogger().warning('Failed to delete run key: $e');
  }
}

/// 写入 HKCU Run 键：不需要管理员权限，任何用户都能注册登录自启
Future<_CommandOutcome> _writeRunKey(String command) async {
  try {
    final result = await Process.run('reg', [
      'add',
      _runKeyPath,
      '/v',
      _runValueName,
      '/d',
      command,
      '/f',
    ]);
    if (result.exitCode != 0) {
      return _CommandOutcome(false, _describeCommand('reg add', result));
    }

    final query = await Process.run('reg', [
      'query',
      _runKeyPath,
      '/v',
      _runValueName,
    ]);
    if (query.exitCode != 0) {
      return _CommandOutcome(false, _describeCommand('reg query', query));
    }
    return const _CommandOutcome(true, null);
  } catch (e) {
    return _CommandOutcome(false, 'reg add exception: $e');
  }
}

/// 创建“登录时启动”的计划任务（ONLOGON）。
/// 需要管理员权限：`schtasks /create` 的 ONLOGON 任务在普通权限下会被拒绝访问。
Future<_CommandOutcome> _createLogonTask(String command) async {
  try {
    final result = await Process.run('schtasks', [
      '/create',
      '/tn',
      _taskName,
      '/tr',
      command,
      '/sc',
      'ONLOGON',
      '/rl',
      'HIGHEST',
      '/f',
    ]);
    if (result.exitCode != 0) {
      return _CommandOutcome(false, _describeCommand('schtasks create', result));
    }

    // 退出码为 0 也不能完全信任，再查询一次确认任务真的存在
    final query = await Process.run('schtasks', [
      '/query',
      '/tn',
      _taskName,
    ]);
    if (query.exitCode != 0) {
      return _CommandOutcome(
        false,
        _describeCommand('schtasks query', query),
      );
    }
    return const _CommandOutcome(true, null);
  } catch (e) {
    return _CommandOutcome(false, 'schtasks create exception: $e');
  }
}

Future<void> _deleteLogonTask() async {
  try {
    await Process.run('schtasks', ['/delete', '/tn', _taskName, '/f']);
  } catch (e) {
    FileLogger().warning('Failed to remove startup task: $e');
  }
}

/// 注册/注销开机自启。
///
/// 旧实现用 `schtasks /sc ONSTART /rl HIGHEST`，有两个硬伤：
/// 1. `ONSTART` 指“系统启动时（用户登录前）”，此时没有桌面会话，GUI 起不来；
///    且任务默认“仅在用户登录时运行”，开机那次被跳过之后也不会补跑。
/// 2. 创建 `ONSTART` 任务本身就需要提权，普通权限下必然“拒绝访问”，
///    而错误只在 debug 下打印，用户完全感知不到失败。
///
/// 现在改为：优先注册 `ONLOGON` 任务（登录后启动，本程序通常以管理员身份运行，
/// 可以创建成功）；若因权限不足创建失败，回退到 `HKCU\...\Run` 注册表项
/// （不需要管理员权限），并返回结果供 UI 提示，避免“开关显示已开启但实际无效”。
Future<StartupRegistrationResult> handleStartupSetting(bool enable) async {
  if (!Platform.isWindows) return const StartupRegistrationResult(
    StartupRegistrationStatus.notSupported,
  );

  final command = '"${Platform.resolvedExecutable}" --autostart';

  await _removeLegacyStartupShortcut();

  if (!enable) {
    await _deleteLogonTask();
    await _deleteRunKey();
    return const StartupRegistrationResult(
      StartupRegistrationStatus.disabled,
    );
  }

  final taskOutcome = await _createLogonTask(command);
  if (taskOutcome.ok) {
    // 任务计划程序可用时清掉 Run 键兜底，避免登录后重复启动
    await _deleteRunKey();
    return const StartupRegistrationResult(
      StartupRegistrationStatus.taskScheduler,
    );
  }

  FileLogger().warning(
    'Logon task registration failed, fall back to run key: ${taskOutcome.error}',
  );

  final runKeyOutcome = await _writeRunKey(command);
  if (runKeyOutcome.ok) {
    return const StartupRegistrationResult(
      StartupRegistrationStatus.runKey,
    );
  }

  final error = 'task: ${taskOutcome.error}; runKey: ${runKeyOutcome.error}';
  FileLogger().error('Failed to register startup: $error');
  return StartupRegistrationResult(StartupRegistrationStatus.failed, error);
}

class UrlSchemeRegistrar {
  /// 注册 URL scheme 到 Windows 注册表
  static Future<bool> registerUrlScheme() async {
    if (!Platform.isWindows) return true;

    try {
      final executablePath = Platform.resolvedExecutable;

      final commands = [
        [
          'add',
          'HKEY_CURRENT_USER\\Software\\Classes\\astral',
          '/ve',
          '/d',
          'URL:Astral Protocol',
          '/f',
        ],
        [
          'add',
          'HKEY_CURRENT_USER\\Software\\Classes\\astral',
          '/v',
          'URL Protocol',
          '/d',
          '',
          '/f',
        ],
        [
          'add',
          'HKEY_CURRENT_USER\\Software\\Classes\\astral\\DefaultIcon',
          '/ve',
          '/d',
          '"$executablePath",1',
          '/f',
        ],
        [
          'add',
          'HKEY_CURRENT_USER\\Software\\Classes\\astral\\shell\\open\\command',
          '/ve',
          '/d',
          '"$executablePath" "%1"',
          '/f',
        ],
      ];

      for (final command in commands) {
        final result = await Process.run('reg', command);
        if (result.exitCode != 0) {
          FileLogger().warning(
            'Failed to execute reg command: ${command.join(' ')}',
          );
          FileLogger().warning('Error: ${result.stderr}');
          return false;
        }
      }

      return true;
    } catch (e) {
      FileLogger().error('Error registering URL scheme: $e');
      return false;
    }
  }
}
