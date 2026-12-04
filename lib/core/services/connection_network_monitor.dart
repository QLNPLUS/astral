import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:astral/core/bootstrap/file_logger.dart';
import 'package:astral/core/perf/perf_counters.dart';
import 'package:astral/core/perf/perf_flags.dart';
import 'package:astral/core/services/notification_service.dart';
import 'package:astral/core/services/service_manager.dart';
import 'package:astral/core/states/connection_state.dart';
import 'package:astral/shared/utils/network/ip_utils.dart';
import 'package:astral/src/rust/api/simple.dart';

/// 连接成功后的网络状态轮询：IPv4 刷新、子网代理 CIDR、通知/桌面贴片时长。
class ConnectionNetworkMonitor {
  Timer? _timer;
  bool _busy = false;
  /// 1 秒心跳计数：优化开关全关时恒为 1，与原实现逐拍一致
  int _heartbeat = 0;
  int connectionDuration = 0;

  /// [PERF] 摘要窗口
  DateTime _summaryWindowStart = DateTime.now();
  Map<String, int> _lastSummarySnapshot = PerfCounters.instance.snapshot();

  bool get isActive => _timer != null;

  /// 当前生效的轮询间隔。
  ///
  /// 未开启任何优化时固定 1 秒，行为与原实现完全一致；
  /// - 优化 2：连接建立后前 10 秒仍是 1 秒，之后降到 3 秒；
  /// - 优化 3：窗口隐藏（托盘）时降到 10 秒。
  int get _requiredHeartbeats {
    final flags = PerfFlags.instance;
    final inBackground = ServiceManager().uiState.isInBackground.value;

    if (flags.backgroundThrottle.value && inBackground) {
      return 10;
    }
    if (flags.pollingThrottle.value) {
      return connectionDuration < 10 ? 1 : 3;
    }
    return 1;
  }

