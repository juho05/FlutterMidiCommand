import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_midi_command/src/ble_midi_device.dart';
import 'package:flutter_midi_command/src/ble_midi_manager.dart';
import 'package:flutter_midi_command/src/midi_command_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

const _id = 'aa:bb:cc:dd:ee:ff';
const _cooldown = Duration(milliseconds: 100);

class _FakeBle extends UniversalBlePlatform {
  Completer<void>? connectGate;
  bool failConnect = false;
  final Set<String> connected = {};
  int scanStarts = 0;
  List<BleDevice> systemDevices = [];

  /// Mimics BlueZ, which reports the devices it holds when a scan starts.
  bool replayOnScanStart = false;

  @override
  Future<AvailabilityState> getBluetoothAvailabilityState() async =>
      AvailabilityState.poweredOn;

  @override
  Future<void> startScan({
    ScanFilter? scanFilter,
    PlatformConfig? platformConfig,
  }) async {
    scanStarts++;
    if (replayOnScanStart) advertise();
  }

  @override
  Future<void> stopScan() async {}

  @override
  Future<List<BleDevice>> getSystemDevices(List<String>? withServices) async =>
      systemDevices;

  @override
  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    ConnectionPlatformConfig? platformConfig,
  }) async {
    await connectGate?.future;
    if (failConnect) throw Exception('unreachable');
    connected.add(deviceId);
    updateConnection(deviceId, true);
  }

  @override
  Future<void> disconnect(String deviceId) async {
    connected.remove(deviceId);
    updateConnection(deviceId, false);
  }

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      connected.contains(deviceId)
      ? BleConnectionState.connected
      : BleConnectionState.disconnected;

  @override
  Future<List<BleService>> discoverServices(
    String deviceId,
    bool withDescriptors, {
    DiscoverServicesPlatformConfig? platformConfig,
  }) async => [
    BleService(MIDI_SERVICE_ID, [
      BleCharacteristic(MIDI_CHARACTERISTIC_ID, [
        CharacteristicProperty.notify,
        CharacteristicProperty.write,
      ], []),
    ]),
  ];

  @override
  Future<void> setNotifiable(
    String deviceId,
    String service,
    String characteristic,
    BleInputProperty bleInputProperty,
  ) async {}

  @override
  Future<int> requestMtu(String deviceId, int expectedMtu) async => 247;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  void advertise() =>
      updateScanResult(BleDevice(deviceId: _id, name: 'Pedal', rssi: -50));
}

void main() {
  late _FakeBle ble;
  late BleMidiManager manager;
  late StreamController<MidiPacket> rx;

  setUp(() {
    ble = _FakeBle();
    UniversalBle.setInstance(ble);
    rx = StreamController<MidiPacket>.broadcast();
    manager = BleMidiManager(
      rxStreamController: rx,
      onSetupEvent: (_) {},
      onDeviceDisconnected: (_) {},
      onBatteryLevel: (_) {},
      onBluetoothState: (_) {},
      watchBluez: false,
      failedConnectCooldown: _cooldown,
    );
  });

  tearDown(() async {
    await manager.teardown();
    await rx.close();
  });

  test('a device connecting while the scan stops stays listed', () async {
    await manager.startScanning();
    ble.advertise();
    var device = manager.devices[_id]!;

    ble.connectGate = Completer();
    var connect = manager.connect(device);
    await pumpEventQueue();
    manager.stopScanning();
    ble.connectGate!.complete();
    await connect;

    expect(manager.devices[_id], same(device));
    expect(device.connected, isTrue);
  });

  test('a failed connect drops the device until the scan restarts after the '
      'cooldown', () async {
    await manager.startScanning();
    ble.advertise();
    var scanStarts = ble.scanStarts;

    ble.failConnect = true;
    ble.replayOnScanStart = true;
    await expectLater(
      manager.connect(manager.devices[_id]!),
      throwsA(isA<PlatformException>()),
    );
    await pumpEventQueue();

    expect(ble.scanStarts, scanStarts + 1);
    expect(manager.devices, isNot(contains(_id)));

    ble.advertise();
    await pumpEventQueue();
    expect(manager.devices, isNot(contains(_id)));

    await Future<void>.delayed(_cooldown);
    await pumpEventQueue();
    expect(ble.scanStarts, scanStarts + 2);
    expect(manager.devices[_id]?.connected, isFalse);
  });

  test('a system held device is seeded again after the cooldown', () async {
    ble.systemDevices = [BleDevice(deviceId: _id, name: 'Pedal')];
    await manager.startScanning();
    expect(manager.devices, contains(_id));

    ble.failConnect = true;
    await expectLater(
      manager.connect(manager.devices[_id]!),
      throwsA(isA<PlatformException>()),
    );
    await pumpEventQueue();
    expect(manager.devices, isNot(contains(_id)));

    await Future<void>.delayed(_cooldown);
    await pumpEventQueue();
    expect(manager.devices[_id]?.connected, isFalse);
  });

  test('a failed connect keeps an entry a newer scan added', () async {
    await manager.startScanning();
    ble.advertise();
    var device = manager.devices[_id]!;

    ble.connectGate = Completer();
    ble.failConnect = true;
    var connect = expectLater(
      manager.connect(device),
      throwsA(isA<PlatformException>()),
    );
    await pumpEventQueue();

    ble.updateAvailability(AvailabilityState.poweredOff);
    await pumpEventQueue();
    expect(manager.devices, isNot(contains(_id)));
    ble.updateAvailability(AvailabilityState.poweredOn);
    await pumpEventQueue();
    ble.advertise();
    await pumpEventQueue();
    var fresh = manager.devices[_id];
    expect(fresh, isNot(same(device)));

    ble.connectGate!.complete();
    await connect;

    expect(manager.devices[_id], same(fresh));
  });
}
