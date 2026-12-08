import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/core/location/location_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:herp_mobile/features/sos/services/sos_creation_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Records the order in which identity, ID, clock and GPS are used.
final List<String> events = [];

enum Gps { fresh, off, denied, timeoutWithLastKnown, timeoutNoFallback }

class _RecordingGateway implements LocationGateway {
  _RecordingGateway(this.mode);
  final Gps mode;

  @override
  Future<bool> isLocationServiceEnabled() async {
    events.add('gps');
    return mode != Gps.off;
  }

  @override
  Future<LocationPermission> checkPermission() async => mode == Gps.denied
      ? LocationPermission.deniedForever
      : LocationPermission.whileInUse;

  @override
  Future<LocationPermission> requestPermission() async =>
      LocationPermission.denied;

  @override
  Future<SosLocation> getCurrentLocation(
    Duration timeLimit, {
    LocationAccuracy accuracy = LocationAccuracy.high,
  }) async {
    if (mode == Gps.fresh) {
      return const SosLocation(latitude: 18.52, longitude: 73.85);
    }
    throw TimeoutException('no fix');
  }

  @override
  Future<SosLocation?> getLastKnownLocation() async =>
      mode == Gps.timeoutWithLastKnown
      ? SosLocation(latitude: 12.97, longitude: 77.59, timestamp: _now)
      : null;
}

class _RecordingIdentity implements DeviceIdentityProvider {
  @override
  Future<String> getDeviceId() async {
    events.add('identity');
    return 'node-origin';
  }
}

final _now = DateTime.utc(2026, 7, 1, 9, 30);

SosCreationService _service(Gps mode) => SosCreationService(
  locationService: LocationService(
    gateway: _RecordingGateway(mode),
    clock: () => _now,
  ),
  deviceIdentity: _RecordingIdentity(),
  clock: () {
    events.add('clock');
    return _now;
  },
  idGenerator: () {
    events.add('id');
    return 'sos-uuid-1';
  },
);

Future<SosCreationResult> _create(Gps mode) => _service(mode).createSos(
  category: 'Medical',
  description: 'Chest pain',
  peopleAffected: 2,
  additionalInfo: 'Elderly',
);

void expectSameIdentityAndDetails(SosMessage sos) {
  expect(sos.id, 'sos-uuid-1');
  expect(sos.originDeviceId, 'node-origin');
  expect(sos.createdAt, _now);
  expect(sos.category, 'Medical');
  expect(sos.description, 'Chest pain');
  expect(sos.peopleAffected, 2);
  expect(sos.additionalInfo, 'Elderly');
  expect(sos.route, ['node-origin']);
  expect(sos.hopCount, 0);
}

void main() {
  setUp(events.clear);

  test(
    'buildSos creates a valid SOS with null coordinates and no GPS',
    () async {
      final sos = await _service(Gps.fresh)
          .buildSos(category: 'Fire', description: 'Smoke');

      expect(sos.latitude, isNull);
      expect(sos.longitude, isNull);
      expect(sos.hasLocation, isFalse);
      expect(sos.route, ['node-origin']);
      expect(events, isNot(contains('gps')));
      // A location-less SOS is a complete, serializable message.
      expect(SosMessage.decode(sos.encode()).id, 'sos-uuid-1');
    },
  );

  test('identity, ID and timestamp are produced before GPS is used', () async {
    await _create(Gps.fresh);

    expect(events.first, 'identity');
    final gpsAt = events.indexOf('gps');
    expect(gpsAt, greaterThan(events.indexOf('identity')));
    expect(gpsAt, greaterThan(events.indexOf('id')));
    expect(gpsAt, greaterThan(events.indexOf('clock')));
  });

  test('fresh location is attached without changing anything else', () async {
    final result = await _create(Gps.fresh);

    expect(result.sos.latitude, 18.52);
    expect(result.sos.longitude, 73.85);
    expect(result.usedLastKnownLocation, isFalse);
    expect(result.locationFailure, isNull);
    expectSameIdentityAndDetails(result.sos);
  });

  test('last known fallback is attached and reported', () async {
    final result = await _create(Gps.timeoutWithLastKnown);

    expect(result.sos.latitude, 12.97);
    expect(result.sos.longitude, 77.59);
    expect(result.usedLastKnownLocation, isTrue);
    expectSameIdentityAndDetails(result.sos);
  });

  for (final mode in [Gps.off, Gps.denied, Gps.timeoutNoFallback]) {
    test('location failure ($mode) still returns the SOS', () async {
      final result = await _create(mode);

      expect(result.sos.latitude, isNull);
      expect(result.sos.longitude, isNull);
      expect(result.locationFailure, isNotNull);
      expectSameIdentityAndDetails(result.sos);
    });
  }

  test('a location service that throws does not stop creation', () async {
    final result = await SosCreationService(
      locationService: _ThrowingLocationService(),
      deviceIdentity: _RecordingIdentity(),
    ).createSos(category: 'Fire', description: 'Smoke');

    expect(result.sos.hasLocation, isFalse);
    expect(result.locationFailure, LocationFailureReason.unknown);
  });

  test('withCoordinates changes only the coordinates', () {
    final base = SosMessage(
      id: 'a',
      originDeviceId: 'o',
      createdAt: _now,
      description: 'd',
      route: const ['o', 'r1'],
      maxHops: 4,
    );
    final located = base.withCoordinates(1.5, 2.5);

    expect(located.latitude, 1.5);
    expect(located.longitude, 2.5);
    expect(located.id, base.id);
    expect(located.originDeviceId, base.originDeviceId);
    expect(located.createdAt, base.createdAt);
    expect(located.description, base.description);
    expect(located.route, base.route);
    expect(located.maxHops, base.maxHops);
  });

  test('origin stays stable across services and provider instances', () async {
    SharedPreferences.setMockInitialValues({});
    Future<String> originFromNewService() async {
      final service = SosCreationService(
        locationService: LocationService(gateway: _RecordingGateway(Gps.off)),
        deviceIdentity: PersistentDeviceIdentityProvider(),
      );
      return (await service.createSos(
        category: 'Fire',
        description: 'x',
      )).sos.originDeviceId;
    }

    final first = await originFromNewService();
    final second = await originFromNewService();

    expect(isUuid(first), isTrue);
    expect(second, first);
  });
}

class _ThrowingLocationService extends LocationService {
  @override
  Future<LocationResult> tryGetCurrentLocation() async =>
      throw StateError('broken');
}
