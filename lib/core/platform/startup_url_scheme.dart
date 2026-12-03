import 'dart:convert';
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

/// 读取已注册的计划任务 XML；任务不存在或读取失败时返回 null。
///
/// `schtasks /xml` 的输出是 UTF-16，按原始字节读取后再自行解码，
/// 避免 systemEncoding 把 XML 解成乱码导致无法校验。
Future<String?> _queryTaskXml() async {
  try {
    final process = await Process.start('schtasks', [
      '/query',
      '/tn',
      _taskName,
      '/xml',
    ]);
    final stdoutFuture = process.stdout.expand((chunk) => chunk).toList();
    final stderrFuture = process.stderr.expand((chunk) => chunk).toList();
    final exitCode = await process.exitCode;
    final stdout = await stdoutFuture;
    await stderrFuture;
    if (exitCode != 0) return null;
    return _decodeTaskXml(stdout);
  } catch (e) {
    FileLogger().warning('Failed to query startup task xml: $e');
    return null;
  }
}

String _decodeTaskXml(List<int> bytes) {
  if (bytes.length >= 2) {
    if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16(bytes, from: 2, littleEndian: true);
    }
    if (bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16(bytes, from: 2, littleEndian: false);
    }
  }
  return utf8.decode(bytes, allowMalformed: true);
}

String _decodeUtf16(
  List<int> bytes, {
  required int from,
  required bool littleEndian,
}) {
  final buffer = StringBuffer();
  for (var i = from; i + 1 < bytes.length; i += 2) {
    final low = littleEndian ? bytes[i] : bytes[i + 1];
    final high = littleEndian ? bytes[i + 1] : bytes[i];
    buffer.writeCharCode((high << 8) | low);
  }
  return buffer.toString();
}

/// 任务计划程序接受的 XML 是 UTF-16 编码，这里手工编码成带 BOM 的 UTF-16LE。
List<int> _encodeUtf16Le(String text) {
  final bytes = <int>[0xFF, 0xFE];
  for (final unit in text.codeUnits) {
    bytes
      ..add(unit & 0xFF)
      ..add((unit >> 8) & 0xFF);
  }
  return bytes;
}

Future<File> _writeTaskXmlFile(String xml) async {
  final file = File('${Directory.systemTemp.path}/astral_startup_task.xml');
  await file.writeAsBytes(_encodeUtf16Le(xml), flush: true);
  return file;
}

Future<String?> _currentUserSid() async {
  // 用绝对路径，避免在 Git Bash 等环境下 PATH 里的同名工具抢先命中
  final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
  try {
    // whoami 的输出跟随控制台代码页（中文系统是 GBK），按 UTF-8 解码会抛
    // FormatException 导致 SID 读不到；SID 本身是纯 ASCII，用 latin1
    // 按字节直译即可安全匹配。
    final result = await Process.run(
      '$systemRoot\\System32\\whoami.exe',
      ['/user', '/fo', 'csv'],
      stdoutEncoding: latin1,
    );
    if (result.exitCode != 0) {
      _startupLog(
        'sid: whoami exit=${result.exitCode} stderr=${result.stderr}',
      );
      return null;
    }
    final match = RegExp(
      r'S-1-[0-9]+-[0-9-]+',
    ).firstMatch(result.stdout.toString());
    return match?.group(0);
  } catch (e) {
    _startupLog('sid: exception $e');
    FileLogger().warning('Failed to read current user sid: $e');
    return null;
  }
}

