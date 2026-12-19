import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import 'midi_command_platform_interface.dart';
import 'midi_stream_parser.dart';

enum DeviceState { None, Interrogating, Available, Irrelevant }

enum ConnectionState { Disconnected, Connecting, Connected }

const MIDI_SERVICE_ID = "03B80E5A-EDE8-4B33-A751-6CE34EC4C700";
const MIDI_CHARACTERISTIC_ID = "7772E5DB-3868-4112-A1A9-F2669D106BF3";
const BATTERY_SERVICE_ID = "0000180f-0000-1000-8000-00805f9b34fb";
const BATTERY_LEVEL_CHARACTERISTIC_ID = "00002a19-0000-1000-8000-00805f9b34fb";

// BLE MIDI parsing
enum BLE_HANDLER_STATE { HEADER, TIMESTAMP, STATUS, STATUS_RUNNING, PARAMS, SYSTEM_RT, SYSEX, SYSEX_END, SYSEX_INT }

class BLEMidiDevice extends MidiDevice {
  String deviceId;
  String name;
  DeviceState devState = DeviceState.None;

  StreamController<MidiPacket> _rxStreamCtrl;

  /// Max bytes per BLE write. Defaults to the BLE-MIDI minimum (ATT_MTU 23 - 3
  /// bytes of ATT overhead) and is raised once the larger MTU is negotiated.
  int _maxWriteSize = 20;

  /// When the current connect attempt was started. The reconcile pass measures
  /// its grace periods from here.
  DateTime connectRequestTime = DateTime.now();

  bool get hasMidiCharacteristic => _midiCharacteristic != null;

  set pairingState(bool value) {
    if (value == true && _midiCharacteristic != null) {
      _startNotify();
    }
  }

  BleService? _midiService;
  BleCharacteristic? _midiCharacteristic;
  bool _hasBatteryLevel = false;

  int _discoveryGeneration = 0;

  BLEMidiDevice(this.deviceId, this.name, this._rxStreamCtrl) : super(deviceId, name, 'BLE', false) {}

  /// Stops a [discoverMidiService] still in flight at its next step, so a
  /// connect attempt that was given up on is not completed in the background.
  void cancelDiscovery() => _discoveryGeneration++;

  void _ensureDiscoveryCurrent(int generation) {
    if (generation != _discoveryGeneration) {
      throw StateError('Service discovery of $deviceId was cancelled');
    }
  }

  /// Negotiates a usable MTU, looks for the BLE MIDI characteristic and
  /// subscribes to it. Returns false when the peripheral carries no BLE MIDI
  /// characteristic, ie. the link is up but unusable for MIDI.
  Future<bool> discoverMidiService({required Duration timeout}) async {
    var generation = ++_discoveryGeneration;
    devState = DeviceState.Interrogating;

    var services = await UniversalBle.discoverServices(deviceId, timeout: timeout);
    _ensureDiscoveryCurrent(generation);

    // After the discovery, as on Apple and Linux requestMtu would otherwise run
    // a discovery of its own, which is not bounded by timeout.
    int? mtu;
    try {
      mtu = await UniversalBle.requestMtu(deviceId, 247);
    } catch (e) {
      // Some platforms/peripherals don't support MTU negotiation; the 20-byte
      // default keeps working.
      print('requestMtu failed: $e');
    }
    _ensureDiscoveryCurrent(generation);
    if (mtu != null && mtu > 3) _maxWriteSize = mtu - 3;

    _midiService = services.where((service) => service.uuid.toUpperCase() == MIDI_SERVICE_ID).firstOrNull;
    _midiCharacteristic = _midiService?.characteristics.where((characteristic) => characteristic.uuid.toUpperCase() == MIDI_CHARACTERISTIC_ID).firstOrNull;
    if (_midiCharacteristic == null) {
      devState = DeviceState.Irrelevant;
      return false;
    }
    devState = DeviceState.Available;
    _hasBatteryLevel = services.any((service) =>
        service.uuid.toLowerCase() == BATTERY_SERVICE_ID &&
        service.characteristics.any((characteristic) => characteristic.uuid.toLowerCase() == BATTERY_LEVEL_CHARACTERISTIC_ID));

    // Pair only when the peripheral asks for it. Not every BLE-MIDI peripheral
    // requires encryption, and bonding one that does not only leaves keys
    // behind that can go stale on one side. BlueZ raises the link security and
    // retries when a peripheral refuses for lack of encryption, which pairs.
    // Windows does not, so a refused subscription starts the pairing there,
    // see _startNotify.
    await _startNotify();
    return true;
  }

