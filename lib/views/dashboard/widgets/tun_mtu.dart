import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class TunMtu extends ConsumerWidget {
  const TunMtu({super.key});

  static const _defaultValue = 0;
  static const _fixedValue = 1500;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final tun = ref.watch(
      patchClashConfigProvider.select((state) => state.tun),
    );
    final selectedValue = tun.mtu == _fixedValue
        ? _fixedValue
        : _defaultValue;
    final textStyle = context.textTheme.titleSmall;

    return SizedBox(
      height: getWidgetHeight(1),
      child: CommonCard(
        info: Info(
          label: appLocalizations.tunMtu,
          iconData: Icons.straighten,
        ),
        child: Padding(
          padding: baseInfoEdgeInsets.copyWith(top: 4, bottom: 8),
          child: CommonTabBar<int>(
            children: {
              _defaultValue: Center(
                child: Text(
                  appLocalizations.defaultText,
                  style: textStyle,
                ),
              ),
              _fixedValue: Center(
                child: Text(
                  _fixedValue.toString(),
                  style: textStyle,
                ),
              ),
            },
            groupValue: selectedValue,
            onValueChanged: (value) {
              if (value == null || value == selectedValue) {
                return;
              }
              if (tun.enable) {
                context.showNotifier(appLocalizations.tunMtuDisableTip);
                return;
              }
              ref.read(patchClashConfigProvider.notifier).update(
                (state) => state.copyWith.tun(
                  mtu: value == _defaultValue ? null : value,
                ),
              );
              context.showNotifier(appLocalizations.tunMtuSavedTip);
            },
            thumbColor: context.colorScheme.secondaryContainer,
          ),
        ),
      ),
    );
  }
}
