import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class OutboundInterface extends ConsumerWidget {
  const OutboundInterface({super.key});

  static const _automatic = '';
  static const _ethernet = '以太网';
  static const _wifi = 'WLAN';
  static const _options = [_automatic, _ethernet, _wifi];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final patchConfig = ref.watch(patchClashConfigProvider);
    final configuredInterface = patchConfig.interfaceName;
    final selectedInterface = _options.contains(configuredInterface)
        ? configuredInterface
        : _automatic;
    final textStyle = context.textTheme.titleSmall;

    String labelFor(String value) {
      return switch (value) {
        _ethernet => appLocalizations.outboundInterfaceEthernet,
        _wifi => appLocalizations.outboundInterfaceWifi,
        _ => appLocalizations.outboundInterfaceAuto,
      };
    }

    return SizedBox(
      height: getWidgetHeight(1),
      child: CommonCard(
        info: Info(
          label: appLocalizations.outboundInterface,
          iconData: Icons.alt_route,
        ),
        child: Padding(
          padding: baseInfoEdgeInsets.copyWith(top: 4, bottom: 8),
          child: CommonTabBar<String>(
            children: {
              for (final option in _options)
                option: Center(
                  child: Text(labelFor(option), style: textStyle),
                ),
            },
            groupValue: selectedInterface,
            onValueChanged: (value) {
              if (value == null || value == selectedInterface) {
                return;
              }
              if (patchConfig.tun.enable) {
                context.showNotifier(
                  appLocalizations.outboundInterfaceDisableTip,
                );
                return;
              }
              ref.read(patchClashConfigProvider.notifier).update(
                (state) => state.copyWith(interfaceName: value),
              );
              context.showNotifier(appLocalizations.outboundInterfaceSavedTip);
            },
            thumbColor: context.colorScheme.secondaryContainer,
          ),
        ),
      ),
    );
  }
}
