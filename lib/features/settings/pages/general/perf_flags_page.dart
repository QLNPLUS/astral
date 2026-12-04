import 'dart:async';

import 'package:astral/core/bootstrap/file_logger.dart';
import 'package:astral/core/perf/perf_counters.dart';
import 'package:astral/core/perf/perf_flags.dart';
import 'package:astral/core/ui/app_snack_bars.dart';
import 'package:astral/core/ui/base_settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 性能优化与诊断日志开关。
///
/// 所有开关默认关闭；关闭时应用走原有代码路径，行为与未引入本页时一致。
class PerfFlagsPage extends BaseStatefulSettingsPage {
  const PerfFlagsPage({super.key});

  @override
  BaseStatefulSettingsPageState<PerfFlagsPage> createState() =>
      _PerfFlagsPageState();
}

class _PerfFlagsPageState extends BaseStatefulSettingsPageState<PerfFlagsPage> {
  @override
  String get title => '性能与诊断（实验）';

  Timer? _sampleTimer;
  Map<String, int> _last = PerfCounters.instance.snapshot();
  Map<String, double> _rates = const {};

  @override
  void initState() {
    super.initState();
    _last = PerfCounters.instance.snapshot();
    _sampleTimer = Timer.periodic(const Duration(seconds: 1), (_) => _sample());
  }

  @override
  void dispose() {
    _sampleTimer?.cancel();
    super.dispose();
  }

  void _sample() {
    final now = PerfCounters.instance.snapshot();
    if (!mounted) return;
    setState(() {
      _rates = {
        for (final entry in now.entries)
          entry.key: (entry.value - (_last[entry.key] ?? 0)).toDouble(),
      };
      _last = now;
    });
  }

  Future<void> _apply(Future<bool> action, {String? okMessage}) async {
    final saved = await action;
    if (!mounted) return;
    if (!saved) {
      AppSnackBars.error(context, '保存失败', '配置文件写入失败，本次修改可能不会保留');
    } else if (okMessage != null) {
      AppSnackBars.success(context, '已保存', okMessage);
    }
  }

  Future<void> _disableAll() async {
    await PerfFlags.instance.disableAll();
    await FileLogger().setEnabled(false);
    if (!mounted) return;
    AppSnackBars.info(
      context,
      '已全部关闭',
      '所有优化与诊断日志开关已关闭，行为恢复到默认状态',
    );
  }

  void _copyState() {
    final buffer = StringBuffer()
      ..writeln('perf_flags: ${PerfFlags.instance.configPath}')
      ..writeln('safeMode: ${PerfFlags.instance.safeMode}')
      ..writeln('优化 1 ipv4WriteDedupe: ${PerfFlags.instance.ipv4WriteDedupe.value}')
      ..writeln('优化 2 pollingThrottle: ${PerfFlags.instance.pollingThrottle.value}')
      ..writeln(
        '优化 3 backgroundThrottle: ${PerfFlags.instance.backgroundThrottle.value}',
      )
      ..writeln(
        '优化 4 serverProbeVisibility: ${PerfFlags.instance.serverProbeVisibility.value}',
      )
      ..writeln('诊断 文件日志: ${PerfFlags.instance.diagFileLog.value}')
      ..writeln('诊断 UDP 落盘: ${PerfFlags.instance.diagUdpToFile.value}')
      ..writeln('诊断 级别: ${PerfFlags.instance.diagLevel.value.key}')
      ..writeln('累计计数: ${PerfCounters.instance.snapshot()}');
    Clipboard.setData(ClipboardData(text: buffer.toString()));
    AppSnackBars.success(context, '已复制', '当前开关与计数已复制到剪贴板');
  }

  double _rate(String key) => _rates[key] ?? 0;

