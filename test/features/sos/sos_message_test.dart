import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

void main() {
  final createdAt = DateTime.utc(2026, 1, 2, 3, 4, 5);

  SosMessage full() => SosMessage(
    id: 'sos-1',
    originDeviceId: 'HERP-abc',
    createdAt: createdAt,
    category: 'Medical',
    description: 'Person collapsed',
    peopleAffected: 2,
    additionalInfo: 'Not breathing well',
    latitude: 12.5,
    longitude: 77.25,
    route: const ['HERP-relay1'],
    maxHops: 5,
  );

  test('round trip preserves every field', () {
    final decoded = SosMessage.decode(full().encode());

    expect(decoded.id, 'sos-1');
    expect(decoded.originDeviceId, 'HERP-abc');
    expect(decoded.createdAt, createdAt);
    expect(decoded.category, 'Medical');
    expect(decoded.description, 'Person collapsed');
    expect(decoded.peopleAffected, 2);
    expect(decoded.additionalInfo, 'Not breathing well');
    expect(decoded.latitude, 12.5);
    expect(decoded.longitude, 77.25);
    expect(decoded.route, ['HERP-relay1']);
    expect(decoded.maxHops, 5);
    expect(decoded.hasLocation, isTrue);
  });

  test('message without location is valid and round trips with nulls', () {
    final sos = SosMessage(
      id: 'sos-2',
      originDeviceId: 'HERP-abc',
      createdAt: createdAt,
      category: 'Fire',
      description: 'Smoke',
    );

    final json = jsonDecode(sos.encode()) as Map<String, dynamic>;
    expect(json.containsKey('latitude'), isTrue);
    expect(json['latitude'], isNull);
    expect(json['longitude'], isNull);

    final decoded = SosMessage.decode(sos.encode());
    expect(decoded.latitude, isNull);
    expect(decoded.longitude, isNull);
    expect(decoded.hasLocation, isFalse);
    expect(decoded.peopleAffected, isNull);
    expect(decoded.additionalInfo, isNull);
  });

  test('JSON keys match the documented contract', () {
    final json = full().toJson();
    expect(json.keys.toSet(), {
      'id',
      'originDeviceId',
      'createdAt',
      'category',
      'description',
      'peopleAffected',
      'additionalInfo',
      'latitude',
      'longitude',
      'route',
      'hopCount',
      'maxHops',
    });
    expect(json['createdAt'], '2026-01-02T03:04:05.000Z');
    expect(json['hopCount'], 1);
  });

  test('legacy message without emergency details still decodes', () {
    const legacy =
        '{"id":"old","originDeviceId":"HERP-x","createdAt":'
        '"2025-05-05T10:00:00.000Z","latitude":1.5,"longitude":2.5,'
        '"route":["a","b"],"hopCount":2,"maxHops":10}';

    final sos = SosMessage.decode(legacy);

    expect(sos.id, 'old');
    expect(sos.category, isNull);
    expect(sos.description, isNull);
    expect(sos.peopleAffected, isNull);
    expect(sos.route, ['a', 'b']);
    expect(sos.latitude, 1.5);
  });

  test('legacy message with missing maxHops and route uses defaults', () {
    final sos = SosMessage.decode(
      '{"id":"o","originDeviceId":"x","createdAt":"2025-05-05T10:00:00Z"}',
    );
    expect(sos.maxHops, 10);
    expect(sos.route, isEmpty);
  });

  test('integer-valued coordinates in JSON are accepted', () {
    final sos = SosMessage.decode(
      '{"id":"o","originDeviceId":"x","createdAt":"2025-05-05T10:00:00Z",'
      '"latitude":12,"longitude":77}',
    );
    expect(sos.latitude, 12.0);
    expect(sos.longitude, 77.0);
  });

  test('forwardedBy keeps id, origin, timestamp and emergency details', () {
    final forwarded = full().forwardedBy('HERP-relay2');

    expect(forwarded.id, 'sos-1');
    expect(forwarded.originDeviceId, 'HERP-abc');
    expect(forwarded.createdAt, createdAt);
    expect(forwarded.category, 'Medical');
    expect(forwarded.description, 'Person collapsed');
    expect(forwarded.peopleAffected, 2);
    expect(forwarded.additionalInfo, 'Not breathing well');
    expect(forwarded.latitude, 12.5);
    expect(forwarded.longitude, 77.25);
    expect(forwarded.maxHops, 5);
    expect(forwarded.route, ['HERP-relay1', 'HERP-relay2']);
    expect(forwarded.hopCount, 2);
  });

  test('forwardedBy keeps null location null', () {
    final sos = SosMessage(
      id: 'n',
      originDeviceId: 'o',
      createdAt: createdAt,
    ).forwardedBy('r');
    expect(sos.latitude, isNull);
    expect(sos.hasLocation, isFalse);
  });

  test('forwardedBy rejects repeat visits and exceeded hop limit', () {
    expect(() => full().forwardedBy('HERP-relay1'), throwsStateError);

    final atLimit = SosMessage(
      id: 'x',
      originDeviceId: 'o',
      createdAt: createdAt,
      route: const ['a', 'b'],
      maxHops: 2,
    );
    expect(atLimit.canForward, isFalse);
    expect(() => atLimit.forwardedBy('c'), throwsStateError);
  });

  test('missing required field throws', () {
    expect(
      () =>
          SosMessage.decode('{"originDeviceId":"x","createdAt":"2025-01-01"}'),
      throwsFormatException,
    );
  });

  group('route with the origin as first entry', () {
    const origin = 'origin-node';
    SosMessage created({int maxHops = 10}) => SosMessage(
      id: 'sos-r',
      originDeviceId: origin,
      createdAt: createdAt,
      category: 'Fire',
      description: 'Smoke',
      latitude: 18.5,
      longitude: 73.8,
      route: const [origin],
      maxHops: maxHops,
    );

    test('a new SOS has zero hops', () {
      expect(created().hopCount, 0);
      expect(created().toJson()['hopCount'], 0);
    });

    test('relays append their own ID and increase the hop count', () {
      final once = created().forwardedBy('relay-a');
      final twice = once.forwardedBy('relay-b');

      expect(once.route, [origin, 'relay-a']);
      expect(once.hopCount, 1);
      expect(twice.route, [origin, 'relay-a', 'relay-b']);
      expect(twice.hopCount, 2);
      expect(twice.toJson()['hopCount'], 2);
    });

    test('origin, ID, timestamp and coordinates never change', () {
      final relayed = created()
          .forwardedBy('relay-a')
          .forwardedBy('relay-b')
          .forwardedBy('relay-c');
      final decoded = SosMessage.decode(relayed.encode());

      expect(decoded.originDeviceId, origin);
      expect(decoded.route.first, origin);
      expect(decoded.id, 'sos-r');
      expect(decoded.createdAt, createdAt);
      expect(decoded.latitude, 18.5);
      expect(decoded.longitude, 73.8);
      expect(decoded.category, 'Fire');
      expect(decoded.hopCount, 3);
    });

    test('the origin and earlier relays cannot be added again', () {
      final relayed = created().forwardedBy('relay-a');

      expect(relayed.hasVisited(origin), isTrue);
      expect(() => relayed.forwardedBy(origin), throwsStateError);
      expect(() => relayed.forwardedBy('relay-a'), throwsStateError);
      expect(relayed.route, [origin, 'relay-a']);
    });

    test('a legacy route without the origin still rejects the origin', () {
      final legacy = SosMessage(
        id: 'old',
        originDeviceId: origin,
        createdAt: createdAt,
        route: const ['relay-a'],
      );
      expect(legacy.hopCount, 1);
      expect(() => legacy.forwardedBy(origin), throwsStateError);
    });

    test('maxHops counts relays, not the origin', () {
      final sos = created(maxHops: 2).forwardedBy('a').forwardedBy('b');

      expect(sos.hopCount, 2);
      expect(sos.canForward, isFalse);
      expect(() => sos.forwardedBy('c'), throwsStateError);
      expect(SosMessage.decode(sos.encode()).canForward, isFalse);
    });
  });

  group('validation on decode', () {
    Map<String, dynamic> valid() => full().toJson();

    void expectRejected(Map<String, dynamic> json) {
      expect(() => SosMessage.fromJson(json), throwsFormatException);
    }

    test('a valid message is accepted', () {
      expect(SosMessage.fromJson(valid()).id, 'sos-1');
    });

    test('empty id or origin is rejected', () {
      expectRejected(valid()..['id'] = ' ');
      expectRejected(valid()..['originDeviceId'] = '');
      expectRejected(valid()..['originDeviceId'] = 42);
    });

    test('invalid timestamp is rejected', () {
      expectRejected(valid()..['createdAt'] = 'yesterday');
      expectRejected(valid()..remove('createdAt'));
    });

    test('only one coordinate is rejected', () {
      expectRejected(valid()..['latitude'] = null);
      expectRejected(valid()..['longitude'] = null);
    });

    test('out-of-range coordinates are rejected', () {
      expectRejected(valid()..['latitude'] = 91);
      expectRejected(valid()..['longitude'] = -181);
      expectRejected(valid()..['latitude'] = '12.5');
    });

    test('both coordinates null is valid', () {
      final sos = SosMessage.fromJson(
        valid()
          ..['latitude'] = null
          ..['longitude'] = null,
      );
      expect(sos.hasLocation, isFalse);
    });

    test('bad route is rejected', () {
      expectRejected(valid()..['route'] = ['a', 'a']);
      expectRejected(valid()..['route'] = ['a', 3]);
      expectRejected(valid()..['route'] = 'a');
    });

    test('bad maxHops or peopleAffected is rejected', () {
      expectRejected(valid()..['maxHops'] = 0);
      expectRejected(valid()..['peopleAffected'] = 0);
      expectRejected(valid()..['description'] = 5);
    });

    test('a stored hopCount that disagrees with the route is rejected', () {
      expectRejected(valid()..['hopCount'] = 99);
      expectRejected(valid()..['hopCount'] = 0);
      expectRejected(valid()..['hopCount'] = '1');
    });

    test('the origin appearing after the first entry is rejected', () {
      expectRejected(valid()..['route'] = ['HERP-relay1', 'HERP-abc']);
    });

    test('more hops than maxHops is rejected', () {
      expectRejected(
        valid()
          ..['route'] = ['HERP-abc', 'r1', 'r2', 'r3']
          ..['hopCount'] = 3
          ..['maxHops'] = 2,
      );
    });
  });

  group('hopCount through JSON', () {
    const origin = 'origin-node';
    SosMessage fresh() => SosMessage(
      id: 'sos-h',
      originDeviceId: origin,
      createdAt: createdAt,
      latitude: -33.8688,
      longitude: 151.2093,
      route: const [origin],
      maxHops: 3,
    );

    test('hop count survives every relay and round trip', () {
      var sos = SosMessage.decode(fresh().encode());
      expect(sos.hopCount, 0);
      expect(jsonDecode(sos.encode())['hopCount'], 0);

      for (final relay in ['r1', 'r2', 'r3']) {
        // Decode after each hop, as a real relay chain would.
        sos = SosMessage.decode(sos.forwardedBy(relay).encode());
      }

      expect(sos.hopCount, 3);
      expect(jsonDecode(sos.encode())['hopCount'], 3);
      expect(sos.route, [origin, 'r1', 'r2', 'r3']);
      expect(sos.originDeviceId, origin);
      expect(sos.latitude, -33.8688);
      expect(sos.longitude, 151.2093);
    });

    test('maxHops is enforced after decoding', () {
      var sos = fresh();
      for (final relay in ['r1', 'r2', 'r3']) {
        sos = SosMessage.decode(sos.forwardedBy(relay).encode());
      }
      expect(sos.canForward, isFalse);
      expect(() => sos.forwardedBy('r4'), throwsStateError);
    });

    test('message without hopCount key derives it from the route', () {
      final json = fresh().forwardedBy('r1').toJson()..remove('hopCount');
      expect(SosMessage.fromJson(json).hopCount, 1);
    });

    test('legacy route without origin keeps its hop count', () {
      final sos = SosMessage.decode(
        '{"id":"old","originDeviceId":"o","createdAt":'
        '"2025-05-05T10:00:00.000Z","route":["a","b"],"hopCount":2,'
        '"maxHops":10}',
      );
      expect(sos.hopCount, 2);
      expect(SosMessage.decode(sos.encode()).hopCount, 2);
    });
  });
}
