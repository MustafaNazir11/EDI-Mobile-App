# HERP Team Integration Contract

Owner of this contract: Member 1 (SOS creation, message structure and location).
Change the SOS schema only after the whole team agrees, and update this file and
`test/features/sos/sos_message_test.dart` in the same change.

## 1. The shared SOS message

There is exactly one SOS model:
`lib/features/sos/models/sos_message.dart` → `class SosMessage`.
Do not create per-member copies of it.

| JSON key         | Dart type      | Required | Notes |
|------------------|----------------|----------|-------|
| `id`             | `String`       | yes      | Unique SOS ID. New messages use a UUID v4. Never regenerate. |
| `originDeviceId` | `String`       | yes      | Node ID of the phone that created the SOS (persistent UUID v4). Never a BLE address. Never changes. |
| `createdAt`      | `String` (ISO-8601 UTC) | yes | Creation time, e.g. `2026-01-02T03:04:05.000Z`. Dart: `DateTime` (UTC). |
| `category`       | `String?`      | no*      | `Medical`, `Fire`, `Accident`, `Safety` (or `Test` from the Nearby Devices test button). |
| `description`    | `String?`      | no*      | Trimmed free text, max 500 chars in the form. |
| `peopleAffected` | `int?`         | no       | ≥ 1 when present. |
| `additionalInfo` | `String?`      | no       | Max 300 chars in the form. `null` when blank. |
| `latitude`       | `double?`      | no       | −90…90. `null` when no location could be obtained. |
| `longitude`      | `double?`      | no       | −180…180. `null` when no location could be obtained. |
| `route`          | `List<String>` | no       | Node IDs in order: origin first, then each relay. No duplicates. Defaults to `[]` (old messages). |
| `hopCount`       | `int`          | always written; optional when reading | Number of relays (see below). Derived from `route`; when present on read it must match the route or the message is rejected. |
| `maxHops`        | `int`          | no       | Maximum number of relays, ≥ 1. Defaults to `10`. |

\* The form always fills `category` and `description`. They are nullable only so
messages from the older app version (which did not have them) still decode.

Rules:

- Coordinates are either both present or both `null`. Use `sos.hasLocation`.
  No fake/default coordinates (such as `0,0`) are ever written.
- Unknown JSON keys are ignored by `fromJson`, so adding optional keys later is
  backward compatible. Renaming or removing keys is not.
- Optional values are written as explicit `null`.

### Route and hop count

- `SosCreationService` creates every SOS with `route: [originDeviceId]`.
- Each relay appends its own node ID with `sos.forwardedBy(nodeId)`.
- `hopCount` = number of relays. When `route.first == originDeviceId` the origin
  is not counted (`route.length - 1`); for older messages whose route does not
  start with the origin every entry counts (`route.length`).
- `canForward` is `hopCount < maxHops`. `forwardedBy` throws `StateError` when the
  node is the origin, is already in the route, or the hop limit is reached.
- JSON: `toJson()` always writes `hopCount`. `fromJson()` recomputes it from
  `route` and checks the stored value: a mismatch, the origin appearing after
  the first route entry, or `hopCount > maxHops` throws `FormatException`. So
  encode/decode never resets or silently changes forwarding information. A
  message without the `hopCount` key (older format) is accepted and its hop
  count is derived from `route`.
- Never edit `route` or `hopCount` by hand; only `forwardedBy` changes them.

### JSON example (with and without location)

```json
{
  "id": "9f1c2a7b-e04d-4c1f-8a3b-6d5e2c1f0a9b",
  "originDeviceId": "3f2b8c1e-9a4d-4f6b-8e2a-1c5d7b9e0f12",
  "createdAt": "2026-01-02T03:04:05.000Z",
  "category": "Medical",
  "description": "Man collapsed near the main gate",
  "peopleAffected": 1,
  "additionalInfo": "Not breathing well",
  "latitude": 18.52043,
  "longitude": 73.85674,
  "route": ["3f2b8c1e-9a4d-4f6b-8e2a-1c5d7b9e0f12"],
  "hopCount": 0,
  "maxHops": 10
}
```