  @override
  Widget buildContent(BuildContext context) {
    final flags = PerfFlags.instance;

    return ListView(
      padding: const EdgeInsets.all(16.0),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12.0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    '全部开关默认关闭：关闭时应用走原有逻辑，行为与之前完全一致。'
                    '开启后才会改变行为，出现异常直接关掉即可恢复；'
                    '也可以删除 data/perf_flags.json 后重启，或用 --safe-perf 启动强制全关。',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ),

        buildSettingsCard(
          context: context,
          header: '性能优化',
          children: [
            SwitchListTile(
              title: const Text('优化 1：IPv4 去重写库'),
              subtitle: const Text('IP 没有变化时跳过数据库写入（约省掉每小时 3600 次写事务）'),
              value: flags.ipv4WriteDedupe.value,
              onChanged: (value) =>
                  _apply(flags.setIpv4WriteDedupe(value)),
            ),
            buildDivider(),
            SwitchListTile(
              title: const Text('优化 2：轮询降频（1 秒 → 3 秒）'),
              subtitle: const Text('连接建立 10 秒后降低状态轮询频率，减少 FFI 调用与 JSON 解析'),
              value: flags.pollingThrottle.value,
              onChanged: (value) =>
                  _apply(flags.setPollingThrottle(value)),
            ),
            buildDivider(),
            SwitchListTile(
              title: const Text('优化 3：后台（托盘）降频'),
              subtitle: const Text('窗口隐藏时轮询降到 10 秒，并暂停只用于界面的状态刷新'),
              value: flags.backgroundThrottle.value,
              onChanged: (value) =>
                  _apply(flags.setBackgroundThrottle(value)),
            ),
            buildDivider(),
            SwitchListTile(
              title: const Text('优化 4：服务器探测仅在可见时'),
              subtitle: const Text('只在「服务器」页可见时探测在线状态，间隔 30 秒 → 60 秒'),
              value: flags.serverProbeVisibility.value,
              onChanged: (value) =>
                  _apply(flags.setServerProbeVisibility(value)),
            ),
          ],
        ),

        buildSettingsCard(
          context: context,
          header: '诊断日志',
          children: [
            SwitchListTile(
              title: const Text('写入文件日志（Release 生效）'),
              subtitle: Text('输出到 ${FileLogger().logDirectoryPath}，按天命名，超过 10MB 轮转'),
              value: flags.diagFileLog.value,
              onChanged: (value) async {
                await _apply(flags.setDiagFileLog(value));
                await FileLogger().setEnabled(value);
              },
            ),
            buildDivider(),
            SwitchListTile(
              title: const Text('UDP 日志同时落盘'),
              subtitle: const Text('把 Rust 侧的日志同步写到 log/udp.log，保留内存日志之外的记录'),
              value: flags.diagUdpToFile.value,
              onChanged: (value) => _apply(flags.setDiagUdpToFile(value)),
            ),
            buildDivider(),
            ListTile(
              title: const Text('文件日志级别'),
              subtitle: const Text('Debug 构建始终输出全部级别'),
              trailing: DropdownButton<LogLevel>(
                value: flags.diagLevel.value,
                underline: const SizedBox.shrink(),
                items: [
                  for (final level in LogLevel.values)
                    DropdownMenuItem(value: level, child: Text(level.label)),
                ],
                onChanged: (level) {
                  if (level == null) return;
                  _apply(flags.setDiagLevel(level));
                },
              ),
            ),
          ],
        ),

        buildSettingsCard(
          context: context,
          header: '实时计数（本页打开时每秒刷新）',
          children: [
            _counterTile(
              context,
              title: '轮询 / 秒',
              total: PerfCounters.instance.pollingTicks,
              rate: _rate('pollingTicks'),
            ),
            buildDivider(),
            _counterTile(
              context,
              title: '因节流跳过 / 秒',
              total: PerfCounters.instance.pollingSkipped,
              rate: _rate('pollingSkipped'),
            ),
            buildDivider(),
            _counterTile(
              context,
              title: 'FFI 调用 / 秒',
              total: PerfCounters.instance.ffiCalls,
              rate: _rate('ffiCalls'),
            ),
            buildDivider(),
            _counterTile(
              context,
              title: '数据库写入 / 秒',
              total: PerfCounters.instance.dbWrites,
              rate: _rate('dbWrites'),
            ),
            buildDivider(),
            _counterTile(
              context,
              title: '跳过写库 / 秒',
              total: PerfCounters.instance.dbWritesSkipped,
              rate: _rate('dbWritesSkipped'),
            ),
          ],
        ),

        const SizedBox(height: 8),
        FilledButton.tonalIcon(
          onPressed: _disableAll,
          icon: const Icon(Icons.restore),
          label: const Text('全部关闭（恢复原行为）'),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _copyState,
          icon: const Icon(Icons.copy),
          label: const Text('复制当前状态'),
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8.0),
          child: Text(
            '配置文件：${flags.configPath}',
            style: const TextStyle(fontSize: 11),
          ),
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _counterTile(
    BuildContext context, {
    required String title,
    required int total,
    required double rate,
  }) {
    return ListTile(
      dense: true,
      title: Text(title),
      subtitle: Text('累计 $total'),
      trailing: Text(
        rate.toStringAsFixed(2),
        style: Theme.of(context).textTheme.titleMedium,
      ),
    );
  }
}