  /// Reads the battery level and subscribes to its changes. Returns whether a
  /// level was read. Best effort, many peripherals do not report one.
  Future<bool> startBatteryUpdates() async {
    if (!_hasBatteryLevel) return false;
    var changed = false;
    try {
      changed = handleBatteryData(await UniversalBle.read(deviceId, BATTERY_SERVICE_ID, BATTERY_LEVEL_CHARACTERISTIC_ID));
    } catch (e) {
      print('battery read failed: $e');
    }
    try {
      await UniversalBle.subscribeNotifications(deviceId, BATTERY_SERVICE_ID, BATTERY_LEVEL_CHARACTERISTIC_ID);
    } catch (e) {
      print('battery subscribe failed: $e');
    }
    return changed;
  }

  /// Returns whether the level changed.
  bool handleBatteryData(Uint8List data) {
    if (!_hasBatteryLevel || data.isEmpty) return false;
    return setBatteryLevel(data[0]);
  }

  /// Returns whether the level changed.
  bool setBatteryLevel(int percent) {
    var level = min(percent, 100);
    if (level == batteryLevel) return false;
    batteryLevel = level;
    return true;
  }

  /// Unsubscribes from the MIDI characteristic. Best effort: the link may
  /// already be gone (cancelled connect, half-open link, unexpected drop), in
  /// which case there is nothing left to unsubscribe from.
  Future<void> unsubscribe() async {
    var service = _midiService;
    var characteristic = _midiCharacteristic;
    if (service == null || characteristic == null) return;
    try {
      await UniversalBle.unsubscribe(deviceId, service.uuid, characteristic.uuid);
    } catch (e) {
      print('unsubscribe failed: $e');
    }
  }

  /// Drops the per-session state so a later reconnect rediscovers everything
  /// and no half-parsed message survives into the new session.
  void handleDisconnected() {
    connected = false;
    devState = DeviceState.None;
    _midiService = null;
    _midiCharacteristic = null;
    _hasBatteryLevel = false;
    batteryLevel = null;
    _maxWriteSize = 20;
    bleHandlerState = BLE_HANDLER_STATE.HEADER;
    sysExBuffer.clear();
    bleMidiBuffer.clear();
    bleSysExHasFinished = true;
  }

  static const _securityRefusals = {
    UniversalBleErrorCode.insufficientAuthentication,
    UniversalBleErrorCode.insufficientEncryption,
    UniversalBleErrorCode.insufficientKeySize,
  };

  // Windows may report a CCCD write the peripheral refused for lack of
  // encryption as AccessDenied. That status also covers services Windows will
  // not open at all. Pairing does not help there, but it is attempted only
  // once, see _pairingAttempts. universal_ble 3.5.1 maps the status
  // to the generic failed code and keeps its name only as the message.
  static bool _isSecurityRefusal(UniversalBleException e) =>
      _securityRefusals.contains(e.code) ||
      (defaultTargetPlatform == TargetPlatform.windows &&
          e.code == UniversalBleErrorCode.failed &&
          e.message == 'AccessDenied');

  // Not retried until the app restarts. A failed pairing may drop the link,
  // and every reconnect would then prompt again. Any failure counts, as such a
  // drop can surface as a disconnect instead of a pairing error. Marked before
  // the attempt, so a reconnect while the prompt is open does not prompt again.
  static final _pairingAttempts = <String>{};

  /// Lets the next refused subscription of [deviceId] start a pairing again.
  static void allowPairingAgain(String deviceId) => _pairingAttempts.remove(deviceId);

  // Not awaited by the caller: pairing may block on an agent interaction that
  // never comes, which must not hold up the connect result.
  _pairAfterRefusal() async {
    if (_pairingAttempts.contains(deviceId)) return;
    try {
      var isPaired = await UniversalBle.isPaired(deviceId) ?? false;
      if (isPaired) return;
    } catch (e) {
      print('isPaired failed: $e');
      return;
    }
    if (!_pairingAttempts.add(deviceId)) return;
    try {
      await UniversalBle.pair(deviceId);
    } on TimeoutException catch (e) {
      // The user may just not have answered the prompt in time.
      print('pair timed out: $e');
      _pairingAttempts.remove(deviceId);
      return;
    } catch (e) {
      print('pair failed: $e');
      return;
    }
    // The refused subscription is not retried by the stack. The pairing state
    // callback may subscribe too, subscribing twice is a no-op.
    if (_midiCharacteristic != null) await _startNotify();
  }

