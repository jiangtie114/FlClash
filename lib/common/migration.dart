import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

MigrationData migrateDashboardWidgetsToV2(MigrationData data) {
  final configMap = data.configMap;
  final appSettingProps = configMap?['appSettingProps'];
  if (configMap == null || appSettingProps is! Map<String, Object?>) {
    return data;
  }
  final dashboardWidgets = appSettingProps['dashboardWidgets'];
  if (dashboardWidgets is! List ||
      dashboardWidgets.contains(DashboardWidget.tunMtu.name)) {
    return data;
  }
  final migratedDashboardWidgets = List<Object?>.from(dashboardWidgets);
  final tunButtonIndex = migratedDashboardWidgets.indexOf(
    DashboardWidget.tunButton.name,
  );
  migratedDashboardWidgets.insert(
    tunButtonIndex >= 0 ? tunButtonIndex + 1 : migratedDashboardWidgets.length,
    DashboardWidget.tunMtu.name,
  );
  final migratedAppSettingProps = Map<String, Object?>.from(appSettingProps)
    ..['dashboardWidgets'] = migratedDashboardWidgets;
  final migratedConfigMap = Map<String, Object?>.from(configMap)
    ..['appSettingProps'] = migratedAppSettingProps;
  return data.copyWith(configMap: migratedConfigMap);
}

MigrationData migrateDashboardWidgetsToV3(MigrationData data) {
  final configMap = data.configMap;
  final appSettingProps = configMap?['appSettingProps'];
  if (configMap == null || appSettingProps is! Map<String, Object?>) {
    return data;
  }
  final dashboardWidgets = appSettingProps['dashboardWidgets'];
  if (dashboardWidgets is! List ||
      dashboardWidgets.contains(DashboardWidget.outboundInterface.name)) {
    return data;
  }
  final migratedDashboardWidgets = List<Object?>.from(dashboardWidgets);
  final tunMtuIndex = migratedDashboardWidgets.indexOf(
    DashboardWidget.tunMtu.name,
  );
  final tunButtonIndex = migratedDashboardWidgets.indexOf(
    DashboardWidget.tunButton.name,
  );
  final insertIndex = tunMtuIndex >= 0
      ? tunMtuIndex + 1
      : tunButtonIndex >= 0
      ? tunButtonIndex + 1
      : migratedDashboardWidgets.length;
  migratedDashboardWidgets.insert(
    insertIndex,
    DashboardWidget.outboundInterface.name,
  );
  final migratedAppSettingProps = Map<String, Object?>.from(appSettingProps)
    ..['dashboardWidgets'] = migratedDashboardWidgets;
  final migratedConfigMap = Map<String, Object?>.from(configMap)
    ..['appSettingProps'] = migratedAppSettingProps;
  return data.copyWith(configMap: migratedConfigMap);
}

class Migration {
  static Migration? _instance;
  late int _oldVersion;

  Migration._internal();

  final currentVersion = 3;

  factory Migration() {
    _instance ??= Migration._internal();
    return _instance!;
  }

  Future<Config> migrationIfNeeded(
    Map<String, Object?>? configMap, {
    required Future<Config> Function(MigrationData data) sync,
  }) async {
    _oldVersion = await preferences.getVersion();
    if (_oldVersion == currentVersion) {
      try {
        return Config.realFromJson(configMap);
      } catch (_) {
        final isV0 = configMap?['proxiesStyle'] != null;
        if (isV0) {
          _oldVersion = 0;
        } else {
          throw 'Local data is damaged. A reset is required to fix this issue.';
        }
      }
    }
    MigrationData data = MigrationData(configMap: configMap);
    if (_oldVersion == 0 && configMap != null) {
      final clashConfigMap = await preferences.getClashConfigMap();
      if (clashConfigMap != null) {
        configMap['patchClashConfig'] = clashConfigMap;
        await preferences.clearClashConfig();
      }
      data = await _oldToNow(configMap);
    }
    if (_oldVersion <= 1) {
      data = migrateDashboardWidgetsToV2(data);
    }
    if (_oldVersion <= 2) {
      data = migrateDashboardWidgetsToV3(data);
    }
    final res = await sync(data);
    await preferences.setVersion(currentVersion);
    return res;
  }

  Future<MigrationData> _oldToNow(Map<String, Object?> configMap) async {
    return oldToNowTask(configMap);
  }
}

final migration = Migration();
