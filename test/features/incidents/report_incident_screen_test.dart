import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/core/location/location_service.dart';
import 'package:herp_mobile/features/incidents/screens/report_incident_screen.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:herp_mobile/features/sos/services/sos_creation_service.dart';
import 'package:herp_mobile/features/sos/services/sos_sender.dart';

class _Gateway implements LocationGateway {
  _Gateway({this.gpsWorks = true});
  final bool gpsWorks;
  int calls = 0;

  @override
  Future<bool> isLocationServiceEnabled() async => gpsWorks;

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
  }) async {
    calls++;
    return const SosLocation(latitude: 12.34567, longitude: 76.54321);
  }

  @override
  Future<SosLocation?> getLastKnownLocation() async => null;
}

class _Identity implements DeviceIdentityProvider {
  @override
  Future<String> getDeviceId() async => 'HERP-screen-test';
}

class _RecordingSender implements SosSender {
  _RecordingSender(this.result);
  final SosSendResult result;
  final List<SosMessage> sent = [];

  @override
  Future<SosSendResult> send(SosMessage sos) async {
    sent.add(sos);
    return result;
  }
}

class _SlowSender implements SosSender {
  final completer = Completer<SosSendResult>();
  int calls = 0;

  @override
  Future<SosSendResult> send(SosMessage sos) {
    calls++;
    return completer.future;
  }
}

class _ThrowingSender implements SosSender {
  @override
  Future<SosSendResult> send(SosMessage sos) async =>
      throw StateError('transport exploded');
}

