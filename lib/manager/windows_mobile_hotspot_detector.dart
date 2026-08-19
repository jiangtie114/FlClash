import 'dart:io';

class WindowsMobileHotspotDetector {
  const WindowsMobileHotspotDetector();

  Future<bool> isActive() async {
    if (!Platform.isWindows) return false;

    const command = r'''
$ErrorActionPreference = 'SilentlyContinue'
$ics = Get-Service -Name 'icssvc'
$adapters = @(Get-NetAdapter -IncludeHidden | Where-Object {
  $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'Wi-Fi Direct Virtual Adapter'
})
$hasAddress = $false
foreach ($adapter in $adapters) {
  $addresses = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 | Where-Object {
    $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*'
  })
  if ($addresses.Count -gt 0) {
    $hasAddress = $true
    break
  }
}
if ($ics -and $ics.Status -eq 'Running' -and $adapters.Count -gt 0 -and $hasAddress) {
  Write-Output '1'
} else {
  Write-Output '0'
}
''';

    try {
      final result = await Process.run(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-Command', command],
      );
      return result.exitCode == 0 && result.stdout.toString().trim() == '1';
    } catch (_) {
      return false;
    }
  }
}