# Backend sync: open issues (M4-10)

For the owner of cloud upload (`lib/core/sos/`, `lib/core/network/backend_client.dart`,
`lib/core/auth/auth_service.dart`). Found while integrating Member 4's branch.
None of these affect offline SOS creation, storage or BLE relay: uploads start
only after local storage is ready and are never awaited (`AppStartup`).

| # | Issue | Where | Effect |
|---|---|---|---|
| 1 | `_baseUrl.replace(path: '/incidents')` replaces the whole path, so the request goes to `http://localhost:8000/incidents`, not `/api/v1/incidents`. | `backend_client.dart:54`, `:93` | Every upload hits the wrong URL. Use `_baseUrl.resolve('incidents')` with a trailing `/` on the base, or build the path from `_baseUrl.path`. |
| 2 | The server address is hard-coded to `localhost`. On a phone, `localhost` is the phone itself. | `backend_client.dart:39`, `:184`; `auth_service.dart:57`, `:89` | No upload or login can reach the server from a device. Make the base URL configurable (e.g. `--dart-define`). |
| 3 | Plain `http://` is blocked by Android 9+ unless cleartext traffic is allowed. | same | Requests fail on devices even with a correct host. Use HTTPS, or a network security config for development only. |
| 4 | `SosUploadService._attemptSingleUpload` calls `createIncident` directly with no `try`/`catch`, bypassing `BackendSosSender`'s error handling. | `sos_upload_service.dart:95` | A failed upload throws out of an unawaited call (an unhandled async error), and no retry or `auth_required` state is recorded. Route uploads through `BackendSosSender`. |
| 5 | The upload omits the SOS `id`, `category`, `description`, `peopleAffected` and `additionalInfo`, and sends a fixed description. | `sos_upload_service.dart:95-98`, `backend_sender.dart` | Every phone that relayed the same SOS creates its own incident, and responders lose the emergency details. Send the SOS `id` and let the backend deduplicate on it. |
| 6 | Style: 8 `use_null_aware_elements` analyzer infos. | `backend_client.dart:62-65`, `:101-104` | None. |