Without GPS the same message has `"latitude": null, "longitude": null`.
After one relay: `"route": ["3f2b…0f12", "<relay node id>"], "hopCount": 1`.

### Serialization and validation

```dart
final String text = sos.encode();          // jsonEncode(sos.toJson())
final SosMessage back = SosMessage.decode(text);
final Map<String, dynamic> map = sos.toJson();
final SosMessage fromMap = SosMessage.fromJson(map);
```

Over BLE the payload is `utf8.encode(sos.encode())` (see
`BleConnectionService.sendSosMessage`).

`fromJson` / `decode` throw `FormatException` (or a JSON decoding error) for:
missing or empty `id` / `originDeviceId`, invalid `createdAt`, only one
coordinate, coordinates out of range, wrong field types, non-string or
duplicated `route` entries, the origin appearing after the first route entry,
a `hopCount` that does not match the route, more hops than `maxHops`,
`maxHops` < 1 or `peopleAffected` < 1. Catch and drop such messages. Messages
written by the earlier app version pass.

## 2. Node identity

`lib/core/device/device_identity.dart`:

- `PersistentDeviceIdentityProvider.shared.getDeviceId()` returns this phone's
  node ID: a UUID v4 generated on first use and stored with
  `shared_preferences` (key `herp.node_id`). The same ID is returned after app
  restarts. It is removed only if the app's data is cleared or the app is
  uninstalled.
- Use the `shared` instance (not new instances) in app code.
- If storage fails, a per-run in-memory UUID is returned so SOS creation never
  blocks (`InMemoryDeviceIdentityProvider`).
- `SosCreationService` uses it by default for `originDeviceId`, and
  `NearbyDevicesScreen._forwardSos` uses it as the relay ID.

## 3. Creating an SOS (Member 1, done)

Flow in `ReportIncidentScreen` (`lib/features/incidents/screens/report_incident_screen.dart`).
No nearby device needs to be selected.

1. User fills the form; validation requires a category and a description; the
   people count must be ≥ 1 if given.
2. `SosCreationService.createSos(...)` first calls `buildSos(...)`, which
   builds a complete, valid `SosMessage` with no GPS involved: persistent
   `originDeviceId`, UUID `id`, UTC `createdAt`, emergency details,
   `route: [originDeviceId]` and `null` coordinates.
3. Only then is location attempted. If **Add Location** already produced
   coordinates they are reused; otherwise one attempt is made via
   `LocationService.tryGetCurrentLocation()`:
   - never throws; 10 s GPS limit, high accuracy;
   - on GPS timeout or a GPS error (with permission granted and location on),
     it falls back to the platform's last known position only if that position
     has a timestamp and is at most 10 minutes old (`isLastKnown: true`; the
     form says "Last known location");
   - disabled location, denied permission or no usable fallback → `null`
     coordinates and a reason (`LocationFailureReason`).
   The older `LocationService.getCurrentLocation()` keeps its original
   behaviour (throws, 30 s, best accuracy) for the Nearby Devices
   "Get GPS location" button and is not used for SOS creation.
4. If a location was obtained, `sos.withCoordinates(lat, lng)` attaches it.
   Only the coordinates change; ID, origin, timestamp, details and route stay
   the same. Without a location the SOS from step 2 is used as is. Creation
   always succeeds regardless of location.
5. The message is passed to the injected `SosSender.send(sos)`.
6. The dialog reports only what is known: "SOS created, not sent" or
   "SOS handed to sender … not confirmed as received". It never claims delivery.
   It also says when no location or a last known location was attached.

Related files:

- `lib/features/sos/services/sos_creation_service.dart`: `SosCreationService`, `SosCreationResult`.
- `lib/features/sos/services/sos_sender.dart`: `SosSender`, `SosSendResult`, `UnavailableSosSender`.
- `lib/core/location/location_service.dart`: `LocationService`, `LocationResult`, `LocationFailureReason`, `LocationGateway`.
- `lib/core/device/device_identity.dart`: `DeviceIdentityProvider`, `PersistentDeviceIdentityProvider`, `InMemoryDeviceIdentityProvider`, `generateUuidV4`.

## 4. Integration points for the other members

### Member 2: discovery

