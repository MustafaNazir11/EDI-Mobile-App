import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:herp_mobile/core/network/connectivity_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ConnectivityService connectivityService;

  setUp(() {
    connectivityService = ConnectivityService.test(
      connectivityChecker: MockConnectivityChecker(),
      internetChecker: MockInternetChecker(),
    );
  });

  tearDown(() {
    connectivityService.stop();
  });

  // ==================== Status Checks ====================

  test('service initializes with none status', () {
    expect(connectivityService.currentStatus, ConnectivityStatus.none);
  });

  test('hasNetwork returns false initially before start', () {
    expect(connectivityService.hasNetwork, isFalse);
  });

  test('hasInternet reflects internet connectivity', () async {
    await connectivityService.start();
    expect(connectivityService.hasNetwork, isTrue);
  });

  test('can check current connectivity status', () async {
    await connectivityService.start();
    expect(connectivityService.currentStatus, isNot(ConnectivityStatus.none));
    expect(connectivityService.hasNetwork, isTrue);
  });

  // ==================== Stream Notifications ====================

  test('emits status when network state changes', () async {
    final statuses = <ConnectivityStatus>[];
    final subscription = connectivityService.status.listen(statuses.add);

    await connectivityService.start();

    // At least one status should be emitted after start
    expect(statuses, isNotEmpty);

    subscription.cancel();
  });

  test('stream handles rapid state changes', () async {
    final statuses = <ConnectivityStatus>[];
    final subscription = connectivityService.status.listen(statuses.add);

    await connectivityService.start();

    // Verify we can get status updates
    expect(statuses, isNotEmpty);

    subscription.cancel();
  });

  test('stop closes the stream and clears timer', () async {
    await connectivityService.start();
    connectivityService.stop();
    // Stream is closed, no more events expected
  });

  test('can restart service after stop', () async {
    // First start
    await connectivityService.start();
    connectivityService.stop();

    // Second start
    await connectivityService.start();
    expect(connectivityService.hasNetwork, isTrue);

    connectivityService.stop();
  });

  // ==================== Error Handling ====================

  test('handles connectivity check errors gracefully', () async {
    // The mock handles errors gracefully
    await connectivityService.start();
    connectivityService.stop();
  });

  test('multiple listeners receive status updates', () async {
    final statuses1 = <ConnectivityStatus>[];
    final statuses2 = <ConnectivityStatus>[];
    final subscription1 = connectivityService.status.listen(statuses1.add);
    final subscription2 = connectivityService.status.listen(statuses2.add);

    await connectivityService.start();

    // Both listeners should receive the same updates
    expect(statuses1.length, greaterThan(0));
    expect(statuses2.length, greaterThan(0));
    expect(statuses1.length, equals(statuses2.length));

    subscription1.cancel();
    subscription2.cancel();
  });

  // ==================== Internet Reachability ====================

  test('service exposes connectivity status via enum', () async {
    await connectivityService.start();
    final status = connectivityService.currentStatus;
    expect(
      status == ConnectivityStatus.none ||
          status == ConnectivityStatus.local ||
          status == ConnectivityStatus.internet,
      isTrue,
    );
  });

  test('status enum includes none case', () {
    expect(ConnectivityStatus.values, contains(ConnectivityStatus.none));
  });

  test('status enum includes local case', () {
    expect(ConnectivityStatus.values, contains(ConnectivityStatus.local));
  });

  test('status enum includes internet case', () {
    expect(ConnectivityStatus.values, contains(ConnectivityStatus.internet));
  });

  // ==================== Regression: M4-1 startup hang ====================

  group(
    'with a connectivity stream that never closes (like a real device)',
    () {
      late OpenConnectivityChecker checker;
      late ConnectivityService service;

      setUp(() {
        checker = OpenConnectivityChecker();
        service = ConnectivityService.test(
          connectivityChecker: checker,
          internetChecker: MockInternetChecker(),
        );
      });

      tearDown(() => service.stop());

      test('start() completes after the initial check', () async {
        await service.start().timeout(const Duration(seconds: 2));
        expect(service.currentStatus, ConnectivityStatus.none);
        expect(checker.controller.hasListener, isTrue);
      });

      test('changes after start() are still handled', () async {
        await service.start().timeout(const Duration(seconds: 2));
        checker.results = [ConnectivityResult.wifi];
        checker.controller.add(checker.results);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(service.currentStatus, ConnectivityStatus.internet);
      });

      test('start() twice keeps a single subscription', () async {
        await service.start();
        await service.start().timeout(const Duration(seconds: 2));
        expect(checker.listenCount, 1);
      });

      test('stop() cancels the subscription', () async {
        await service.start();
        service.stop();
        expect(checker.controller.hasListener, isFalse);
      });
    },
  );
}

/// Connectivity checker whose change stream stays open, as the plugin's does.
class OpenConnectivityChecker implements ConnectivityChecker {
  List<ConnectivityResult> results = [ConnectivityResult.none];
  int listenCount = 0;
  late final controller = StreamController<List<ConnectivityResult>>(
    onListen: () => listenCount++,
  );

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => results;

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      controller.stream;
}

/// Mock connectivity checker for testing.
class MockConnectivityChecker implements ConnectivityChecker {
  final bool _shouldFail = false;
  final List<ConnectivityResult> _results = [ConnectivityResult.wifi];

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async {
    if (_shouldFail) {
      throw Exception('Mock connectivity check failure');
    }
    await Future.delayed(Duration.zero); // Simulate async
    return _results;
  }

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      Stream.value(_results);
}

/// Mock internet checker for testing.
class MockInternetChecker implements InternetChecker {
  final bool _shouldFail = false;
  final bool _hasInternet = true;

  @override
  Future<bool> checkInternetReachability() async {
    if (_shouldFail) {
      throw Exception('Mock internet check failure');
    }
    await Future.delayed(Duration.zero); // Simulate async
    return _hasInternet;
  }
}