void main() {
  Future<void> pumpScreen(
    WidgetTester tester, {
    required SosSender sender,
    bool gpsWorks = true,
    String? initialCategory,
    _Gateway? gateway,
  }) async {
    tester.view.physicalSize = const Size(800, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final locationService = LocationService(
      gateway: gateway ?? _Gateway(gpsWorks: gpsWorks),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: ReportIncidentScreen(
          initialCategory: initialCategory,
          locationService: locationService,
          creationService: SosCreationService(
            locationService: locationService,
            deviceIdentity: _Identity(),
            idGenerator: () => 'sos-fixed-id',
          ),
          sender: sender,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder field(String label) => find.widgetWithText(TextFormField, label);

  Future<void> fillForm(WidgetTester tester) async {
    await tester.tap(find.text('Medical'));
    await tester.enterText(field('Describe the emergency'), 'Man collapsed');
    await tester.enterText(field('Number of people affected'), '2');
    await tester.enterText(field('Additional information'), 'Bleeding');
    await tester.pump();
  }

  Future<void> submit(WidgetTester tester) async {
    await tester.tap(find.text('Submit Emergency Report'));
    await tester.pumpAndSettle();
  }

  testWidgets('validation blocks submission and nothing is sent', (
    tester,
  ) async {
    final sender = _RecordingSender(const SosSendResult.accepted('ok'));
    await pumpScreen(tester, sender: sender);

    await submit(tester);

    expect(find.text('Select an emergency category.'), findsOneWidget);
    expect(find.text('Describe the emergency.'), findsOneWidget);
    expect(sender.sent, isEmpty);
  });

  testWidgets('people affected must be at least 1 when provided', (
    tester,
  ) async {
    final sender = _RecordingSender(const SosSendResult.accepted('ok'));
    await pumpScreen(tester, sender: sender);
    await fillForm(tester);
    await tester.enterText(field('Number of people affected'), '0');

    await submit(tester);

    expect(find.text('Enter a number of 1 or more.'), findsOneWidget);
    expect(sender.sent, isEmpty);
  });

  testWidgets('valid submission passes the correct SOS to the sender', (
    tester,
  ) async {
    final sender = _RecordingSender(
      const SosSendResult.accepted('Handed to the sending interface.'),
    );
    await pumpScreen(tester, sender: sender);
    await fillForm(tester);
    await tester.tap(find.text('Add Location'));
    await tester.pumpAndSettle();
    expect(find.textContaining('12.34567'), findsOneWidget);

    await submit(tester);

    expect(sender.sent, hasLength(1));
    final sos = sender.sent.single;
    expect(sos.id, 'sos-fixed-id');
    expect(sos.originDeviceId, 'HERP-screen-test');
    expect(sos.route, ['HERP-screen-test']);
    expect(sos.hopCount, 0);
    expect(sos.category, 'Medical');
    expect(sos.description, 'Man collapsed');
    expect(sos.peopleAffected, 2);
    expect(sos.additionalInfo, 'Bleeding');
    expect(sos.latitude, 12.34567);
    expect(sos.longitude, 76.54321);

    expect(find.text('SOS handed to sender'), findsOneWidget);
    expect(
      find.textContaining('not been confirmed as received'),
      findsOneWidget,
    );
    expect(find.textContaining('No location was attached'), findsNothing);
  });

  testWidgets('submission without tapping Add Location still gets GPS', (
    tester,
  ) async {
    final sender = _RecordingSender(const SosSendResult.accepted('ok'));
    final gateway = _Gateway();
    await pumpScreen(tester, sender: sender, gateway: gateway);
    await fillForm(tester);

    await submit(tester);

    expect(gateway.calls, 1);
    expect(sender.sent.single.hasLocation, isTrue);
  });

  testWidgets('location failure does not prevent the SOS being sent', (
    tester,
  ) async {
    final sender = _RecordingSender(const SosSendResult.accepted('ok'));
    await pumpScreen(tester, sender: sender, gpsWorks: false);
    await fillForm(tester);

    await submit(tester);

    expect(sender.sent, hasLength(1));
    expect(sender.sent.single.latitude, isNull);
    expect(sender.sent.single.longitude, isNull);
    expect(sender.sent.single.description, 'Man collapsed');
    expect(find.textContaining('No location was attached'), findsOneWidget);
  });

  testWidgets('Add Location failure is shown and SOS can still be sent', (
    tester,
  ) async {
    final sender = _RecordingSender(const SosSendResult.accepted('ok'));
    await pumpScreen(tester, sender: sender, gpsWorks: false);
    await fillForm(tester);

    await tester.tap(find.text('Add Location'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('will be sent without a location'),
      findsOneWidget,
    );

    await submit(tester);
    expect(sender.sent, hasLength(1));
  });

  testWidgets('a sender that sends nothing is reported as not sent', (
    tester,
  ) async {
    await pumpScreen(tester, sender: const UnavailableSosSender());
    await fillForm(tester);

    await submit(tester);

    expect(find.text('SOS created, not sent'), findsOneWidget);
    expect(find.textContaining('No transmission channel'), findsOneWidget);
    expect(find.textContaining('delivered'), findsNothing);
    expect(find.text('SOS handed to sender'), findsNothing);
  });

  testWidgets('a throwing sender is handled and reported as a failure', (
    tester,
  ) async {
    await pumpScreen(tester, sender: _ThrowingSender());
    await fillForm(tester);

    await submit(tester);

    expect(find.text('SOS created, not sent'), findsOneWidget);
    expect(find.textContaining('transport exploded'), findsOneWidget);
    expect(find.text('SOS handed to sender'), findsNothing);
  });

  testWidgets('typed details survive the category error appearing', (
    tester,
  ) async {
    final sender = _RecordingSender(const SosSendResult.accepted('ok'));
    await pumpScreen(tester, sender: sender);
    await tester.enterText(field('Describe the emergency'), 'Gas leak');

    await submit(tester); // fails: no category selected
    expect(find.text('Select an emergency category.'), findsOneWidget);
    expect(sender.sent, isEmpty);

    await tester.tap(find.text('Safety'));
    await tester.pump();
    await submit(tester);

    expect(sender.sent.single.description, 'Gas leak');
    expect(sender.sent.single.category, 'Safety');
  });

  testWidgets('submit is ignored while a submission is in progress', (
    tester,
  ) async {
    final sender = _SlowSender();
    await pumpScreen(tester, sender: sender);
    await fillForm(tester);

    await tester.tap(find.text('Submit Emergency Report'));
    await tester.pump();
    expect(find.text('Sending...'), findsOneWidget);
    await tester.tap(find.text('Sending...'));
    await tester.pump();

    sender.completer.complete(const SosSendResult.accepted('ok'));
    await tester.pumpAndSettle();
    expect(sender.calls, 1);
  });

  testWidgets('initial category from the home screen is preselected', (
    tester,
  ) async {
    final sender = _RecordingSender(const SosSendResult.accepted('ok'));
    await pumpScreen(tester, sender: sender, initialCategory: 'Fire');
    await tester.enterText(field('Describe the emergency'), 'Smoke');

    await submit(tester);

    expect(sender.sent.single.category, 'Fire');
    expect(sender.sent.single.peopleAffected, isNull);
    expect(sender.sent.single.additionalInfo, isNull);
  });
}
