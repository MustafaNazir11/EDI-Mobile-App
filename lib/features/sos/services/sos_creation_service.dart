import '../../../core/device/device_identity.dart';
import '../../../core/location/location_service.dart';
import '../models/sos_message.dart';

class SosCreationResult {
  final SosMessage sos;

  /// Set when no location could be attached. The SOS is still valid.
  final LocationFailureReason? locationFailure;
  final String? locationMessage;

  /// True when the attached coordinates are the phone's last known position
  /// rather than a fresh GPS fix.
  final bool usedLastKnownLocation;

  const SosCreationResult({
    required this.sos,
    this.locationFailure,
    this.locationMessage,
    this.usedLastKnownLocation = false,
  });
}

/// Builds SOS messages. Location is optional: failure to get it never stops
/// creation and never produces made-up coordinates.
class SosCreationService {
  SosCreationService({
    LocationService? locationService,
    DeviceIdentityProvider? deviceIdentity,
    DateTime Function()? clock,
    String Function()? idGenerator,
  }) : _locationService = locationService ?? LocationService(),
       deviceIdentity =
           deviceIdentity ?? PersistentDeviceIdentityProvider.shared,
       _clock = clock ?? DateTime.now,
       _idGenerator = idGenerator ?? _defaultId;

  final LocationService _locationService;
  final DeviceIdentityProvider deviceIdentity;
  final DateTime Function() _clock;
  final String Function() _idGenerator;

  static String _defaultId() => generateUuidV4();

  /// Builds a complete, valid SOS without a location: origin ID, new UUID,
  /// UTC timestamp, emergency details and `route: [origin]`. Coordinates are
  /// null. Does not touch GPS.
  Future<SosMessage> buildSos({
    required String category,
    required String description,
    int? peopleAffected,
    String? additionalInfo,
  }) async {
    final originId = await deviceIdentity.getDeviceId();
    final extra = additionalInfo?.trim();

    return SosMessage(
      id: _idGenerator(),
      originDeviceId: originId,
      createdAt: _clock().toUtc(),
      category: category,
      description: description.trim(),
      peopleAffected: peopleAffected,
      additionalInfo: (extra == null || extra.isEmpty) ? null : extra,
      // The originating node is always the first route entry.
      route: [originId],
    );
  }

  /// Creates an SOS. The SOS is built first ([buildSos]); only then is a
  /// location attempted. If [knownLocation] has a location it is used,
  /// otherwise [LocationService.tryGetCurrentLocation] is called (bounded
  /// timeout, never throws). Coordinates are attached only when available;
  /// otherwise they stay null and the SOS is returned unchanged.
  Future<SosCreationResult> createSos({
    required String category,
    required String description,
    int? peopleAffected,
    String? additionalInfo,
    LocationResult? knownLocation,
  }) async {
    final sos = await buildSos(
      category: category,
      description: description,
      peopleAffected: peopleAffected,
      additionalInfo: additionalInfo,
    );

    LocationResult locationResult;
    if (knownLocation != null && knownLocation.hasLocation) {
      locationResult = knownLocation;
    } else {
      try {
        locationResult = await _locationService.tryGetCurrentLocation();
      } catch (error) {
        // tryGetCurrentLocation does not throw; this guards custom services.
        locationResult = LocationResult.failure(
          LocationFailureReason.unknown,
          'Could not get location: $error',
        );
      }
    }

    final location = locationResult.location;
    return SosCreationResult(
      sos: location == null
          ? sos
          : sos.withCoordinates(location.latitude, location.longitude),
      locationFailure: locationResult.failure,
      locationMessage: locationResult.message,
      usedLastKnownLocation: locationResult.isLastKnown,
    );
  }
}
