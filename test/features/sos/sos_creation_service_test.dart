import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/core/location/location_service.dart';
import 'package:herp_mobile/features/sos/services/sos_creation_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeGateway implements LocationGateway {
  _FakeGateway({this.fail = false});
  final bool fail;

  @override
  Future<bool> isLocationServiceEnabled() async => !fail;

  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.whileInUse;

  @override
  Future<LocationPermission> requestPermission() async =>
      LocationPermission.whileInUse;

  @override
  Future<SosLocation> getCurrentLocation(
    Duration timeLimit, {
    LocationAccuracy accuracy = LocationAccuracy.high,
  }) async => const SosLocation(latitude: 1.25, longitude: 2.5);
  @override
  Future<SosLocation?> getLastKnownLocation() async => null;
}

class _FixedIdentity implements DeviceIdentityProvider {
  @override
  Future<String> getDeviceId() async => 'HERP-test-device';
}

void main() {
  final now = DateTime.utc(2026, 3, 4, 5, 6, 7);

  SosCreationService build({bool gpsFails = false, String Function()? ids}) {
    return SosCreationService(
      locationService: LocationService(gateway: _FakeGateway(fail: gpsFails)),
      deviceIdentity: _FixedIdentity(),
      clock: () => now,
      idGenerator: ids,
    );
  }

  test('creates an SOS with location and emergency details', () async {
    final result = await build().createSos(
      category: 'Medical',
      description: '  Chest pain  ',
      peopleAffected: 3,
      additionalInfo: ' Elderly ',
    );

    final sos = result.sos;
    expect(sos.category, 'Medical');
    expect(sos.description, 'Chest pain');
    expect(sos.peopleAffected, 3);
    expect(sos.additionalInfo, 'Elderly');
    expect(sos.latitude, 1.25);
    expect(sos.longitude, 2.5);
    expect(sos.originDeviceId, 'HERP-test-device');
    expect(sos.createdAt, now);
    // The origin node is the first route entry and is not counted as a hop.
    expect(sos.route, ['HERP-test-device']);
    expect(sos.hopCount, 0);
    expect(sos.canForward, isTrue);
    expect(result.locationFailure, isNull);
    expect(result.usedLastKnownLocation, isFalse);
  });

  test('still creates a valid SOS when location fails', () async {
    final result = await build(gpsFails: true)
        .createSos(category: 'Fire', description: 'Smoke in building');

    expect(result.sos.latitude, isNull);
    expect(result.sos.longitude, isNull);
    expect(result.sos.hasLocation, isFalse);
    expect(result.sos.category, 'Fire');
    expect(result.locationFailure, LocationFailureReason.serviceDisabled);
    expect(result.locationMessage, isNotEmpty);
    // The message must survive serialization without a location.
    expect(result.sos.encode(), contains('"latitude":null'));
  });

  test('blank additional info becomes null', () async {
    final result = await build().createSos(
      category: 'Safety',
      description: 'Unsafe',
      additionalInfo: '   ',
    );
    expect(result.sos.additionalInfo, isNull);
    expect(result.sos.peopleAffected, isNull);
  });

  test('uses an already acquired location without asking again', () async {
    final result = await build(gpsFails: true).createSos(
      category: 'Accident',
      description: 'Crash',
      knownLocation: const LocationResult.success(
        SosLocation(latitude: 9.5, longitude: 8.5),
      ),
    );
    expect(result.sos.latitude, 9.5);
    expect(result.sos.longitude, 8.5);
  });

  test('retries location when the known result was a failure', () async {
    final result = await build().createSos(
      category: 'Accident',
      description: 'Crash',
      knownLocation: const LocationResult.failure(
        LocationFailureReason.timeout,
        'earlier failure',
      ),
    );
    expect(result.sos.hasLocation, isTrue);
  });

  test('generated IDs are unique', () async {
    final service = build();
    final ids = <String>{};
    for (var i = 0; i < 200; i++) {
      final result = await service.createSos(
        category: 'Medical',
        description: 'x',
      );
      ids.add(result.sos.id);
    }
    expect(ids.length, 200);
  });

  test('timestamp is UTC and comes from the clock', () async {
    final service = SosCreationService(
      locationService: LocationService(gateway: _FakeGateway()),
      deviceIdentity: _FixedIdentity(),
      clock: () => DateTime(2026, 1, 1, 12),
    );
    final result = await service.createSos(
      category: 'Medical',
      description: 'x',
    );
    expect(result.sos.createdAt.isUtc, isTrue);
  });

  test('default SOS IDs are UUIDs', () async {
    final service = SosCreationService(
      locationService: LocationService(gateway: _FakeGateway()),
      deviceIdentity: _FixedIdentity(),
    );
    final a = (await service.createSos(category: 'Fire', description: 'x')).sos;
    final b = (await service.createSos(category: 'Fire', description: 'x')).sos;

    expect(isUuid(a.id), isTrue);
    expect(isUuid(b.id), isTrue);
    expect(a.id, isNot(b.id));
  });

  test('default identity is the persisted node UUID', () async {
    SharedPreferences.setMockInitialValues({});
    final service = SosCreationService(
      locationService: LocationService(gateway: _FakeGateway()),
    );

    final first = (await service.createSos(
      category: 'Fire',
      description: 'x',
    )).sos;
    final second = (await service.createSos(
      category: 'Fire',
      description: 'y',
    )).sos;

    expect(isUuid(first.originDeviceId), isTrue);
    expect(second.originDeviceId, first.originDeviceId);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(PersistentDeviceIdentityProvider.storageKey),
      first.originDeviceId,
    );
  });

  test('last known location use is reported', () async {
    final result = await build(gpsFails: true).createSos(
      category: 'Medical',
      description: 'x',
      knownLocation: const LocationResult.success(
        SosLocation(latitude: 3.5, longitude: 4.5),
        isLastKnown: true,
      ),
    );
    expect(result.usedLastKnownLocation, isTrue);
    expect(result.sos.latitude, 3.5);
  });
}