Use `SosMessage` as is; do not change its schema. Nothing in discovery should
need to read SOS fields. If you need the local node ID (e.g. for an advertised
name), use `PersistentDeviceIdentityProvider.shared` so it matches
`originDeviceId`.

### Member 3: connection and forwarding

**Wire the form to BLE** by implementing `SosSender`:

```dart
class BleSosSender implements SosSender {
  @override
  Future<SosSendResult> send(SosMessage sos) async {
    // Use BleConnectionService.sendSosMessage(device, sos) for nearby peers.
    // Return SosSendResult.accepted(...) only when a write actually completed;
    // otherwise SosSendResult.notSent(reason). Do not throw for normal failures.
  }
}
```

Then pass it where the screen is opened (`home_screen.dart`, two places):
`ReportIncidentScreen(sender: BleSosSender())`. Until then the form uses
`UnavailableSosSender`, which truthfully reports "not sent".

`SosSendStatus` has no "delivered/received" value because the current BLE write
is not acknowledged. If you add a receiver acknowledgement, add a new status and
update the dialog in `_submitReport`.

**Forwarding rules:**

- Get the local node ID from `PersistentDeviceIdentityProvider.shared`.
- Forward with `sos.forwardedBy(nodeId)` only. It preserves `id`,
  `originDeviceId`, `createdAt`, all emergency details and coordinates
  (including `null`), and appends to `route`.
- Check `sos.canForward` and `sos.hasVisited(nodeId)` first (`forwardedBy`
  throws `StateError` otherwise).
- Deduplicate by `sos.id`.
- `route` entries are HERP node IDs, not BLE `remoteId`s. The existing
  `forwardedSos.hasVisited(result.device.remoteId.str)` check in
  `NearbyDevicesScreen._forwardSos` compares a BLE address and so never matches;
  avoiding resend to previous nodes needs the peer's node ID (Member 2/3).
- Payload size: with a maximum-length description (500 chars) and additional
  info (300 chars) the JSON is roughly 1 KB, more for non-ASCII text. The
  current single `write()` does not request a long write or check the MTU;
  make sure the write path handles it.

### Member 4: storage and sync

- Persist `sos.toJson()` / `sos.encode()` and restore with `SosMessage.fromJson`
  / `decode`. Store the JSON as-is; do not drop `null` coordinates or convert
  them to `0`, and do not reorder `route`.
- Use `id` as the primary key; the same SOS arriving twice is a duplicate.
- Keep `createdAt` as received (UTC ISO string); do not replace it with the
  storage time.
- `shared_preferences` is already a dependency (used for the node ID). Do not
  write to the key `herp.node_id`.
- To queue unsent SOS messages, wrap or implement `SosSender` (e.g. save first,
  then try BLE / backend) so the form does not need changing.

**After integration (`integration/member-4`):**

- Two interfaces, two jobs. `SosSender` (above) accepts a new SOS from the
  form. `SosPeerTransport` (`lib/core/transport/sos_peer_transport.dart`)
  delivers one SOS to one recipient node and is what
  `SosDeliveryService.attemptDelivery` calls; BLE and the backend implement it.
- Save with `SosRepository.saveSosIfNotExists` (the primary key makes it the
  duplicate check). Report an SOS as saved only if
  `AppStartup.instance.storage.value == StorageState.ready` and the save
  returned without error.
- There is one delivery record per (SOS, recipient); queuing the same pair
  again is a no-op. Corrupt payloads are marked `corrupt` and skipped. SOS
  older than `AppStartup.sosMaxAge` are marked `expired` at startup and no
  longer forwarded. Backend upload issues: `docs/BACKEND_SYNC_ISSUES.md`.

## 5. Testing without hardware

- Fake location: implement `LocationGateway` (`getCurrentLocation`,
  `getLastKnownLocation`, permission and service checks) and pass it to
  `LocationService(gateway: ..., clock: ...)`.
- Fake sending: implement `SosSender`.
- Fixed IDs/time/identity: `SosCreationService(idGenerator: ..., clock: ..., deviceIdentity: ...)`.
- Node ID storage: `SharedPreferences.setMockInitialValues({})`.

See `test/core/`, `test/features/sos/` and `test/features/incidents/`.
