import 'dart:async';
import 'dart:typed_data';

import 'src/midi_command_platform_interface.dart';

export 'src/midi_command_platform_interface.dart' show MidiDevice, MidiPacket, MidiPort;

enum BluetoothState {
  poweredOn,
  poweredOff,
  resetting,
  unauthorized,
  unknown,
  unsupported,
  other,
}

class MidiCommand {
  factory MidiCommand() {
    if (_instance == null) {
      _instance = MidiCommand._();
    }
    return _instance!;
  }

  MidiCommand._();

  dispose() {
    _bluetoothStateStream.close();
    _onBluetoothStateChangedStreamSubscription?.cancel();
  }

  static MidiCommand? _instance;

  static MidiCommandPlatform? __platform;

  StreamController<Uint8List> _txStreamCtrl = StreamController.broadcast();

  final _bluetoothStateStream = StreamController<BluetoothState>.broadcast();

  var _bluetoothCentralIsStarted = false;

  BluetoothState _bluetoothState = BluetoothState.unknown;
  StreamSubscription? _onBluetoothStateChangedStreamSubscription;
  _listenToBluetoothState() async {
    _onBluetoothStateChangedStreamSubscription =
        _platform.onBluetoothStateChanged?.listen((s) {
      _bluetoothState = BluetoothState.values.byName(s);
      _bluetoothStateStream.add(_bluetoothState);
    });

    scheduleMicrotask(() async {
      if (_bluetoothState != BluetoothState.unknown) return;
      final state =
          BluetoothState.values.byName(await _platform.bluetoothState());
      // An event that arrived meanwhile is newer than this answer
      if (_bluetoothState != BluetoothState.unknown) return;
      _bluetoothState = state;
      _bluetoothStateStream.add(state);
    });
  }

  /// Get the platform specific implementation
  static MidiCommandPlatform get _platform {
    if (__platform != null) return __platform!;

    __platform = MidiCommandPlatform.instance;

    return __platform!;
  }

  /// Gets a list of available MIDI devices and returns it
  Future<List<MidiDevice>?> get devices async {
    return _platform.devices;
  }

  /// Stream firing events whenever the bluetooth state changes
  Stream<BluetoothState> get onBluetoothStateChanged =>
      _bluetoothStateStream.stream.distinct();

  /// Returns the state of the bluetooth central
  BluetoothState get bluetoothState => _bluetoothState;

  /// Starts the bluetooth central
  ///
  /// Calling it again retries initialization, e.g. after the bluetooth
  /// permission was granted in the system settings.
  Future<void> startBluetoothCentral() async {
    final firstStart = !_bluetoothCentralIsStarted;
    _bluetoothCentralIsStarted = true;
    try {
      await _platform.startBluetoothCentral();
    } catch (_) {
      if (firstStart) _bluetoothCentralIsStarted = false;
      rethrow;
    }
    if (firstStart) {
      await _listenToBluetoothState();
    }
  }

  /// Wait for the blueetooth state to be initialized
  ///
  /// Found devices will be included in the list returned by [devices]
  Future<void> waitUntilBluetoothIsInitialized() async {
    bool isInitialized() => _bluetoothState != BluetoothState.unknown;

    print(_bluetoothState);

    if (isInitialized()) {
      return;
    }

    await for (final _ in onBluetoothStateChanged) {
      if (isInitialized()) {
        break;
      }
    }
    return;
  }

  /// Starts scanning for BLE MIDI devices
  ///
  /// Found devices will be included in the list returned by [devices]
  Future<void> startScanningForBluetoothDevices() async {
    return _platform.startScanningForBluetoothDevices();
  }

  /// Stop scanning for BLE MIDI devices
  void stopScanningForBluetoothDevices() {
    _platform.stopScanningForBluetoothDevices();
  }

  /// Connects to the device
  ///
  /// On Linux and Windows a BLE device that refuses the connection for lack of
  /// encryption is paired, and a failed pairing is not attempted again until
  /// the app restarts, so automatic reconnects do not prompt over and over.
  /// Pass [retryPairing] when the user started the connect to try once more.
  /// Android, iOS and macOS leave pairing to the OS and ignore the flag.
  Future<void> connectToDevice(MidiDevice device, {bool retryPairing = false}) async {
    return _platform.connectToDevice(device, retryPairing: retryPairing);
  }

  /// Disconnects from the device
  void disconnectDevice(MidiDevice device) {
    _platform.disconnectDevice(device);
  }

  /// Disconnects from all devices
  void teardown() {
    _platform.teardown();
  }

  /// Sends data to the currently connected device
  ///
  /// Data is an UInt8List of individual MIDI command bytes
  void sendData(Uint8List data, {String? deviceId, int? timestamp}) {
    _platform.sendData(data, deviceId: deviceId, timestamp: timestamp);
    _txStreamCtrl.add(data);
  }

  /// Stream firing events whenever a midi package is received
  ///
  /// The event contains the raw bytes contained in the MIDI package
  Stream<MidiPacket>? get onMidiDataReceived {
    return _platform.onMidiDataReceived;
  }

  /// Stream firing events whenever a change in the MIDI setup occurs
  ///
  /// For example, when a new BLE devices is discovered
  Stream<String>? get onMidiSetupChanged {
    return _platform.onMidiSetupChanged;
  }

  /// Stream firing whenever a connected device disconnects.
  ///
  /// Fires for both explicit disconnects and unexpected drops (for example
  /// when a wired device is unplugged or a BLE device goes out of range).
  /// The event contains the [MidiDevice] that disconnected.
  Stream<MidiDevice>? get onMidiDeviceDisconnected {
    return _platform.onMidiDeviceDisconnected;
  }

  /// Stream firing whenever a connected BLE device reports its battery level.
  ///
  /// Fires once after connecting and then on every change, for devices that
  /// provide a battery level. The event contains the [MidiDevice] with
  /// [MidiDevice.batteryLevel] set to the charge in percent (0-100). The last
  /// known level is also available on the devices returned by [devices].
  Stream<MidiDevice>? get onBatteryLevelChanged {
    return _platform.onBatteryLevelChanged;
  }

  /// Stream firing events whenever a midi package is sent
  ///
  /// The event contains the raw bytes contained in the MIDI package
  Stream<Uint8List> get onMidiDataSent {
    return _txStreamCtrl.stream;
  }

  /// Creates a virtual MIDI source
  ///
  /// The virtual MIDI source appears as a virtual port in other apps.
  /// Other apps can receive MIDI from this source.
  /// Currently only supported on iOS.
  void addVirtualDevice({String? name}) {
    _platform.addVirtualDevice(name: name);
  }

  /// Removes a previously created virtual MIDI source.
  /// Currently only supported on iOS.
  void removeVirtualDevice({String? name}) {
    _platform.removeVirtualDevice(name: name);
  }

  /// Returns the current state of the network session
  ///
  /// This is functional on iOS only, will return null on other platforms
  Future<bool?> get isNetworkSessionEnabled {
    return _platform.isNetworkSessionEnabled;
  }

  /// Sets the enabled state of the network session
  ///
  /// This is functional on iOS only
  void setNetworkSessionEnabled(bool enabled) {
    _platform.setNetworkSessionEnabled(enabled);
  }
}
