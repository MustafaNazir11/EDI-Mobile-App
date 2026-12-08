import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

/// Identifies this phone (HERP node) as the origin or relay of an SOS.
///
/// The ID is a random UUID v4. It is never derived from a Bluetooth address.
abstract class DeviceIdentityProvider {
  Future<String> getDeviceId();
}

/// Generates a UUID once per installation and stores it with
/// shared_preferences, so the same ID is returned after app restarts.
///
/// If storage fails, a per-run in-memory UUID is used so SOS creation is never
/// blocked; the next successful run will persist a (new) ID.
class PersistentDeviceIdentityProvider implements DeviceIdentityProvider {
  PersistentDeviceIdentityProvider({
    Future<SharedPreferences> Function()? preferences,
  }) : _preferences = preferences ?? SharedPreferences.getInstance;

  /// Shared app-wide instance. Use this rather than creating new instances so
  /// concurrent first-launch requests cannot generate two different IDs.
  static final PersistentDeviceIdentityProvider shared =
      PersistentDeviceIdentityProvider();

  static const storageKey = 'herp.node_id';

  final Future<SharedPreferences> Function() _preferences;
  Future<String>? _id;

  @override
  Future<String> getDeviceId() => _id ??= _loadOrCreate();

  Future<String> _loadOrCreate() async {
    try {
      final prefs = await _preferences();
      final stored = prefs.getString(storageKey);
      if (stored != null && isUuid(stored)) return stored;

      final id = generateUuidV4();
      final saved = await prefs.setString(storageKey, id);
      if (!saved) {
        return await const InMemoryDeviceIdentityProvider().getDeviceId();
      }
      return id;
    } catch (_) {
      return await const InMemoryDeviceIdentityProvider().getDeviceId();
    }
  }
}

/// Fallback: one random UUID per app run. NOT persisted.
class InMemoryDeviceIdentityProvider implements DeviceIdentityProvider {
  const InMemoryDeviceIdentityProvider();

  static final String _sessionId = generateUuidV4();

  @override
  Future<String> getDeviceId() async => _sessionId;
}

final _uuidPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// True for a lowercase hyphenated UUID string.
bool isUuid(String value) => _uuidPattern.hasMatch(value);

/// Random (version 4, RFC 4122 variant) UUID, e.g.
/// `3f2b8c1e-9a4d-4f6b-8e2a-1c5d7b9e0f12`.
String generateUuidV4({Random? random}) {
  final rng = random ?? Random.secure();
  final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
  bytes[8] = (bytes[8] & 0x3f) | 0x80; // RFC 4122 variant
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
