import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:herp_mobile/core/location/location_service.dart';

class FakeGateway implements LocationGateway {
  bool serviceEnabled = true;
  LocationPermission permission = LocationPermission.whileInUse;
  LocationPermission permissionAfterRequest = LocationPermission.denied;
  Future<SosLocation> Function()? onGetLocation;
  Object? checkError;
  int requestCount = 0;

  @override
  Future<bool> isLocationServiceEnabled() async => serviceEnabled;

  @override
  Future<LocationPermission> checkPermission() async {
    if (checkError != null) throw checkError!;
    return permission;
  }

  @override
  Future<LocationPermission> requestPermission() async {
    requestCount++;
    return permissionAfterRequest;
  }

  Duration? lastTimeLimit;
  LocationAccuracy? lastAccuracy;

  @override
  Future<SosLocation> getCurrentLocation(
    Duration timeLimit, {
    LocationAccuracy accuracy = LocationAccuracy.high,
  }) {
    lastTimeLimit = timeLimit;
    lastAccuracy = accuracy;
    return onGetLocation?.call() ??
        Future.value(const SosLocation(latitude: 10.5, longitude: 20.25));
  }

  SosLocation? lastKnown;
  Object? lastKnownError;
  int lastKnownCalls = 0;

  @override
  Future<SosLocation?> getLastKnownLocation() async {
    lastKnownCalls++;
    if (lastKnownError != null) throw lastKnownError!;
    return lastKnown;
  }
}

final _now = DateTime.utc(2026, 6, 1, 12);

