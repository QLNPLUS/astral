/// 轻量计数器：用于在设置页对比「开关开/关」时的实际工作量。
///
/// 只做自增与读取，没有定时器、没有信号订阅，常驻成本可以忽略；
/// 设置页打开时自行按秒采样差值即可。
class PerfCounters {
  PerfCounters._internal();

  static final PerfCounters instance = PerfCounters._internal();

  /// 网络状态轮询实际执行的次数
  int pollingTicks = 0;

  /// 因节流而跳过的轮询次数
  int pollingSkipped = 0;

  /// 调用 Rust FFI 的次数（getRunningInfo / getNetworkStatus）
  int ffiCalls = 0;

  /// 实际写入数据库的次数
  int dbWrites = 0;

  /// 因值未变化而被跳过的写库次数（优化 1 生效时才会增长）
  int dbWritesSkipped = 0;

  Map<String, int> snapshot() => {
    'pollingTicks': pollingTicks,
    'pollingSkipped': pollingSkipped,
    'ffiCalls': ffiCalls,
    'dbWrites': dbWrites,
    'dbWritesSkipped': dbWritesSkipped,
  };

  void reset() {
    pollingTicks = 0;
    pollingSkipped = 0;
    ffiCalls = 0;
    dbWrites = 0;
    dbWritesSkipped = 0;
  }
}