  send(Uint8List bytes) async {
    if (_midiService == null) return;
    if (_midiCharacteristic == null) return;

    var packetSize = _maxWriteSize;

    List<int> dataBytes = List.from(bytes);

    if (bytes.first == 0xF0 && bytes.last == 0xF7) {
      //  this is a sysex message, handle carefully
      if (bytes.length > packetSize - 3) {
        // Split into multiple messages of 20 bytes total

        // First packet
        List<int> packet = dataBytes.take(packetSize - 2).toList();

        // Insert header(and empty timstamp high) and timestamp low in front Sysex Start
        packet.insert(0, 0x80);
        packet.insert(0, 0x80);

        _sendBytes(packet);

        dataBytes = dataBytes.skip(packetSize - 2).toList();

        // More packets
        while (dataBytes.length > 0) {
          int pickCount = min(dataBytes.length, packetSize - 1);
          packet = dataBytes.getRange(0, pickCount).toList(); // Pick bytes for packet
          // Insert header
          packet.insert(0, 0x80);

          if (packet.length < packetSize) {
            // Last packet
            // Timestamp before Sysex End byte
            packet.insert(packet.length - 1, 0x80);
          }

          // Wait for buffer to clear
          _sendBytes(packet);

          if (dataBytes.length > packetSize - 2) {
            dataBytes = dataBytes.skip(pickCount).toList(); // Advance buffer
          } else {
            return;
          }
        }
      } else {
        // Insert timestamp low in front of Sysex End-byte
        dataBytes.insert(bytes.length - 1, 0x80);

        // Insert header(and empty timstamp high) and timestamp low in front of BLE Midi message
        dataBytes.insert(0, 0x80);
        dataBytes.insert(0, 0x80);

        _sendBytes(dataBytes);
      }
      return;
    }

    // In bluetooth MIDI we need to send each midi command separately
    List<int> currentBuffer = [];
    for (int i = 0; i < dataBytes.length; i++) {
      int byte = dataBytes[i];

      // Insert header(and empty timestamp high) and timestamp
      // low in front of BLE Midi message
      if ((byte & 0x80) != 0) {
        currentBuffer.insert(0, 0x80);
        currentBuffer.insert(0, 0x80);
      }
      currentBuffer.add(byte);

      // Send each MIDI command separately
      bool endReached = i == (dataBytes.length - 1);
      bool isCompleteCommand = endReached || (dataBytes[i + 1] & 0x80) != 0;

      if (isCompleteCommand) {
        _sendBytes(currentBuffer);
        currentBuffer = [];
      }
    }
  }

  _sendBytes(List<int> bytes) async {
    try {
      await UniversalBle.write(
        deviceId,
        _midiService!.uuid,
        _midiCharacteristic!.uuid,
        Uint8List.fromList(bytes),
        withoutResponse: true,
      );
    } catch (e) {
      print('WriteError  $e');
    }
  }

  handleData(Uint8List data) {
    _parseBLEPacket(data);
  }

  _startNotify() async {
    try {
      await UniversalBle.subscribeNotifications(deviceId, _midiService!.uuid, _midiCharacteristic!.uuid);
    } catch (e) {
      print('subscribeNotifications failed: $e');
      if (e is UniversalBleException && _isSecurityRefusal(e)) {
        unawaited(_pairAfterRefusal());
      }
    }
  }

  _createMessageEvent(List<int> bytes, int timestamp) {
    _rxStreamCtrl.add(MidiPacket(Uint8List.fromList(bytes), timestamp, this));
  }

  var bleHandlerState = BLE_HANDLER_STATE.HEADER;
  List<int> sysExBuffer = [];
  int timestamp = 0;
  List<int> bleMidiBuffer = [];
  int bleMidiPacketLength = 0;
  bool bleSysExHasFinished = true;

