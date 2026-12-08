import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('generates a UUID v4 and stores it', () async {
    final id = await PersistentDeviceIdentityProvider().getDeviceId();

    expect(isUuid(id), isTrue);
    expect(id[14], '4'); // version nibble
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(PersistentDeviceIdentityProvider.storageKey), id);
  });

  test('same ID across provider instances (simulated restarts)', () async {
    final first = await PersistentDeviceIdentityProvider().getDeviceId();
    // A new instance has no in-memory cache, like a fresh app process.
    final second = await PersistentDeviceIdentityProvider().getDeviceId();
    final third = await PersistentDeviceIdentityProvider().getDeviceId();

    expect(second, first);
    expect(third, first);
  });

  test('an ID stored by an earlier run is reused', () async {
    const stored = '0d4c6f0e-1b2a-4c3d-9e8f-123456789abc';
    SharedPreferences.setMockInitialValues({
      PersistentDeviceIdentityProvider.storageKey: stored,
    });

    expect(await PersistentDeviceIdentityProvider().getDeviceId(), stored);
  });

  test('repeated and concurrent calls return one ID', () async {
    final provider = PersistentDeviceIdentityProvider();
    final ids = await Future.wait(
      List.generate(10, (_) => provider.getDeviceId()),
    );
    expect(ids.toSet(), hasLength(1));
  });

  test('a corrupt stored value is replaced with a valid UUID', () async {
    SharedPreferences.setMockInitialValues({
      PersistentDeviceIdentityProvider.storageKey: 'AA:BB:CC:DD:EE:FF',
    });

    final id = await PersistentDeviceIdentityProvider().getDeviceId();

    expect(isUuid(id), isTrue);
    expect(await PersistentDeviceIdentityProvider().getDeviceId(), id);
  });

  test('storage failure still returns a usable ID', () async {
    final provider = PersistentDeviceIdentityProvider(
      preferences: () async => throw StateError('storage unavailable'),
    );

    final id = await provider.getDeviceId();

    expect(isUuid(id), isTrue);
    expect(id, await const InMemoryDeviceIdentityProvider().getDeviceId());
  });

  test('generated UUIDs are unique and well formed', () {
    final ids = List.generate(1000, (_) => generateUuidV4());
    expect(ids.toSet(), hasLength(1000));
    expect(ids.every(isUuid), isTrue);
    expect(ids.every((id) => '89ab'.contains(id[19])), isTrue); // variant
  });
}
