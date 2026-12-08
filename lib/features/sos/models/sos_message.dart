import 'dart:convert';

/// The single shared SOS message contract for HERP.
///
/// See docs/TEAM_INTEGRATION.md. Do not create alternative SOS models and do
/// not change JSON keys without agreeing the change with the whole team.
class SosMessage {
  final String id;
  final String originDeviceId;
  final DateTime createdAt;

  /// Emergency category name, for example "Medical". Null on messages created
  /// by older app versions.
  final String? category;

  /// What happened. Null on messages created by older app versions.
  final String? description;

  /// Number of people affected, when the reporter provided it.
  final int? peopleAffected;

  /// Extra information (injuries, hazards), when the reporter provided it.
  final String? additionalInfo;

  /// Both coordinates are null when no location could be obtained.
  final double? latitude;
  final double? longitude;

  /// Device IDs that have forwarded this SOS, in order.
  final List<String> route;
  final int maxHops;

  const SosMessage({
    required this.id,
    required this.originDeviceId,
    required this.createdAt,
    this.category,
    this.description,
    this.peopleAffected,
    this.additionalInfo,
    this.latitude,
    this.longitude,
    this.route = const [],
    this.maxHops = 10,
  });

  /// Number of relays that forwarded this SOS.
  ///
  /// New messages start with the origin as the first route entry, which is
  /// not a hop. Older messages (route without the origin) count every entry.
  int get hopCount => route.isNotEmpty && route.first == originDeviceId
      ? route.length - 1
      : route.length;

  /// True only when both coordinates are present.
  bool get hasLocation => latitude != null && longitude != null;

  /// True if [deviceId] created or already forwarded this SOS.
  bool hasVisited(String deviceId) =>
      deviceId == originDeviceId || route.contains(deviceId);

  bool get canForward => hopCount < maxHops;

  /// Returns a copy with [deviceId] appended to the route. Every other field,
  /// including the ID, origin, timestamp and emergency details, is preserved.
  SosMessage forwardedBy(String deviceId) {
    if (hasVisited(deviceId)) {
      throw StateError('This device has already handled this SOS.');
    }
    if (!canForward) {
      throw StateError('Maximum forwarding hops reached.');
    }

    return SosMessage(
      id: id,
      originDeviceId: originDeviceId,
      createdAt: createdAt,
      category: category,
      description: description,
      peopleAffected: peopleAffected,
      additionalInfo: additionalInfo,
      latitude: latitude,
      longitude: longitude,
      route: [...route, deviceId],
      maxHops: maxHops,
    );
  }

  /// Returns a copy with coordinates attached. Every other field, including
  /// the ID, origin, timestamp, emergency details and route, is unchanged.
  SosMessage withCoordinates(double latitude, double longitude) {
    return SosMessage(
      id: id,
      originDeviceId: originDeviceId,
      createdAt: createdAt,
      category: category,
      description: description,
      peopleAffected: peopleAffected,
      additionalInfo: additionalInfo,
      latitude: latitude,
      longitude: longitude,
      route: route,
      maxHops: maxHops,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'originDeviceId': originDeviceId,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'category': category,
    'description': description,
    'peopleAffected': peopleAffected,
    'additionalInfo': additionalInfo,
    'latitude': latitude,
    'longitude': longitude,
    'route': route,
    'hopCount': hopCount,
    'maxHops': maxHops,
  };

  String encode() => jsonEncode(toJson());

  /// Reads and validates a message. The emergency-detail keys are optional, so
  /// messages from older versions (without them) still parse.
  ///
  /// Throws [FormatException] for malformed messages: missing or empty `id` /
  /// `originDeviceId`, invalid `createdAt`, only one coordinate, coordinates
  /// out of range, a non-string or duplicated `route` entry, `maxHops` < 1 or
  /// `peopleAffected` < 1, the origin appearing after the first route entry,
  /// a stored `hopCount` that does not match the route, or more hops than
  /// `maxHops`.
  factory SosMessage.fromJson(Map<String, dynamic> json) {
    String requiredString(String key) {
      final value = json[key];
      if (value is! String || value.trim().isEmpty) {
        throw FormatException('SOS "$key" must be a non-empty string.');
      }
      return value;
    }

    T? optional<T>(String key) {
      final value = json[key];
      if (value == null || value is T) return value as T?;
      throw FormatException('SOS "$key" has the wrong type.');
    }

    final latitude = optional<num>('latitude')?.toDouble();
    final longitude = optional<num>('longitude')?.toDouble();
    if ((latitude == null) != (longitude == null)) {
      throw const FormatException(
        'SOS latitude and longitude must both be present or both be null.',
      );
    }
    if (latitude != null && (latitude < -90 || latitude > 90)) {
      throw const FormatException('SOS latitude is out of range.');
    }
    if (longitude != null && (longitude < -180 || longitude > 180)) {
      throw const FormatException('SOS longitude is out of range.');
    }

    final rawRoute = optional<List<dynamic>>('route') ?? const [];
    if (rawRoute.any((entry) => entry is! String)) {
      throw const FormatException('SOS route entries must be strings.');
    }
    final route = List<String>.from(rawRoute);
    if (route.toSet().length != route.length) {
      throw const FormatException('SOS route contains duplicate nodes.');
    }

    final maxHops = optional<int>('maxHops') ?? 10;
    if (maxHops < 1) {
      throw const FormatException('SOS maxHops must be at least 1.');
    }

    final peopleAffected = optional<num>('peopleAffected')?.toInt();
    if (peopleAffected != null && peopleAffected < 1) {
      throw const FormatException('SOS peopleAffected must be at least 1.');
    }

    final originDeviceId = requiredString('originDeviceId');
    // The origin may only appear as the first route entry.
    if (route.skip(1).contains(originDeviceId)) {
      throw const FormatException(
        'SOS origin may only be the first route entry.',
      );
    }

    final message = SosMessage(
      id: requiredString('id'),
      originDeviceId: originDeviceId,
      createdAt: DateTime.parse(requiredString('createdAt')),
      category: optional<String>('category'),
      description: optional<String>('description'),
      peopleAffected: peopleAffected,
      additionalInfo: optional<String>('additionalInfo'),
      latitude: latitude,
      longitude: longitude,
      route: route,
      maxHops: maxHops,
    );

    // hopCount is derived from route; a stored value must agree with it so
    // forwarding information is never silently changed. Older messages
    // without the key are accepted.
    final storedHopCount = optional<int>('hopCount');
    if (storedHopCount != null && storedHopCount != message.hopCount) {
      throw FormatException(
        'SOS hopCount $storedHopCount does not match its route '
        '(${message.hopCount} relays).',
      );
    }
    if (message.hopCount > maxHops) {
      throw const FormatException('SOS has more hops than maxHops allows.');
    }

    return message;
  }

  factory SosMessage.decode(String data) {
    return SosMessage.fromJson(jsonDecode(data) as Map<String, dynamic>);
  }
}
