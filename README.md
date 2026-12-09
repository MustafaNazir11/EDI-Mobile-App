# HERP Mobile (`herp_mobile`)

**HERP (Hybrid Emergency Response Protocol)** is an offline-first Flutter mobile application designed for disaster and emergency response when cellular or internet connectivity is unavailable. Devices discover nearby HERP peers over Bluetooth Low Energy (BLE), exchange and multi-hop relay SOS payloads with persistent node identities, store SOS records locally in SQLite, and sync to a backend when connectivity returns.

---

## 1. Project Overview

- **Package name:** `herp_mobile` (`applicationId` / Android namespace: `com.example.herp_mobile`)
- **Offline-first SOS creation:** Citizen users can report `Medical`, `Fire`, `Accident`, or `Safety` emergencies even without GPS or internet.
- **BLE permissions & nearby devices UI (Member 2):** Android 11 / 12+ runtime permission handling, the Android advertiser refresh in `MainActivity`, and the Nearby HERP Devices screen.
- **BLE transport (Member 3):** One app-wide `BleTransportService`, started at app launch, owns advertising, scanning, the GATT server and the framed SOS transfer protocol. Each phone advertises its full 16-byte node ID in the scan response; peers are keyed by node ID, follow address rotation, and go stale 30 s after their last advertisement.
- **Offline storage & sync (Member 4):** SQLite persistence (`sos`, `seen_ids`, `deliveries`), exponential-backoff retry queue, and optional backend upload when online.

---

## 2. Project Architecture & Team Ownership

```text
lib/
├── main.dart                                  # App entry point, offline-first AppStartup
├── core/
│   ├── auth/auth_service.dart                 # Member 4: Backend auth
│   ├── ble/
│   │   ├── ble_constants.dart                 # Shared UUIDs, node-ID manufacturer ID, BleErrorFormatter (M2)
│   │   ├── ble_permissions.dart               # Member 2: Android 11 / 12+ runtime permission manager
│   │   ├── ble_transport_service.dart         # Member 3: App-wide owner of the BLE lifecycle
│   │   ├── ble_advertise_service.dart         # Member 3: The one advertisement + GATT server
│   │   ├── ble_discovery_service.dart         # Member 3: FbpBleScanner + scan watchdog
│   │   ├── ble_peer_directory.dart            # Member 3: Nearby peers by node ID, freshness
│   │   ├── ble_peer_connector.dart            # Member 3: Send to a peer by node ID
│   │   ├── ble_gatt_link.dart, ble_frame*.dart, ble_transfer*.dart # Member 3: Framed transfer protocol
│   │   └── ble_connection_service.dart        # Legacy JSON SOS write (test send / relay on the screen)
│   ├── device/device_identity.dart            # Member 1: Persistent UUID v4 node ID (`herp.node_id`)
│   ├── location/location_service.dart         # Member 1: GPS location & fallback
│   ├── network/                               # Member 4: Connectivity & backend HTTP client
│   ├── sos/                                   # Member 4: Backend upload service
│   ├── startup/app_startup.dart               # Member 4: Non-blocking startup orchestration
│   ├── storage/                               # Member 4: SQLite database, repository, delivery queue
│   ├── theme/                                 # Member 1: Material theme & colors
│   └── transport/sos_peer_transport.dart        # Member 4: Peer delivery interface
└── features/
    ├── ble/screens/nearby_devices_screen.dart # Shared (M2/M3/M1): read-only view of the transport, relay & GPS test UI
    ├── home/screens/home_screen.dart          # Member 1: Citizen home dashboard
    ├── incidents/screens/report_incident_screen.dart # Member 1: Emergency SOS form
    └── sos/
        ├── models/sos_message.dart            # Member 1: Shared SOS JSON contract
        └── services/                          # Member 1: SOS creation & sender boundary
```

Integration rules across all members are documented in [TEAM_INTEGRATION.md](docs/TEAM_INTEGRATION.md).

---

## 3. Existing Technology Stack

Verified from `pubspec.yaml`, `android/app/build.gradle.kts`, `android/settings.gradle.kts`, and `android/gradle/wrapper/gradle-wrapper.properties`:

