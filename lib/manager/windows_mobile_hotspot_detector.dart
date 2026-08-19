import 'dart:convert';
import 'dart:io';

class WindowsMobileHotspotProbe {
  const WindowsMobileHotspotProbe({
    required this.active,
    this.serviceStatus,
    this.adapters = const [],
    this.addresses = const [],
    this.defaultRoutes = const [],
    this.dnsServers = const [],
    this.corePids = const [],
    this.tcpStateCounts = const {},
    this.synSent = const [],
    this.error,
  });

  final bool active;
  final String? serviceStatus;
  final List<Map<String, dynamic>> adapters;
  final List<Map<String, dynamic>> addresses;
  final List<Map<String, dynamic>> defaultRoutes;
  final List<String> dnsServers;
  final List<int> corePids;
  final Map<String, int> tcpStateCounts;
  final List<Map<String, dynamic>> synSent;
  final String? error;

  factory WindowsMobileHotspotProbe.fromJson(Map<String, dynamic> json) {
    List<Map<String, dynamic>> mapList(Object? value) {
      if (value is List) {
        return value
            .whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList();
      }
      if (value is Map) return [Map<String, dynamic>.from(value)];
      return [];
    }

    List<String> stringList(Object? value) {
      if (value is! List) return [];
      return value.map((item) => item.toString()).toList();
    }

    List<int> intList(Object? value) {
      if (value is! List) return [];
      return value.whereType<num>().map((item) => item.toInt()).toList();
    }

    final rawCounts = json['tcpStateCounts'];
    final counts = <String, int>{};
    if (rawCounts is Map) {
      rawCounts.forEach((key, value) {
        if (value is num) counts[key.toString()] = value.toInt();
      });
    }

    return WindowsMobileHotspotProbe(
      active: json['active'] == true,
      serviceStatus: json['serviceStatus']?.toString(),
      adapters: mapList(json['hotspotAdapters']),
      addresses: mapList(json['hotspotAddresses']),
      defaultRoutes: mapList(json['defaultRoutes']),
      dnsServers: stringList(json['dnsServers']),
      corePids: intList(json['corePids']),
      tcpStateCounts: counts,
      synSent: mapList(json['synSent']),
    );
  }

  Map<String, dynamic> toJson() => {
        'active': active,
        'serviceStatus': serviceStatus,
        'hotspotAdapters': adapters,
        'hotspotAddresses': addresses,
        'defaultRoutes': defaultRoutes,
        'dnsServers': dnsServers,
        'corePids': corePids,
        'tcpStateCounts': tcpStateCounts,
        'synSent': synSent,
        if (error != null) 'error': error,
      };
}

class WindowsMobileHotspotDetector {
  const WindowsMobileHotspotDetector();

  Future<bool> isActive() async => (await probe()).active;

  Future<WindowsMobileHotspotProbe> probe({
    bool includeDiagnostics = false,
  }) async {
    if (!Platform.isWindows) {
      return const WindowsMobileHotspotProbe(active: false);
    }

    const commandTemplate = r'''
$ErrorActionPreference = 'SilentlyContinue'
$service = Get-Service -Name 'icssvc'
$adapters = @(Get-NetAdapter -IncludeHidden | Where-Object {
  $_.InterfaceDescription -match 'Wi-Fi Direct Virtual Adapter'
} | ForEach-Object {
  [ordered]@{
    name = $_.Name
    description = $_.InterfaceDescription
    status = [string]$_.Status
    ifIndex = [int]$_.ifIndex
  }
})
$adapterIndexes = @($adapters | ForEach-Object { $_.ifIndex })
$addresses = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
  $_.InterfaceIndex -in $adapterIndexes -and
  $_.IPAddress -notlike '127.*' -and
  $_.IPAddress -notlike '169.254.*'
} | ForEach-Object {
  [ordered]@{
    address = $_.IPAddress
    ifIndex = [int]$_.InterfaceIndex
    prefixLength = [int]$_.PrefixLength
  }
})
$active = ($service -and $service.Status -eq 'Running' -and
  $adapters.Count -gt 0 -and $addresses.Count -gt 0)
$defaultRoutes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | ForEach-Object {
  [ordered]@{
    nextHop = $_.NextHop
    ifIndex = [int]$_.ifIndex
    routeMetric = [int]$_.RouteMetric
  }
})
$includeDiagnostics = __INCLUDE_DIAGNOSTICS__
$dnsServers = @()
$corePids = @()
$connections = @()
if ($includeDiagnostics) {
  $dnsServers = @(Get-DnsClientServerAddress -AddressFamily IPv4 |
    ForEach-Object { $_.ServerAddresses } | Where-Object { $_ })
  $corePids = @(Get-Process -Name 'FlClashCore' | ForEach-Object { [int]$_.Id })
  if ($corePids.Count -gt 0) {
    $connections = @(Get-NetTCPConnection | Where-Object {
      $_.OwningProcess -in $corePids
    })
  }
}
$tcpStateCounts = [ordered]@{}
foreach ($group in @($connections | Group-Object State)) {
  $tcpStateCounts[$group.Name] = [int]$group.Count
}
$synSent = @($connections | Where-Object { $_.State -eq 'SynSent' } |
  Select-Object -First 50 | ForEach-Object {
    [ordered]@{
      localAddress = $_.LocalAddress
      localPort = [int]$_.LocalPort
      remoteAddress = $_.RemoteAddress
      remotePort = [int]$_.RemotePort
    }
  })
[ordered]@{
  active = [bool]($service -and $service.Status -eq 'Running' -and
    $adapters.Count -gt 0 -and $addresses.Count -gt 0)
  serviceStatus = if ($service) { [string]$service.Status } else { $null }
  hotspotAdapters = $adapters
  hotspotAddresses = $addresses
  defaultRoutes = $defaultRoutes
  dnsServers = $dnsServers
  corePids = $corePids
  tcpStateCounts = $tcpStateCounts
  synSent = $synSent
} | ConvertTo-Json -Compress -Depth 8
''';
    final command = commandTemplate.replaceFirst(
      '__INCLUDE_DIAGNOSTICS__',
      includeDiagnostics ? r'$true' : r'$false',
    );

    try {
      final result = await Process.run(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-Command', command],
      );
      final output = result.stdout.toString().trim();
      if (result.exitCode != 0 || output.isEmpty) {
        throw StateError(result.stderr.toString().trim());
      }
      final raw = jsonDecode(output);
      if (raw is! Map) {
        throw const FormatException('Probe result is not an object');
      }
      return WindowsMobileHotspotProbe.fromJson(
        Map<String, dynamic>.from(raw),
      );
    } catch (error) {
      return WindowsMobileHotspotProbe(
        active: false,
        error: error.toString(),
      );
    }
  }
}