  _parseBLEPacket(Uint8List packet) {
    if (packet.length > 1) {
      // parse BLE message
      bleHandlerState = BLE_HANDLER_STATE.HEADER;

      var header = packet[0];
      int statusByte = 0;

      for (int i = 1; i < packet.length; i++) {
        int midiByte = packet[i];

        if ((((midiByte & 0x80) == 0x80) && (bleHandlerState != BLE_HANDLER_STATE.TIMESTAMP)) && (bleHandlerState != BLE_HANDLER_STATE.SYSEX_INT)) {
          if (!bleSysExHasFinished) {
            bleHandlerState = BLE_HANDLER_STATE.SYSEX_INT;
          } else {
            bleHandlerState = BLE_HANDLER_STATE.TIMESTAMP;
          }
        } else {
          // State handling
          switch (bleHandlerState) {
            case BLE_HANDLER_STATE.HEADER:
              if (!bleSysExHasFinished) {
                if ((midiByte & 0x80) == 0x80) {
                  // System messages can interrupt ongoing sysex
                  bleHandlerState = BLE_HANDLER_STATE.SYSEX_INT;
                } else {
                  // Sysex continue
                  bleHandlerState = BLE_HANDLER_STATE.SYSEX;
                }
              }
              break;

            case BLE_HANDLER_STATE.TIMESTAMP:
              if ((midiByte & 0xFF) == 0xF0) {
                // Sysex start
                bleSysExHasFinished = false;
                sysExBuffer.clear();
                bleHandlerState = BLE_HANDLER_STATE.SYSEX;
              } else if ((midiByte & 0x80) == 0x80) {
                // Status/System start
                bleHandlerState = BLE_HANDLER_STATE.STATUS;
              } else {
                bleHandlerState = BLE_HANDLER_STATE.STATUS_RUNNING;
              }
              break;

            case BLE_HANDLER_STATE.STATUS:
              bleHandlerState = BLE_HANDLER_STATE.PARAMS;
              break;

            case BLE_HANDLER_STATE.STATUS_RUNNING:
              bleHandlerState = BLE_HANDLER_STATE.PARAMS;
              break;

            case BLE_HANDLER_STATE.PARAMS: // After params can come TSlow or more params
              break;

            case BLE_HANDLER_STATE.SYSEX:
              break;

            case BLE_HANDLER_STATE.SYSEX_INT:
              if ((midiByte & 0xFF) == 0xF7) {
                // Sysex end
                bleSysExHasFinished = true;
                bleHandlerState = BLE_HANDLER_STATE.SYSEX_END;
              } else {
                bleHandlerState = BLE_HANDLER_STATE.SYSTEM_RT;
              }
              break;

            case BLE_HANDLER_STATE.SYSTEM_RT:
              if (!bleSysExHasFinished) {
                // Continue incomplete Sysex
                bleHandlerState = BLE_HANDLER_STATE.SYSEX;
              }
              break;

            default:
              print("Unhandled state $bleHandlerState");
              break;
          }
        }

        // Data handling
        switch (bleHandlerState) {
          case BLE_HANDLER_STATE.TIMESTAMP:
            int tsHigh = header & 0x3f;
            int tsLow = midiByte & 0x7f;
            timestamp = tsHigh << 7 | tsLow;
            break;

          case BLE_HANDLER_STATE.STATUS:
            bleMidiPacketLength = midiMessageLength(midiByte);
            bleMidiBuffer.clear();
            bleMidiBuffer.add(midiByte);

            if (bleMidiPacketLength == 1) {
              _createMessageEvent(bleMidiBuffer, timestamp);
            } else {
              statusByte = midiByte;
            }
            break;

          case BLE_HANDLER_STATE.STATUS_RUNNING:
            // Only apply running status when a valid status byte was previously
            // established. Without it (e.g. the stream started mid-message) the
            // stray data byte would build a bogus message on a zero status byte,
            // so drop it instead.
            if ((statusByte & 0x80) == 0x80) {
              bleMidiPacketLength = midiMessageLength(statusByte);
              bleMidiBuffer.clear();
              bleMidiBuffer.add(statusByte);
              bleMidiBuffer.add(midiByte);

              if (bleMidiPacketLength == 2) {
                _createMessageEvent(bleMidiBuffer, timestamp);
              }
            }
            break;

          case BLE_HANDLER_STATE.PARAMS:
            bleMidiBuffer.add(midiByte);

            if (bleMidiPacketLength == bleMidiBuffer.length) {
              _createMessageEvent(bleMidiBuffer, timestamp);
              bleMidiBuffer.removeRange(1, bleMidiBuffer.length); // Remove all but status, which might be used for running msgs
            }
            break;

          case BLE_HANDLER_STATE.SYSTEM_RT:
            _createMessageEvent([midiByte], timestamp);
            break;

          case BLE_HANDLER_STATE.SYSEX:
            sysExBuffer.add(midiByte);
            break;

          case BLE_HANDLER_STATE.SYSEX_INT:
            break;

          case BLE_HANDLER_STATE.SYSEX_END:
            sysExBuffer.add(midiByte);
            _createMessageEvent(sysExBuffer, timestamp);
            break;

          default:
            print("Unhandled state (data) $bleHandlerState)");
            break;
        }
      }
    }
  }
}
