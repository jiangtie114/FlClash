import 'dart:async';

import 'package:fl_clash/manager/windows_hotspot_ics_manager.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeWindowsHotspotIcsClient implements WindowsHotspotIcsClient {
  int applyCalls = 0;
  int heartbeatCalls = 0;
  int restoreCalls = 0;
  final List<Map<String, dynamic>> applyResponses = [];
  final List<Map<String, dynamic>> restoreResponses = [];
  final List<Map<String, dynamic>> heartbeatResponses = [];

  @override
  Future<Map<String, dynamic>> apply({required int appPid}) async {
    applyCalls++;
    if (applyResponses.isNotEmpty) {
      return applyResponses.removeAt(0);
    }
    return {
      'success': true,
      'state': 'active',
      'leaseId': 'lease-1',
      'tunGuid': '{11111111-1111-1111-1111-111111111111}',
      'tunInterfaceIndex': 53,
      'hotspotGuid': '{22222222-2222-2222-2222-222222222222}',
      'hotspotInterfaceIndex': 20,
    };
  }

  @override
  Future<Map<String, dynamic>> heartbeat({required String leaseId}) async {
    heartbeatCalls++;
    if (heartbeatResponses.isNotEmpty) {
      return heartbeatResponses.removeAt(0);
    }
    return {'success': true, 'state': 'active', 'leaseId': leaseId};
  }

  @override
  Future<Map<String, dynamic>> restore() async {
    restoreCalls++;
    if (restoreResponses.isNotEmpty) {
      return restoreResponses.removeAt(0);
    }
    return {'success': true, 'state': 'inactive'};
  }
}

void main() {
  test('keeps an active lease alive and stops heartbeat after restore', () async {
    final client = FakeWindowsHotspotIcsClient();
    final manager = WindowsHotspotIcsManager(
      client: client,
      heartbeatInterval: const Duration(milliseconds: 10),
      restoreRetryInterval: const Duration(milliseconds: 10),
      isWindows: true,
    );
    addTearDown(manager.dispose);

    final applied = await manager.apply();
    expect(applied.success, isTrue);
    expect(manager.active, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 35));
    expect(client.heartbeatCalls, greaterThanOrEqualTo(2));

    final restored = await manager.restore();
    expect(restored.success, isTrue);
    expect(manager.active, isFalse);
    final heartbeatCallsAfterRestore = client.heartbeatCalls;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(client.heartbeatCalls, heartbeatCallsAfterRestore);
  });

  test('retries restore until helper confirms inactive state', () async {
    final client = FakeWindowsHotspotIcsClient()
      ..restoreResponses.addAll([
        {'success': false, 'state': 'error', 'error': 'busy'},
        {'success': true, 'state': 'inactive'},
      ]);
    final manager = WindowsHotspotIcsManager(
      client: client,
      heartbeatInterval: const Duration(milliseconds: 10),
      restoreRetryInterval: const Duration(milliseconds: 10),
      isWindows: true,
    );
    addTearDown(manager.dispose);

    await manager.apply();
    final firstRestore = await manager.restore();
    expect(firstRestore.success, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 35));

    expect(client.restoreCalls, greaterThanOrEqualTo(2));
    expect(manager.active, isFalse);
  });

  test('reacquires its lease after helper startup recovery', () async {
    final client = FakeWindowsHotspotIcsClient()
      ..heartbeatResponses.add({
        'success': false,
        'state': 'error',
        'error': 'no active ICS lease',
      });
    final manager = WindowsHotspotIcsManager(
      client: client,
      heartbeatInterval: const Duration(milliseconds: 10),
      restoreRetryInterval: const Duration(milliseconds: 10),
      isWindows: true,
    );
    addTearDown(manager.dispose);

    await manager.apply();
    await Future<void>.delayed(const Duration(milliseconds: 35));

    expect(client.applyCalls, greaterThanOrEqualTo(2));
    expect(manager.active, isTrue);
  });

  test('retries an initial apply failure while ICS is still desired', () async {
    final client = FakeWindowsHotspotIcsClient()
      ..applyResponses.add({
        'success': false,
        'state': 'error',
        'error': 'ICS is temporarily busy',
      });
    final manager = WindowsHotspotIcsManager(
      client: client,
      heartbeatInterval: const Duration(milliseconds: 10),
      restoreRetryInterval: const Duration(milliseconds: 10),
      isWindows: true,
    );
    addTearDown(manager.dispose);

    final firstApply = await manager.apply();
    expect(firstApply.success, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 35));

    expect(client.applyCalls, greaterThanOrEqualTo(2));
    expect(manager.active, isTrue);
  });

  test('restore cancels a pending apply retry', () async {
    final client = FakeWindowsHotspotIcsClient()
      ..applyResponses.add({
        'success': false,
        'state': 'error',
        'error': 'ICS is temporarily busy',
      });
    final manager = WindowsHotspotIcsManager(
      client: client,
      heartbeatInterval: const Duration(milliseconds: 10),
      restoreRetryInterval: const Duration(milliseconds: 20),
      isWindows: true,
    );
    addTearDown(manager.dispose);

    expect((await manager.apply()).success, isFalse);
    expect((await manager.restore()).success, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(client.applyCalls, 1);
    expect(manager.active, isFalse);
  });
}