  void start() {
    _timer?.cancel();
    _heartbeat = 0;
    _summaryWindowStart = DateTime.now();
    _lastSummarySnapshot = PerfCounters.instance.snapshot();
    final flags = PerfFlags.instance;
    FileLogger().writeDiagnostic(
      '[PERF] monitor start interval=${_requiredHeartbeats}s '
      'dedupe=${flags.ipv4WriteDedupe.value} '
      'poll=${flags.pollingThrottle.value} '
      'bg=${flags.backgroundThrottle.value} '
      'probe=${flags.serverProbeVisibility.value}',
    );
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      _maybeWritePerfSummary();
      _heartbeat++;
      if (_heartbeat < _requiredHeartbeats) {
        PerfCounters.instance.pollingSkipped++;
        return;
      }
      _heartbeat = 0;
      unawaited(tick());
    });
  }

  /// 每 60 秒写一行 [PERF] 摘要；只在「诊断日志」开启时写，正常使用零开销。
  void _maybeWritePerfSummary() {
    if (!PerfFlags.instance.diagFileLog.value) return;
    final now = DateTime.now();
    final seconds = now.difference(_summaryWindowStart).inSeconds;
    if (seconds < 60) return;

    final current = PerfCounters.instance.snapshot();
    final delta = <String, int>{
      for (final entry in current.entries)
        entry.key: entry.value - (_lastSummarySnapshot[entry.key] ?? 0),
    };
    _lastSummarySnapshot = current;
    _summaryWindowStart = now;

    final hidden = ServiceManager().uiState.isInBackground.value;
    FileLogger().writeDiagnostic(
      '[PERF] hidden=$hidden interval=${_requiredHeartbeats}s '
      'window=${seconds}s ticks=${delta['pollingTicks'] ?? 0} '
      'skipped=${delta['pollingSkipped'] ?? 0} '
      'ffi=${delta['ffiCalls'] ?? 0} '
      'dbw=${delta['dbWrites'] ?? 0} '
      'dbws=${delta['dbWritesSkipped'] ?? 0}',
    );
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _busy = false;
    FileLogger().writeDiagnostic('[PERF] monitor stop');
  }

  void resetDuration() {
    connectionDuration = 0;
  }

  Future<void> tick() async {
    if (_busy) return;
    _busy = true;
    connectionDuration++;
    PerfCounters.instance.pollingTicks++;

    // 优化 3 生效且窗口在后台时，跳过只服务于界面的状态刷新
    final skipUiWork =
        PerfFlags.instance.backgroundThrottle.value &&
        ServiceManager().uiState.isInBackground.value &&
        !Platform.isAndroid;

    try {
      try {
        PerfCounters.instance.ffiCalls++;
        final runningInfo = await getRunningInfo();
        final data = jsonDecode(runningInfo);
        final ipv4 = extractIpv4Address(data);
        if (!skipUiWork && isValidRuntimeIpv4(ipv4)) {
          ServiceManager().networkConfig.updateIpv4(ipv4);
        }
      } catch (_) {
        // Keep last known IP if runtime info cannot be read.
      }

      try {
        PerfCounters.instance.ffiCalls++;
        final netStatus = await getNetworkStatus();
        final previousProxyCidrs = extractProxyCidrs();
        if (!skipUiWork) {
          ServiceManager().connectionState.netStatus.value = netStatus;
        }

        // 当 peer 子网代理路由发生变化时，刷新 Android VPN 路由。
        if (Platform.isAndroid &&
            !ServiceManager().networkConfigState.noTun.value) {
          final currentProxyCidrs = extractProxyCidrs();
          final changed =
              currentProxyCidrs.toSet().difference(previousProxyCidrs.toSet()).isNotEmpty ||
              previousProxyCidrs.toSet().difference(currentProxyCidrs.toSet()).isNotEmpty;
          if (changed) {
            await ServiceManager().vpn.start(
              ipv4Addr: ServiceManager().networkConfigState.ipv4.value,
              mtu: ServiceManager().networkConfigState.mtu.value,
              proxyCidrs: currentProxyCidrs,
            );
          }
        }
      } catch (_) {
        // Notification updates should continue even if network stats fail.
      }

      if (Platform.isAndroid &&
          ServiceManager().connectionState.connectionState.value ==
              CoState.connected) {
        final formattedDuration =
            NotificationService.formatDuration(connectionDuration);

        await ServiceManager().widgets.updateDuration(formattedDuration);

        if (ServiceManager()
            .appSettingsState
            .enableConnectionNotification
            .value) {
          await ServiceManager().notifications.showConnectionNotification(
            status: '已连接',
            ip: notificationDisplayIp(),
            duration: formattedDuration,
          );
        }
      }
    } finally {
      _busy = false;
    }
  }

  /// 从网络状态中提取子网代理路由
  static List<String> extractProxyCidrs() {
    final netStatus = ServiceManager().connectionState.netStatus.value;
    if (netStatus == null) return [];

    final cidrs = <String>[];
    for (final node in netStatus.nodes) {
      for (final cidr in node.proxyCidrs) {
        if (isValidCIDR(cidr) && !cidrs.contains(cidr)) {
          cidrs.add(cidr);
        }
      }
    }
    return cidrs;
  }

  /// 提取 IPv4 地址
  static String extractIpv4Address(Map<String, dynamic> data) {
    final virtualIpv4 = data['my_node_info']?['virtual_ipv4'];
    final addr =
        virtualIpv4?.isEmpty ?? true ? 0 : virtualIpv4['address']['addr'] ?? 0;
    return intToIp(addr);
  }

  static bool isValidRuntimeIpv4(String ip) {
    return ip.isNotEmpty && ip != '0.0.0.0';
  }

  static String notificationDisplayIp() {
    final ipv4 = ServiceManager().networkConfigState.ipv4.value;
    return isValidRuntimeIpv4(ipv4) ? ipv4 : '获取中...';
  }
}
