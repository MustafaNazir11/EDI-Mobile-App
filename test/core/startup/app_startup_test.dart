import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/network/connectivity_service.dart';
import 'package:herp_mobile/core/startup/app_startup.dart';
import 'package:herp_mobile/main.dart';

import '../../unit/network/connectivity_service_test.dart'
    show OpenConnectivityChecker;

class FixedInternet implements InternetChecker {
  FixedInternet(this.available);
  final bool available;

  @override
  Future<bool> checkInternetReachability() async => available;
}

/// Records which startup steps ran, in order. Each step can be made to fail
/// or to never finish.
class Steps {
  final List<String> ran = [];
  Object? storageFailure;
  bool hangConnectivity = false;
  bool hangStorage = false;
  bool hangUploads = false;
  bool failRecovery = false;

  Future<void> _step(String name, {bool hang = false, Object? fail}) async {
    ran.add(name);
    if (hang) await Completer<void>().future;
    if (fail != null) throw fail;
  }

  AppStartup build({Future<void> Function()? connectivity}) => AppStartup(
    openDatabase: () =>
        _step('storage', hang: hangStorage, fail: storageFailure),
    startConnectivity:
        connectivity ?? () => _step('connectivity', hang: hangConnectivity),
    expireOldSos: () => _step('expiry'),
    startRecovery: () =>
        _step('recovery', fail: failRecovery ? StateError('boom') : null),
    startUploads: () => _step('uploads', hang: hangUploads),
  );
}

void main() {
  group('AppStartup', () {
    test('storage, expiry, recovery, uploads start in order', () async {
      final steps = Steps();
      final startup = steps.build();
      await startup.run();
      expect(steps.ran, [
        'connectivity',
        'storage',
        'expiry',
        'recovery',
        'uploads',
      ]);
      expect(startup.storage.value, StorageState.ready);
    });

    test('a connectivity start that never finishes delays nothing', () async {
      final steps = Steps()..hangConnectivity = true;
      final startup = steps.build();
      await startup.run().timeout(const Duration(seconds: 2));
      expect(startup.storage.value, StorageState.ready);
      expect(steps.ran, containsAll(['recovery', 'uploads']));
    });

    test('cloud uploads that never finish do not hold up startup', () async {
      final steps = Steps()..hangUploads = true;
      final startup = steps.build();
      await startup.run().timeout(const Duration(seconds: 2));
      expect(startup.storage.value, StorageState.ready);
    });

    for (final internet in [true, false]) {
      test(
        'real ConnectivityService with an open stream, internet=$internet',
        () async {
          final checker = OpenConnectivityChecker()
            ..results = internet
                ? [ConnectivityResult.wifi]
                : [ConnectivityResult.none];
          final connectivity = ConnectivityService.test(
            connectivityChecker: checker,
            internetChecker: FixedInternet(internet),
          );
          final steps = Steps();
          final startup = steps.build(connectivity: connectivity.start);

          await startup.run().timeout(const Duration(seconds: 2));
          await Future<void>.delayed(Duration.zero);

          expect(startup.storage.value, StorageState.ready);
          expect(
            connectivity.currentStatus,
            internet ? ConnectivityStatus.internet : ConnectivityStatus.none,
          );
          expect(checker.controller.hasListener, isTrue);
          connectivity.stop();
        },
      );
    }

    test('storage failure is reported and dependent services wait', () async {
      final steps = Steps()..storageFailure = Exception('disk full');
      final startup = steps.build();
      await startup.run();

      expect(startup.storage.value, StorageState.failed);
      expect(startup.storageError.toString(), contains('disk full'));
      expect(steps.ran, ['connectivity', 'storage']);

      // Retry once storage works: services start, exactly once.
      steps.storageFailure = null;
      await startup.openStorage();
      await startup.openStorage();
      expect(startup.storage.value, StorageState.ready);
      expect(startup.storageError, isNull);
      expect(steps.ran.where((s) => s == 'recovery'), hasLength(1));
      expect(steps.ran.where((s) => s == 'uploads'), hasLength(1));
    });

    test('a failing service does not stop the ones after it', () async {
      final steps = Steps()..failRecovery = true;
      final startup = steps.build();
      await startup.run();
      expect(startup.storage.value, StorageState.ready);
      expect(steps.ran, contains('uploads'));
    });
  });

  group('app shell', () {
    testWidgets('home screen shows while storage is still opening', (
      tester,
    ) async {
      final steps = Steps()..hangStorage = true;
      final startup = steps.build();
      await tester.pumpWidget(MyApp(startup: startup));
      unawaited(startup.run());
      await tester.pump();

      expect(find.text('Hello, Citizen'), findsOneWidget);
      expect(find.text('SOS storage is unavailable'), findsNothing);
      expect(startup.storage.value, StorageState.starting);
    });

    testWidgets('storage failure shows a banner; Retry clears it', (
      tester,
    ) async {
      final steps = Steps()..storageFailure = Exception('disk full');
      final startup = steps.build();
      await tester.pumpWidget(MyApp(startup: startup));
      await tester.runAsync(startup.run);
      await tester.pump();

      expect(find.text('SOS storage is unavailable'), findsOneWidget);
      expect(find.text('Hello, Citizen'), findsOneWidget);

      steps.storageFailure = null;
      await tester.tap(find.widgetWithText(TextButton, 'Retry'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();

      expect(startup.storage.value, StorageState.ready);
      expect(find.text('SOS storage is unavailable'), findsNothing);
    });
  });
}