- **Framework & Language:** Flutter `3.50.2` (`stable`), Dart `3.14.2` (SDK constraint `^3.13.5`)
- **Android Build Toolchain:**
  - Gradle `9.3.1` (`gradle-9.3.1-all.zip`)
  - Android Gradle Plugin (AGP) `9.1.1`
  - Kotlin Gradle Plugin `2.4.0`
  - Oracle JDK `17` (`17.0.12+8-LTS-286`)
  - `compileSdk = 37`, `minSdk = flutter.minSdkVersion` (`24`), `targetSdk = flutter.targetSdkVersion` (`36`), `ndkVersion = flutter.ndkVersion` (`28.2.13676358`)
- **Core Packages:**
  - `flutter_blue_plus: ^2.3.14` (BLE central scanning & GATT client)
  - `flutter_ble_peripheral: ^3.1.0` (BLE peripheral advertising & GATT server)
  - `permission_handler: ^13.0.2` (runtime permissions)
  - `shared_preferences: ^2.5.6` (persistent `herp.node_id`)
  - `geolocator: ^14.1.2` (GPS location for SOS)
  - `sqflite: ^2.3.0`, `path: ^1.9.0` (local SQLite storage)
  - `connectivity_plus: ^6.0.0`, `http: ^1.6.0`, `flutter_secure_storage: ^11.2.0`
- **Dev / Test Packages:**
  - `flutter_lints: ^6.0.0`, `sqflite_common_ffi: ^2.3.2`, `test: ^1.31.1`

---

## 4. Prerequisites for Windows

- **OS:** Windows 11 (64-bit)
- **Git for Windows** (`git --version`)
- **PowerShell** (built into Windows 11)
- **Visual Studio Code** with the **Flutter** and **Dart** extensions
- **Flutter SDK `3.50.2`** (already installed at `E:\Download\flutter_setup\flutter`)
- **Oracle JDK 17** (`17.0.12`)
- **Android SDK Command-Line Tools** (no Android Studio installation required)

---

## 5. Flutter and Dart Verification

Run in PowerShell:

```powershell
flutter --version
dart --version
flutter doctor -v
```

Expected output confirms:
- `Flutter 3.50.2 • channel stable`
- `Tools • Dart 3.14.2`
- `[√] Android toolchain` with `Platform android-36` (and `android-37.0` after Gradle build) and `All Android licenses accepted.`

---

## 6. Java / JDK Verification

Run in PowerShell:

```powershell
java -version
where.exe java
```

Expected: `java version "17.0.12" ... LTS` (Oracle JDK 17). Do not change `JAVA_HOME` if `flutter doctor -v` already detects JDK 17 cleanly.

---

## 7. Android SDK Setup Without Android Studio

Ensure `ANDROID_HOME` points to your SDK folder (e.g. `E:\Download\flutter_setup\AndriodSDK`) and verify installed SDK packages:

```powershell
$env:ANDROID_HOME
& "$env:ANDROID_HOME\cmdline-tools\latest\bin\sdkmanager.bat" --list_installed
```

To accept Android SDK licenses (if ever prompted on a fresh machine):

```powershell
flutter doctor --android-licenses
```

To add `platform-tools` (`adb.exe`) temporarily in your current PowerShell session:

```powershell
$env:Path += ";$env:ANDROID_HOME\platform-tools"
adb version
```

---

## 8. Required SDK Platforms, Build Tools, and NDK Versions

This project's `android/app/build.gradle.kts` and plugins require:
- **Platforms:** `platforms/android-36`, `platforms/android-37.0` (`compileSdk = 37`), plus `platforms/android-34` and `platforms/android-35` (used by plugin subprojects)
- **Build Tools:** `build-tools/36.0.0`
- **Platform Tools:** `platform-tools` (`adb`)
- **NDK (Side-by-side):** `ndk/28.2.13676358` (matches `flutter.ndkVersion`)

If NDK `28.2.13676358` is missing or failed mid-download, install it with the Android CLI (use `/` instead of `;` in PowerShell so `;` does not split arguments):

```powershell
& "$env:ANDROID_HOME\cmdline-tools\latest\bin\sdkmanager.bat" ndk/28.2.13676358
```

