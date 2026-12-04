import 'dart:async';

import 'package:geolocator/geolocator.dart';

class SosLocation {
  final double latitude;
  final double longitude;

  /// When the platform recorded this position, if known.
  final DateTime? timestamp;

  const SosLocation({
    required this.latitude,
    required this.longitude,
    this.timestamp,
  });

  @override
  String toString() => '$latitude, $longitude';
}

enum LocationFailureReason {
  serviceDisabled,
  permissionDenied,
  permissionDeniedForever,
  timeout,
  unknown,
}

/// Outcome of a location attempt. Never throws; check [location].
class LocationResult {
  final SosLocation? location;
  final LocationFailureReason? failure;
  final String? message;

  /// True when [location] is the platform's last known position used as a
  /// fallback after a fresh fix failed.
  final bool isLastKnown;

  const LocationResult.success(
    SosLocation this.location, {
    this.isLastKnown = false,
  }) : failure = null,
       message = null;

  const LocationResult.failure(
    LocationFailureReason this.failure,
    String this.message,
  ) : location = null,
      isLastKnown = false;

  bool get hasLocation => location != null;
}

/// Thin wrapper around the platform location APIs so tests can fake them.
abstract class LocationGateway {
  Future<bool> isLocationServiceEnabled();
  Future<LocationPermission> checkPermission();
  Future<LocationPermission> requestPermission();
  Future<SosLocation> getCurrentLocation(
    Duration timeLimit, {
    LocationAccuracy accuracy = LocationAccuracy.high,
  });

  /// The platform's cached position, or null if none.
  Future<SosLocation?> getLastKnownLocation();
}

class GeolocatorGateway implements LocationGateway {
  const GeolocatorGateway();

  @override
  Future<bool> isLocationServiceEnabled() =>
      Geolocator.isLocationServiceEnabled();

  @override
  Future<LocationPermission> checkPermission() => Geolocator.checkPermission();

  @override
  Future<LocationPermission> requestPermission() =>
      Geolocator.requestPermission();

  @override
  Future<SosLocation> getCurrentLocation(
    Duration timeLimit, {
    LocationAccuracy accuracy = LocationAccuracy.high,
  }) async {
    final position = await Geolocator.getCurrentPosition(
      locationSettings: LocationSettings(
        accuracy: accuracy,
        timeLimit: timeLimit,
      ),
    );
    return SosLocation(
      latitude: position.latitude,
      longitude: position.longitude,
      timestamp: position.timestamp,
    );
  }

  @override
  Future<SosLocation?> getLastKnownLocation() async {
    final position = await Geolocator.getLastKnownPosition();
    if (position == null) return null;
    return SosLocation(
      latitude: position.latitude,
      longitude: position.longitude,
      timestamp: position.timestamp,
    );
  }
}

class LocationService {
  LocationService({
    this.gateway = const GeolocatorGateway(),
    this.timeout = const Duration(seconds: 10),
    this.maxLastKnownAge = const Duration(minutes: 10),
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now;

  final LocationGateway gateway;
  final Duration timeout;

  /// Oldest last known position accepted as a fallback.
  final Duration maxLastKnownAge;
  final DateTime Function() clock;

  /// Tries to get the current location and never throws. Use this for SOS
  /// creation, where a missing location must not stop the SOS.
  Future<LocationResult> tryGetCurrentLocation() async {
    try {
      final serviceEnabled = await gateway.isLocationServiceEnabled();
      if (!serviceEnabled) {
        return const LocationResult.failure(
          LocationFailureReason.serviceDisabled,
          'Location is disabled. Enable Location in phone settings.',
        );
      }

      var permission = await gateway.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await gateway.requestPermission();
      }

      if (permission == LocationPermission.deniedForever) {
        return const LocationResult.failure(
          LocationFailureReason.permissionDeniedForever,
          'Location permission is permanently denied. '
          'Enable it in phone settings.',
        );
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.unableToDetermine) {
        return const LocationResult.failure(
          LocationFailureReason.permissionDenied,
          'Location permission was denied.',
        );
      }

      try {
        // The outer timeout also covers gateways that ignore the time limit.
        final location = await gateway
            .getCurrentLocation(timeout)
            .timeout(timeout + const Duration(seconds: 2));
        return LocationResult.success(location);
      } on LocationServiceDisabledException {
        rethrow;
      } on PermissionDeniedException {
        rethrow;
      } on TimeoutException {
        // Permission is granted here, so a recent last known fix is safe.
        return await _lastKnownOr(
          const LocationResult.failure(
            LocationFailureReason.timeout,
            'Could not get a GPS fix in time.',
          ),
        );
      } catch (error) {
        return await _lastKnownOr(
          LocationResult.failure(
            LocationFailureReason.unknown,
            'Could not get location: $error',
          ),
        );
      }
    } on TimeoutException {
      return const LocationResult.failure(
        LocationFailureReason.timeout,
        'Could not get a GPS fix in time.',
      );
    } on LocationServiceDisabledException {
      return const LocationResult.failure(
        LocationFailureReason.serviceDisabled,
        'Location is disabled. Enable Location in phone settings.',
      );
    } on PermissionDeniedException {
      return const LocationResult.failure(
        LocationFailureReason.permissionDenied,
        'Location permission was denied.',
      );
    } catch (error) {
      return LocationResult.failure(
        LocationFailureReason.unknown,
        'Could not get location: $error',
      );
    }
  }

  /// Returns the last known position if it is recent enough, else [failure].
  /// Positions without a timestamp are rejected because their age is unknown.
  Future<LocationResult> _lastKnownOr(LocationResult failure) async {
    try {
      final last = await gateway.getLastKnownLocation().timeout(
        const Duration(seconds: 2),
      );
      final timestamp = last?.timestamp;
      if (last == null || timestamp == null) return failure;
      final age = clock().difference(timestamp);
      if (age.isNegative || age > maxLastKnownAge) return failure;
      return LocationResult.success(last, isLastKnown: true);
    } catch (_) {
      return failure;
    }
  }

  /// Original throwing API, unchanged in behaviour for existing callers
  /// (same checks, messages, accuracy and 30 s limit). Not used for SOS
  /// creation; use [tryGetCurrentLocation] there.
  Future<SosLocation> getCurrentLocation() async {
    final serviceEnabled = await gateway.isLocationServiceEnabled();

    if (!serviceEnabled) {
      throw Exception(
        'Location is disabled. Enable Location in phone settings.',
      );
    }

    var permission = await gateway.checkPermission();

    if (permission == LocationPermission.denied) {
      permission = await gateway.requestPermission();
    }

    if (permission == LocationPermission.denied) {
      throw Exception('Location permission was denied.');
    }

    if (permission == LocationPermission.deniedForever) {
      throw Exception(
        'Location permission is permanently denied. '
        'Enable it in Android Settings.',
      );
    }

    return gateway.getCurrentLocation(
      const Duration(seconds: 30),
      accuracy: LocationAccuracy.bestForNavigation,
    );
  }
}
