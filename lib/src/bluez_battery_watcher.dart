import 'dart:async';

import 'package:dbus/dbus.dart';

const _adapterInterface = 'org.bluez.Adapter1';
const _deviceInterface = 'org.bluez.Device1';
const _batteryInterface = 'org.bluez.Battery1';

/// BlueZ claims the battery service of a peripheral for itself and hides it
/// from GATT clients, publishing the level as org.bluez.Battery1 on the device
/// object instead. This follows that interface for every device BlueZ knows.
/// It also tracks the adapters, so the BLE stack is only set up when there is
/// one.
class BluezBatteryWatcher {
  BluezBatteryWatcher(this.onLevel);

  /// Called with the address of the device and its charge in percent.
  final void Function(String deviceId, int level) onLevel;

  DBusRemoteObjectManager? _manager;
  final Map<DBusObjectPath, String> _addresses = {};
  final Map<DBusObjectPath, int> _levels = {};
  final Set<DBusObjectPath> _adapters = {};
  bool _loaded = false;

  /// The level BlueZ currently publishes for [deviceId], if any.
  int? levelFor(String deviceId) {
    for (var entry in _levels.entries) {
      if (_addresses[entry.key] == deviceId) return entry.value;
    }
    return null;
  }

  /// Starts watching and resolves to whether BlueZ has an adapter. Safe to
  /// call again, a failed initial read is retried.
  Future<bool> start() async {
    var manager = _manager ?? await _connect();
    if (manager == null) return false;
    if (!_loaded) {
      try {
        // A stuck bluetoothd would otherwise block for the D-Bus default of 25s.
        var objects = await manager.getManagedObjects().timeout(
          const Duration(seconds: 3),
        );
        objects.forEach(_handleInterfaces);
        _loaded = true;
      } catch (e) {
        print('failed to read bluez objects: $e');
      }
    }
    return _adapters.isNotEmpty;
  }

  Future<DBusRemoteObjectManager?> _connect() async {
    var client = DBusClient.system();
    try {
      // Connects before subscribing. As the first call, the subscription would
      // leave a connection error unhandled.
      await client.getId().timeout(const Duration(seconds: 3));
    } catch (e) {
      print('failed to connect to the system bus: $e');
      // A failed client never connects again, a retry needs a new one.
      client.close().catchError((_) {});
      return null;
    }
    var manager = _manager = DBusRemoteObjectManager(
      client,
      name: 'org.bluez',
      path: DBusObjectPath('/'),
    );
    // Listen before the initial read so nothing published in between is lost.
    manager.signals.listen(
      _handleSignal,
      onError: (e) {
        print('bluez watch failed: $e');
      },
    );
    return manager;
  }

  void _handleSignal(DBusSignal signal) {
    if (signal is DBusObjectManagerInterfacesAddedSignal) {
      _handleInterfaces(signal.changedPath, signal.interfacesAndProperties);
    } else if (signal is DBusObjectManagerInterfacesRemovedSignal) {
      // Battery1 goes away on disconnect, the level it carried is stale then.
      if (signal.interfaces.contains(_batteryInterface)) {
        _levels.remove(signal.changedPath);
      }
      if (signal.interfaces.contains(_deviceInterface)) {
        _addresses.remove(signal.changedPath);
      }
      if (signal.interfaces.contains(_adapterInterface)) {
        _adapters.remove(signal.changedPath);
      }
    } else if (signal is DBusPropertiesChangedSignal &&
        signal.propertiesInterface == _batteryInterface) {
      _handleBattery(signal.path, signal.changedProperties);
    }
  }

  void _handleInterfaces(
    DBusObjectPath path,
    Map<String, Map<String, DBusValue>> interfaces,
  ) {
    if (interfaces.containsKey(_adapterInterface)) _adapters.add(path);
    var address = interfaces[_deviceInterface]?['Address'];
    if (address is DBusString) _addresses[path] = address.value.toLowerCase();
    _handleBattery(path, interfaces[_batteryInterface]);
  }

  void _handleBattery(DBusObjectPath path, Map<String, DBusValue>? properties) {
    var percentage = properties?['Percentage'];
    if (percentage is! DBusByte) return;
    _levels[path] = percentage.value;
    var address = _addresses[path];
    if (address != null) onLevel(address, percentage.value);
  }
}