void main() {
  late FakeGateway gateway;
  late LocationService service;

  setUp(() {
    gateway = FakeGateway();
    service = LocationService(gateway: gateway);
  });

  test('returns the location when everything is available', () async {
    final result = await service.tryGetCurrentLocation();

    expect(result.hasLocation, isTrue);
    expect(result.location!.latitude, 10.5);
    expect(result.location!.longitude, 20.25);
    expect(result.failure, isNull);
    expect(gateway.requestCount, 0);
  });

  test('reports disabled location services', () async {
    gateway.serviceEnabled = false;
    final result = await service.tryGetCurrentLocation();

    expect(result.location, isNull);
    expect(result.failure, LocationFailureReason.serviceDisabled);
  });

  test('requests permission once and succeeds when granted', () async {
    gateway.permission = LocationPermission.denied;
    gateway.permissionAfterRequest = LocationPermission.whileInUse;

    final result = await service.tryGetCurrentLocation();

    expect(gateway.requestCount, 1);
    expect(result.hasLocation, isTrue);
  });

  test('reports denied permission after the request', () async {
    gateway.permission = LocationPermission.denied;
    final result = await service.tryGetCurrentLocation();

    expect(gateway.requestCount, 1);
    expect(result.failure, LocationFailureReason.permissionDenied);
  });

  test('permanently denied permission is not requested again', () async {
    gateway.permission = LocationPermission.deniedForever;
    final result = await service.tryGetCurrentLocation();

    expect(gateway.requestCount, 0);
    expect(result.failure, LocationFailureReason.permissionDeniedForever);
  });

  test('timeout from the platform becomes a timeout failure', () async {
    gateway.onGetLocation = () async => throw TimeoutException('no fix');
    final result = await service.tryGetCurrentLocation();

    expect(result.failure, LocationFailureReason.timeout);
  });

  test('a gateway that never answers still ends in a timeout', () async {
    gateway.onGetLocation = () => Completer<SosLocation>().future;
    final quick = LocationService(gateway: gateway, timeout: Duration.zero);

    final result = await quick.tryGetCurrentLocation();

    expect(result.failure, LocationFailureReason.timeout);
  });

  test('platform service-disabled exception is mapped', () async {
    gateway.onGetLocation = () async =>
        throw const LocationServiceDisabledException();
    final result = await service.tryGetCurrentLocation();

    expect(result.failure, LocationFailureReason.serviceDisabled);
  });

  test('platform permission exception is mapped', () async {
    gateway.onGetLocation = () async =>
        throw const PermissionDeniedException('no');
    final result = await service.tryGetCurrentLocation();

    expect(result.failure, LocationFailureReason.permissionDenied);
  });

  test('unexpected exceptions never escape', () async {
    gateway.checkError = StateError('boom');
    final result = await service.tryGetCurrentLocation();

    expect(result.location, isNull);
    expect(result.failure, LocationFailureReason.unknown);
    expect(result.message, contains('boom'));
  });

  test('getCurrentLocation still throws on failure for old callers', () async {
    gateway.serviceEnabled = false;
    expect(service.getCurrentLocation(), throwsException);

    gateway.serviceEnabled = true;
    final location = await service.getCurrentLocation();
    expect(location.latitude, 10.5);
    // Original settings are kept for existing callers.
    expect(gateway.lastTimeLimit, const Duration(seconds: 30));
    expect(gateway.lastAccuracy, LocationAccuracy.bestForNavigation);
  });

  test('getCurrentLocation keeps original permission messages', () async {
    gateway.permission = LocationPermission.deniedForever;
    await expectLater(
      service.getCurrentLocation(),
      throwsA(
        predicate(
          (e) => e.toString().contains('Enable it in Android Settings.'),
        ),
      ),
    );

    gateway.permission = LocationPermission.denied;
    await expectLater(
      service.getCurrentLocation(),
      throwsA(
        predicate(
          (e) => e.toString().contains('Location permission was denied.'),
        ),
      ),
    );
  });

  group('last known location fallback', () {
    late LocationService clocked;

    setUp(() {
      clocked = LocationService(gateway: gateway, clock: () => _now);
    });

    SosLocation lastKnownAt(Duration age) => SosLocation(
      latitude: 5.5,
      longitude: 6.5,
      timestamp: _now.subtract(age),
    );

    test('a recent last known position is used after a timeout', () async {
      gateway.onGetLocation = () async => throw TimeoutException('no fix');
      gateway.lastKnown = lastKnownAt(const Duration(minutes: 3));

      final result = await clocked.tryGetCurrentLocation();

      expect(result.hasLocation, isTrue);
      expect(result.isLastKnown, isTrue);
      expect(result.location!.latitude, 5.5);
      expect(result.location!.longitude, 6.5);
    });

    test('a recent last known position is used after an exception', () async {
      gateway.onGetLocation = () async => throw StateError('gps crashed');
      gateway.lastKnown = lastKnownAt(const Duration(seconds: 30));

      final result = await clocked.tryGetCurrentLocation();

      expect(result.isLastKnown, isTrue);
    });

    test('a stale last known position is rejected', () async {
      gateway.onGetLocation = () async => throw TimeoutException('no fix');
      gateway.lastKnown = lastKnownAt(const Duration(minutes: 11));

      final result = await clocked.tryGetCurrentLocation();

      expect(result.location, isNull);
      expect(result.failure, LocationFailureReason.timeout);
    });

    test('a last known position without a timestamp is rejected', () async {
      gateway.onGetLocation = () async => throw TimeoutException('no fix');
      gateway.lastKnown = const SosLocation(latitude: 1, longitude: 2);

      final result = await clocked.tryGetCurrentLocation();

      expect(result.location, isNull);
    });

    test('no last known position keeps the timeout failure', () async {
      gateway.onGetLocation = () async => throw TimeoutException('no fix');

      final result = await clocked.tryGetCurrentLocation();

      expect(result.failure, LocationFailureReason.timeout);
      expect(result.isLastKnown, isFalse);
    });

    test('a failing last known lookup keeps the original failure', () async {
      gateway.onGetLocation = () async => throw TimeoutException('no fix');
      gateway.lastKnownError = StateError('cache broken');

      final result = await clocked.tryGetCurrentLocation();

      expect(result.failure, LocationFailureReason.timeout);
    });

    test('not consulted when GPS is off or permission is denied', () async {
      gateway.lastKnown = lastKnownAt(Duration.zero);

      gateway.serviceEnabled = false;
      expect(
        (await clocked.tryGetCurrentLocation()).failure,
        LocationFailureReason.serviceDisabled,
      );

      gateway.serviceEnabled = true;
      gateway.permission = LocationPermission.denied;
      expect(
        (await clocked.tryGetCurrentLocation()).failure,
        LocationFailureReason.permissionDenied,
      );

      expect(gateway.lastKnownCalls, 0);
    });

    test('a fresh fix is not marked as last known', () async {
      final result = await clocked.tryGetCurrentLocation();
      expect(result.isLastKnown, isFalse);
      expect(gateway.lastKnownCalls, 0);
    });
  });

  test('SOS path uses the short timeout and high accuracy', () async {
    await service.tryGetCurrentLocation();
    expect(gateway.lastTimeLimit, const Duration(seconds: 10));
    expect(gateway.lastAccuracy, LocationAccuracy.high);
  });
}
