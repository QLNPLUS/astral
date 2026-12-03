import 'package:flutter/material.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:astral/generated/locale_keys.g.dart';
import 'package:astral/core/platform/startup_url_scheme.dart';
import 'package:astral/core/services/service_manager.dart';
import 'package:astral/core/ui/app_snack_bars.dart';
import 'package:astral/core/ui/base_settings_page.dart';

class StartupPage extends BaseSettingsPage {
  const StartupPage({super.key});

  @override
  String get title => LocaleKeys.startup_related.tr();

  @override
  Widget buildContent(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16.0),
      children: [
        buildSettingsCard(
          context: context,
          children: [
            SwitchListTile(
              title: Text(LocaleKeys.startup_on_boot.tr()),
              subtitle: Text(LocaleKeys.startup_on_boot_desc.tr()),
              value: ServiceManager().startupState.startup.value,
              onChanged: (value) async {
                final result =
                    await ServiceManager().appSettings.setStartup(value);
                if (!context.mounted) return;
                _showStartupFeedback(context, result);
              },
            ),
            SwitchListTile(
              title: Text(LocaleKeys.startup_minimize.tr()),
              subtitle: Text(LocaleKeys.startup_minimize_desc.tr()),
              value: ServiceManager().startupState.startupMinimize.value,
              onChanged: (value) {
                ServiceManager().appSettings.setStartupMinimize(value);
              },
            ),
            SwitchListTile(
              title: Text(LocaleKeys.startup_auto_connect.tr()),
              subtitle: Text(LocaleKeys.startup_auto_connect_desc.tr()),
              value: ServiceManager().startupState.startupAutoConnect.value,
              onChanged: (value) {
                ServiceManager().appSettings.setStartupAutoConnect(value);
              },
            ),
          ],
        ),
        const SizedBox(height: 16),
        buildSettingsCard(
          context: context,
          header: LocaleKeys.startup_description.tr(),
          children: [
            ListTile(
              title: Text(LocaleKeys.startup_on_boot_title.tr()),
              subtitle: Text(LocaleKeys.startup_on_boot_info.tr()),
              leading: const Icon(Icons.power_settings_new),
            ),
            buildDivider(),
            ListTile(
              title: Text(LocaleKeys.startup_minimize_title.tr()),
              subtitle: Text(LocaleKeys.startup_minimize_info.tr()),
              leading: const Icon(Icons.minimize),
            ),
            buildDivider(),
            ListTile(
              title: Text(LocaleKeys.startup_auto_connect_title.tr()),
              subtitle: Text(LocaleKeys.startup_auto_connect_info.tr()),
              leading: const Icon(Icons.play_arrow),
            ),
          ],
        ),
      ],
    );
  }

  /// 注册结果反馈：旧实现把失败信息只在 debug 里打印，
  /// Release 下用户完全看不到，于是出现“开关是开的、开机却没启动”的假象。
  void _showStartupFeedback(
    BuildContext context,
    StartupRegistrationResult result,
  ) {
    switch (result.status) {
      case StartupRegistrationStatus.taskScheduler:
        AppSnackBars.show(
          context,
          title: LocaleKeys.startup_register_ok_title.tr(),
          message: LocaleKeys.startup_register_ok_message.tr(),
          backgroundColor: Colors.green.shade700,
          icon: Icons.check_circle_outline,
        );
        return;
      case StartupRegistrationStatus.runKey:
        AppSnackBars.show(
          context,
          title: LocaleKeys.startup_register_run_key_title.tr(),
          message: _withDetail(
            LocaleKeys.startup_register_run_key_message.tr(),
            result.error,
          ),
          backgroundColor: Colors.orange.shade800,
          icon: Icons.info_outline,
        );
        return;
      case StartupRegistrationStatus.failed:
        AppSnackBars.show(
          context,
          title: LocaleKeys.startup_register_failed_title.tr(),
          message: _withDetail(
            LocaleKeys.startup_register_failed_message.tr(),
            result.error,
          ),
          backgroundColor: Theme.of(context).colorScheme.error,
          icon: Icons.error_outline,
        );
        return;
      case StartupRegistrationStatus.disabled:
      case StartupRegistrationStatus.notSupported:
        return;
    }
  }

  /// 把系统返回的原始错误附在提示后面，便于用户反馈问题时定位。
  String _withDetail(String message, String? detail) {
    if (detail == null || detail.isEmpty) return message;
    return '$message\n\n$detail';
  }
}
