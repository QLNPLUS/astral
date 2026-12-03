import 'package:astral/core/bootstrap/file_logger.dart';
import 'package:astral/core/platform/startup_url_scheme.dart';
import 'package:window_manager/window_manager.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:astral/core/services/service_manager.dart';

class WindowManagerUtils {
  /// 是否需要在启动时隐藏窗口（自动启动，或用户开启了“启动后最小化”）
  static bool _shouldStartHidden() {
    final services = ServiceManager();
    return isAutostart || services.startupState.startupMinimize.value;
  }

  static Future<void> initializeWindow() async {
    // 检查当前平台是否为 Windows、MacOS 或 Linux
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      // 确保窗口管理器已初始化
      await windowManager.ensureInitialized();
      windowManager.setIcon('assets/logo.png');

      // 设置窗口标题为当前应用名称
      windowManager.setTitle(ServiceManager().appSettingsState.appName.value);
      // 定义窗口选项配置
      final windowOptions = WindowOptions(
        size: Size(960, 540),
        // 设置窗口最小大小为 300x300
        minimumSize: Size(200, 300),
        // 设置窗口居中显示
        center: true,
        // 设置窗口标题
        title: ServiceManager().appSettingsState.appName.value,
        // 设置标题栏样式为隐藏
        titleBarStyle: TitleBarStyle.hidden,
        // 设置窗口背景为透明
        backgroundColor: Colors.transparent,
        // 设置是否在任务栏显示
        skipTaskbar: false,
      );

      // 只在这里应用窗口选项，不在这里显示/隐藏窗口。
      // 原因：这段代码跑在 runApp() 之前，此时还没有渲染任何一帧，
      // 而 window_manager 0.4.x 的 waitUntilReadyToShow 回调是同步立即执行的
      // （native 侧仅创建 TaskbarList，并不会等“窗口就绪”），
      // 所以在回调里 hide() 等于对尚未显示的窗口做无效操作；
      // 更关键的是 Windows runner 首帧后还会无条件 Show() 窗口
      // （见 windows/runner/flutter_window.cpp），hide() 会被覆盖，
      // “启动后最小化”因此完全失效。
      // 现在 runner 不再自动显示窗口，可见性统一由首帧之后决定。
      await windowManager.waitUntilReadyToShow(windowOptions, null);

      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await _applyStartupVisibility();
      });

      await windowManager.setPreventClose(true);

      final startupResult = await handleStartupSetting(
        ServiceManager().startupState.startup.value,
      );
      if (!startupResult.succeeded) {
        FileLogger().error(
          'Startup registration reconcile failed: $startupResult',
        );
      }
    }
  }

  /// 在首帧渲染之后决定窗口是显示还是隐藏到托盘。
  /// 放在首帧之后，才能保证 hide() 不会被 runner 的首次 Show() 覆盖。
  static Future<void> _applyStartupVisibility() async {
    final services = ServiceManager();

    try {
      if (_shouldStartHidden()) {
        services.uiState.setBackground(true);
        await windowManager.hide();
        return;
      }

      services.uiState.setBackground(false);
      await windowManager.show();
      await windowManager.focus();
    } catch (e) {
      // 兜底：这里出任何问题都要保证窗口能被看到，避免“进程在跑却看不见窗口”
      FileLogger().error('Apply startup visibility failed: $e');
      await windowManager.show();
    }
  }
}
