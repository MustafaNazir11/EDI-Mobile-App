package com.example.herp_mobile

import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import dev.steenbakker.flutter_ble_peripheral.FlutterBlePeripheralPlugin
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.example.herp_mobile/platform"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAndroidSdkInt" -> result.success(Build.VERSION.SDK_INT)
                "prepareBleAdvertising" -> result.success(prepareBleAdvertising(flutterEngine))
                else -> result.notImplemented()
            }
        }
    }

    private fun prepareBleAdvertising(flutterEngine: FlutterEngine): String {
        if (!packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)) {
            return "unsupported"
        }

        val bluetoothManager =
            getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        val adapter = bluetoothManager?.adapter ?: return "unsupported"

        if (!adapter.isEnabled) {
            return "bluetoothOff"
        }

        val advertiser = try {
            adapter.bluetoothLeAdvertiser
        } catch (_: SecurityException) {
            return "unauthorized"
        } ?: return "unsupported"

        // flutter_ble_peripheral caches mBluetoothLeAdvertiser once when the
        // engine attaches. If Bluetooth was OFF at launch, that field stays null
        // after Bluetooth is enabled and triggers a NullPointerException in
        // FlutterBlePeripheralManager.start(). Refresh it while Bluetooth is ON.
        try {
            val plugin = flutterEngine.plugins.get(FlutterBlePeripheralPlugin::class.java)
            if (plugin != null) {
                val managerField = FlutterBlePeripheralPlugin::class.java
                    .getDeclaredField("flutterBlePeripheralManager")
                managerField.isAccessible = true
                val manager = managerField.get(plugin)
                if (manager != null) {
                    val advertiserField = manager.javaClass
                        .getDeclaredField("mBluetoothLeAdvertiser")
                    advertiserField.isAccessible = true
                    if (advertiserField.get(manager) == null) {
                        advertiserField.set(manager, advertiser)
                    }
                }
            }
        } catch (_: Throwable) {
            // Best-effort refresh; Dart error handling guards any remaining failure.
        }

        return "ready"
    }
}
