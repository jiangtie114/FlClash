import 'dart:io';

import 'package:test/test.dart';

import '../setup.dart' as setup;

void main() {
  group('setup.dart', () {
    test('parses -v as verbose mode', () {
      final results = setup.createSetupArgParser().parse(['android', '-v']);

      expect(results['verbose'], isTrue);
      expect(results.rest, ['android']);
    });

    test('omits verbose from flutter build args by default', () {
      final args = setup.createFlutterBuildArgs(
        platform: 'android',
        verbose: false,
      );

      expect(args, ['dart-define-from-file=env.json', 'split-per-abi']);
    });

    test('adds verbose to flutter build args with -v', () {
      final args = setup.createFlutterBuildArgs(
        platform: 'android',
        verbose: true,
      );

      expect(args, [
        'verbose',
        'dart-define-from-file=env.json',
        'split-per-abi',
      ]);
    });

    test('pins flutter_distributor to the verified revision', () {
      expect(setup.createFlutterDistributorActivationArgs(), [
        'pub',
        'global',
        'activate',
        '-s',
        'git',
        'https://github.com/chen08209/flutter_distributor.git',
        '--git-ref',
        'd61d99fb245c72f4678609ccbff1766827fcf718',
        '--git-path',
        'packages/flutter_distributor',
      ]);
    });

    test('uses a project-root-relative Windows installer icon', () {
      final config = File(
        'windows/packaging/exe/make_config.yaml',
      ).readAsStringSync();

      expect(
        config,
        contains(r'setup_icon_file: windows\runner\resources\app_icon.ico'),
      );
      expect(
        File('windows/runner/resources/app_icon.ico').existsSync(),
        isTrue,
      );
    });
  });
}