/// 生成计划任务 XML。
///
/// schtasks 命令行只能建出「登录时启动」的骨架，电池策略、补跑与执行超时
/// 都会被填成默认值，其中默认的 `DisallowStartIfOnBatteries=true` 会让
/// 笔记本在电池供电时完全不启动。所以这里用 XML 导入来写全这些设置。
String _buildTaskXml({
  required String executablePath,
  required String userSid,
}) {
  final command = '"${_escapeXml(executablePath)}"';
  return '''<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Astral 自动启动（用户登录时运行）</Description>
  </RegistrationInfo>
  <Principals>
    <Principal id="Author">
      <UserId>$userSid</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>7</Priority>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
  </Settings>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>$userSid</UserId>
    </LogonTrigger>
  </Triggers>
  <Actions Context="Author">
    <Exec>
      <Command>$command</Command>
      <Arguments>--autostart</Arguments>
    </Exec>
  </Actions>
</Task>
''';
}

bool _matchesDesiredTaskConfig(String xml) {
  final text = _unescapeXml(xml);
  // schtasks 回读时不会回写 StopIfGoingOnBatteries，只校验能稳定读到的项
  return text.contains(Platform.resolvedExecutable) &&
      text.contains('<LogonTrigger') &&
      !text.contains('<BootTrigger') &&
      _hasTaskSetting(text, 'DisallowStartIfOnBatteries', 'false') &&
      _hasTaskSetting(text, 'StartWhenAvailable', 'true');
}

bool _hasTaskSetting(String xml, String name, String value) =>
    RegExp('<$name>$value</$name>').hasMatch(xml);