> **Note on Windows multi-drive builds:** Because this repository is on `E:\` while Pub's cache is in `C:\Users\<user>\AppData\Local\Pub\Cache`, `android/gradle.properties` sets `kotlin.incremental=false` to avoid Kotlin's cross-drive `IllegalArgumentException: this and base files have different roots`.

---

## 9. Exact Dependency Installation Commands

Fetch dependencies strictly according to `pubspec.lock` (do not run `flutter pub upgrade` unless coordinating with the team):

```powershell
cd "E:\folder d\Sem5\EDI_5\EDI_HERP\EDI-Mobile-App"
flutter pub get
```

---

## 10. Open the Project in VS Code

```powershell
cd "E:\folder d\Sem5\EDI_5\EDI_HERP\EDI-Mobile-App"
code .
```

Recommended VS Code extensions:
- `Dart-Code.dart-code`
- `Dart-Code.flutter`

---

## 11. Run Flutter Analysis

```powershell
flutter analyze
```

Verify that it reports **No issues found** on the agreed Flutter `3.47.7`.

---

## 12. Run Unit and Widget Tests

Run the full test suite:

```powershell
flutter test
```

Run only the BLE unit & widget tests:

```powershell
flutter test test/core/ble test/features/ble
```

---

## 13. Build the Debug APK

```powershell
flutter build apk --debug
```

Generated APK location:

```text
build\app\outputs\flutter-apk\app-debug.apk
```

---

## 14. Connect an Android Phone Using USB

1. Use a **data-capable USB cable** (charge-only cables will not show up in `adb`).
2. Plug the phone directly into a USB port on your Windows PC.
3. On the phone's USB notification, select **File Transfer / MTP** (not "No data transfer").

---

## 15. Enable USB Debugging on the Phone

1. Open **Settings → About phone**.
2. Tap **Build number** (or **MIUI/OS version** on Xiaomi/HyperOS) **7 times** until you see *"You are now a developer!"*.
3. Go back to **Settings → System → Developer options** (or **Additional settings → Developer options**).
4. Enable **USB debugging**.
   - On Xiaomi/Redmi/POCO phones, also enable **USB debugging (Security settings)** and **Install via USB** if prompted.
5. Reconnect the USB cable and tap **Allow** (check *Always allow from this computer*) on the **Allow USB debugging? RSA key fingerprint** dialog.

---

## 16. Verify the Connected Phone

```powershell
& "$env:ANDROID_HOME\platform-tools\adb.exe" devices -l
flutter devices
```

Confirm your device appears as `device` (not `unauthorized` or `offline`).

---

## 17. Install and Run the App

With one Android phone connected:

```powershell
flutter run
```

If multiple devices (e.g., Windows/Chrome + Android phone) are listed by `flutter devices`, pass the Android device ID explicitly:

```powershell
flutter devices
flutter run -d <ANDROID_DEVICE_ID>
```

---

## 18. Install the Debug APK Manually

Via ADB (fast install onto each connected phone):

```powershell
& "$env:ANDROID_HOME\platform-tools\adb.exe" install -r "build\app\outputs\flutter-apk\app-debug.apk"
```

Or without ADB:
1. Copy `build\app\outputs\flutter-apk\app-debug.apk` to the phone via USB or local transfer.
2. Open the `.apk` in the phone's **Files** app.
3. Allow **Install unknown apps** for your file manager when prompted, then tap **Install**.

---

## 19. How to Test BLE Scanning & Advertising

1. Open the app on **two or more** physical Android phones.
2. On the Home screen, tap **Nearby HERP Devices**.
3. Grant the runtime permissions when prompted (the app asks once at launch; the screen's **Grant Permissions** button asks again).
4. Confirm on each phone that the top card shows `BLE relay: Running` and `This node: HERP-XXXXXXXX`, with no red problem lines.
5. Wait a few seconds for each phone to receive the other's advertisement.
6. Confirm each peer appears **once** under `Discovered HERP peers (N)` with its `HERP-XXXXXXXX` label, full UUID v4 node ID, RSSI, and `Seen ... ago`.
7. Tap the **Send** icon on a peer card to send a `'Test'` SOS and verify the receiving phone displays the SOS payload and forwards it only to unvisited peers.

---

## 20. Android 11 (and Below, API ≤ 30) Permission Requirements

Declared in `android/app/src/main/AndroidManifest.xml`:
- `android.permission.BLUETOOTH` (`android:maxSdkVersion="30"`)
- `android.permission.BLUETOOTH_ADMIN` (`android:maxSdkVersion="30"`)
- `android.permission.ACCESS_FINE_LOCATION` and `android.permission.ACCESS_COARSE_LOCATION`

Runtime behavior (`BlePermissions` when `Build.VERSION.SDK_INT < 31`):
1. Requests **Location (`While using the app`)** at runtime (required by Android 11 for BLE scan callbacks).
2. Verifies **Location Services (GPS/Location toggle)** in Quick Settings are turned **ON** — Android 11 silently drops BLE scan results when Location Services are off.
3. Also keeps `ACCESS_FINE_LOCATION` available for Member 1's SOS GPS creation.

---

## 21. Android 12+ (API ≥ 31) Permission Requirements

Declared in `android/app/src/main/AndroidManifest.xml`:
- `android.permission.BLUETOOTH_SCAN` with `android:usesPermissionFlags="neverForLocation"`
- `android.permission.BLUETOOTH_CONNECT`
- `android.permission.BLUETOOTH_ADVERTISE`
- `ACCESS_FINE_LOCATION` / `ACCESS_COARSE_LOCATION` remain declared (without `maxSdkVersion`) solely for Member 1's `geolocator` GPS feature during SOS creation.

Runtime behavior (`BlePermissions` when `Build.VERSION.SDK_INT >= 31`):
1. Requests **Nearby devices** (`BLUETOOTH_SCAN`, `BLUETOOTH_CONNECT`, `BLUETOOTH_ADVERTISE`) only — BLE discovery does **not** prompt for Location.
2. Does not block BLE scanning if Location Services are toggled off on Android 12+.

---

## 22. Three-Phone Physical Testing Procedure

Prepare **3 physical Android phones** (e.g., **Phone A** [Android 12+], **Phone B** [Android 12+], **Phone C** [Android 11]):

1. **Install the same debug APK** on all three phones (`adb install -r build\app\outputs\flutter-apk\app-debug.apk`).
2. **Verify unique persistent IDs:** Open **Nearby HERP Devices** on A, B, and C. Grant permissions on each (on Phone C / Android 11, also ensure Location Services are ON). Record each phone's `This node: HERP-XXXXXXXX`. Verify all three are distinct and remain identical after force-closing and reopening the app.
3. **Verify cross-discovery & self-exclusion:** Confirm each phone discovers the other **2** peers (`Discovered HERP peers (2)`) and never lists itself. Confirm unrelated nearby Bluetooth devices (headphones, watches, TVs) do **not** appear.
4. **Verify live timestamp updates:** Watch `Seen ... ago` refresh while all 3 phones stay in range, without creating duplicate cards.
5. **Verify the screen does not own BLE:** On Phone B, leave the Nearby HERP Devices screen and return 2–3 times. On Phones A and C, confirm Phone B never disappears and keeps the same `nodeId`.
6. **Verify stale peer removal:** Turn off Bluetooth (or close the app) on Phone C. Wait ~45 seconds (stale after `30s`; pruned by the 15 s discovery watchdog). Confirm Phone C disappears from Phones A and B.
7. **Verify Bluetooth OFF/ON recovery:** On Phone A, toggle Bluetooth **OFF** for 5 seconds, then **ON**. Confirm the card shows a Bluetooth-off problem, then returns to `BLE relay: Running` within ~15 seconds without restarting the app, rediscovering Phones B and C.
8. **Verify SOS relay loop prevention (Member 3 integration):** Tap **Send** on Phone A toward Phone B while Phone C is nearby, and verify SOS forwarding uses verified `nodeId`s in `SosMessage.route`.

---

## 23. Troubleshooting Common Errors

| Error / Symptom | Cause | Solution |
|---|---|---|
| `Package ndk not found / 28.2.13676358` | Incomplete or missing NDK `28.2.13676358` | Run `& "$env:ANDROID_HOME\cmdline-tools\latest\bin\sdkmanager.bat" ndk/28.2.13676358` |
| `IllegalArgumentException: this and base files have different roots` | Windows cross-drive Kotlin incremental cache (`C:\` Pub cache vs `E:\` repo) | Ensure `kotlin.incremental=false` is present in `android/gradle.properties` |
| `adb` not recognized in PowerShell | `platform-tools` not in `PATH` | Call `& "$env:ANDROID_HOME\platform-tools\adb.exe"` or add `$env:ANDROID_HOME\platform-tools` to `PATH` |
| `adb devices` shows `unauthorized` | RSA debugging prompt not accepted on phone | Unlock phone, revoke USB debugging authorizations in Developer options, replug and tap **Allow** |
| `flutter pub get` fails offline | No internet or Pub cache lock | Check internet connection and re-run `flutter pub get` |

---

## 24. Common BLE Problems & Solutions

- **Android 11 discovers 0 devices:** Ensure both **Location permission** is granted AND **Location Services** are enabled in phone Quick Settings.
- **Permission permanently denied:** Tap **Open App Settings** in the on-screen warning card and enable **Nearby devices** (Android 12+) or **Location** (Android 11).
- **`ADVERTISE_FAILED_DATA_TOO_LARGE` on legacy BLE:** Avoided by leaving the device name out: the scan response holds only the node ID as manufacturer data (2 + 2 + 16 = 20 bytes, within Android's 31-byte legacy limit).
- **Peer temporarily disappears when Bluetooth toggles:** The transport rebuilds the GATT server when Bluetooth returns and its watchdog retries every 15 s; peers go stale 30 s after their last advertisement (`BlePeerDirectory.staleAfter`).
- **OEM battery optimization (Xiaomi / Realme / Samsung):** Keep the screen awake or disable aggressive battery optimization during multi-phone field tests, as Android throttles background BLE scans when the screen turns off.

---

## 25. BLE Discovery Details (integrated)

- **HERP Service UUID:** `7d2f3a10-6b84-4c91-a2e7-5f0d8b3c1001` (`BleConstants.herpServiceUuid`)
- **RX (write) characteristic:** `6e400002-b5a3-f393-e0a9-e50e24dcca9e` (`BleConstants.rxCharacteristicUuid`)
- **TX (notify) characteristic:** `6e400003-b5a3-f393-e0a9-e50e24dcca9e` (`BleConstants.txCharacteristicUuid`); every notification names it explicitly.
- **Advertising packet:** primary packet carries `herpServiceUuid`, connectable; the scan response carries the full 16-byte node ID as manufacturer data under `BleConstants.nodeIdManufacturerId` (`0xFFFF`, the Bluetooth SIG test ID: **test only, must be replaced before release**).
- **Discovery:** `FbpBleScanner` filters by `herpServiceUuid`; `BlePeerDirectory` keys peers by node ID, uses each scan result's own timestamp for freshness (an accumulated scan list cannot keep a departed peer alive), follows the newest address on rotation, and excludes this phone. No GATT connection is needed to identify a peer.
- **Ownership:** `BleTransportService.instance` (started by `AppStartup`) owns advertising, scanning and the GATT server. The Nearby HERP Devices screen only reads `status` and `nearbyPeers`; leaving it stops nothing.

---

## 26. Known Limitations

- **Simulated vs. physical BLE verification:** Automated tests under `test/core/ble` and `test/features/ble` use fakes and mocked platform channels. Multi-phone RF behavior, Android 11 vs. Android 12+ permission dialogs, and real Bluetooth toggling require physical Android device testing.
- **Test-only company ID:** the node ID is advertised under `0xFFFF`, which must not ship.
- **Two SOS paths share the RX characteristic:** the screen's test send / relay still writes legacy JSON, while the transport speaks the framed protocol; each ignores the other's bytes. Moving the screen to `BlePeerConnector` is later work.
- **Background scanning limits:** Android OS restricts continuous BLE scanning when the app is backgrounded or the screen is off for extended periods.
- **Pre-existing backend sync items:** Cloud upload issues documented in [BACKEND_SYNC_ISSUES.md](docs/BACKEND_SYNC_ISSUES.md) are outside Member 2's scope and remain for the backend sync owner.

---

## 27. Git Commands to Check Changes & Commit Only Member 2 Files

Check status and review diffs without touching other members' files:

```powershell
git status
git diff android/ lib/core/ble/ lib/features/ble/ README.md
```

Stage **only** Member 2's files (avoid committing unrelated `pubspec.lock` or desktop `generated_plugin_registrant` changes unless intended):

```powershell
git add `
  android/app/src/main/AndroidManifest.xml `
  android/app/src/main/kotlin/com/example/herp_mobile/MainActivity.kt `
  android/gradle.properties `
  lib/core/ble/ble_permissions.dart `
  lib/features/ble/screens/nearby_devices_screen.dart `
  test/core/ble/ble_permissions_test.dart `
  test/features/ble/nearby_devices_screen_test.dart `
  README.md

git status
git commit -m "<describe the Member 2 change>"
```

Since the BLE integration, scanning, advertising and the GATT server live in Member 3's files (`ble_transport_service.dart`, `ble_advertise_service.dart`, `ble_discovery_service.dart`, `ble_peer_directory.dart`); coordinate changes there with Member 3.
