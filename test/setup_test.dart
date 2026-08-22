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
        '84cdf665fb35158eda01ffb40e3423273f334409',
        '--git-path',
        'packages/flutter_distributor',
      ]);
    });
  });
}