String _escapeXml(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

String _unescapeXml(String value) => value
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&amp;', '&');

/// 创建（或修正）「登录时启动」的计划任务。
///
/// 已是期望配置时直接复用，不再重建：旧实现每次启动都 `/f` 重建任务，
/// 会把用户手工调整过的任务（触发器、电池策略等）覆盖掉。
Future<_CommandOutcome> _createLogonTask() async {
  final elevation = await _elevationState();
  _startupLog(
    'createLogonTask: begin token=$elevation exe=${Platform.resolvedExecutable}',
  );

  final existing = await _queryTaskXml();
  _startupLog(
    'createLogonTask: existing task = '
    '${existing == null ? 'none' : (_matchesDesiredTaskConfig(existing) ? 'ok' : 'mismatch')}',
  );
  if (existing != null && _matchesDesiredTaskConfig(existing)) {
    return const _CommandOutcome(true, null);
  }

  final userSid = await _currentUserSid();
  _startupLog('createLogonTask: sid = $userSid');
  if (userSid == null) {
    return const _CommandOutcome(false, 'whoami: 无法读取当前用户 SID');
  }

  File? xmlFile;
  try {
    xmlFile = await _writeTaskXmlFile(
      _buildTaskXml(
        executablePath: Platform.resolvedExecutable,
        userSid: userSid,
      ),
    );
    _startupLog('createLogonTask: xml -> ${xmlFile.path}');
    final result = await Process.run('schtasks', [
      '/create',
      '/tn',
      _taskName,
      '/xml',
      xmlFile.path,
      '/f',
    ]);
    _startupLog(
      'createLogonTask: schtasks exit=${result.exitCode} '
      'stdout="${result.stdout}" stderr="${result.stderr}"',
    );
    if (result.exitCode != 0) {
      return _CommandOutcome(
        false,
        _describeCommand('schtasks create', result),
      );
    }
  } catch (e) {
    _startupLog('createLogonTask: exception $e');
    return _CommandOutcome(false, 'schtasks create exception: $e');
  } finally {
    try {
      final file = xmlFile;
      if (file != null) await file.delete();
    } catch (_) {
      // 临时文件清理失败不影响注册结果
    }
  }

  // 退出码为 0 也不能完全信任，回读任务确认关键设置真的写进去了
  final created = await _queryTaskXml();
  final verified = created != null && _matchesDesiredTaskConfig(created);
  _startupLog('createLogonTask: verify = $verified');
  if (!verified) {
    return const _CommandOutcome(false, 'schtasks: 任务写入后校验不通过');
  }
  return const _CommandOutcome(true, null);
}

Future<_CommandOutcome> _deleteLogonTask() async {
  try {
    final result = await Process.run('schtasks', [
      '/delete',
      '/tn',
      _taskName,
      '/f',
    ]);
    if (result.exitCode == 0) return const _CommandOutcome(true, null);

    // 任务本来就不存在时删除会失败，用查询结果兜底判定
    final existing = await _queryTaskXml();
    if (existing == null) return const _CommandOutcome(true, null);
    return _CommandOutcome(false, _describeCommand('schtasks delete', result));
  } catch (e) {
    return _CommandOutcome(false, 'schtasks delete exception: $e');
  }
}

/// 开机自启的诊断日志：Release 版也会写，便于排查注册失败。
/// 写入 exe 同目录下的 log/startup.log，失败时静默忽略。
void _startupLog(String message) {
  try {
    final executableDir = File(Platform.resolvedExecutable).parent.path;
    final logDir = Directory('$executableDir${Platform.pathSeparator}log');
    if (!logDir.existsSync()) {
      logDir.createSync(recursive: true);
    }
    final logFile = File('${logDir.path}${Platform.pathSeparator}startup.log');
    if (logFile.existsSync() && logFile.lengthSync() > 1024 * 1024) {
      logFile.writeAsStringSync('', flush: true);
    }
    logFile.writeAsStringSync(
      '[${DateTime.now().toIso8601String()}] $message\n',
      mode: FileMode.append,
      flush: true,
    );
  } catch (_) {
    // 诊断日志写入失败不影响主流程
  }
}

/// 判断当前进程是否以管理员令牌运行（S-1-16-12288 = High Mandatory Level）。
Future<String> _elevationState() async {
  final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
  try {
    final result = await Process.run('$systemRoot\\System32\\whoami.exe', [
      '/groups',
    ]);
    if (result.exitCode != 0) return 'unknown(whoami exit=${result.exitCode})';
    return result.stdout.toString().contains('S-1-16-12288')
        ? 'elevated'
        : 'not-elevated';
  } catch (e) {
    return 'unknown($e)';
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
  if (!Platform.isWindows) {
    return const StartupRegistrationResult(
      StartupRegistrationStatus.notSupported,
    );
  }

  final command = '"${Platform.resolvedExecutable}" --autostart';

  await _removeLegacyStartupShortcut();

  if (!enable) {
    final taskOutcome = await _deleteLogonTask();
    await _deleteRunKey();
    if (!taskOutcome.ok) {
      FileLogger().error('Failed to disable startup: ${taskOutcome.error}');
      return StartupRegistrationResult(
        StartupRegistrationStatus.failed,
        taskOutcome.error,
      );
    }
    return const StartupRegistrationResult(
      StartupRegistrationStatus.disabled,
    );
  }

  _startupLog('handleStartupSetting: enable=$enable');
  final taskOutcome = await _createLogonTask();
  if (taskOutcome.ok) {
    // 任务计划程序可用时清掉 Run 键兜底，避免登录后重复启动
    await _deleteRunKey();
    _startupLog('handleStartupSetting: task registered');
    return const StartupRegistrationResult(
      StartupRegistrationStatus.taskScheduler,
    );
  }

  _startupLog(
    'handleStartupSetting: task failed -> ${taskOutcome.error}',
  );
  FileLogger().warning(
    'Logon task registration failed, fall back to run key: ${taskOutcome.error}',
  );

  final runKeyOutcome = await _writeRunKey(command);
  _startupLog('handleStartupSetting: runKey ok=${runKeyOutcome.ok}');
  if (runKeyOutcome.ok) {
    // 把计划任务失败的原因一并带回 UI，避免「无管理员权限」这种猜测性提示
    return StartupRegistrationResult(
      StartupRegistrationStatus.runKey,
      taskOutcome.error,
    );
  }

  final error = 'task: ${taskOutcome.error}; runKey: ${runKeyOutcome.error}';
  FileLogger().error('Failed to register startup: $error');
  _startupLog('handleStartupSetting: failed -> $error');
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
