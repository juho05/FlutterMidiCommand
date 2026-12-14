
#if os(macOS)
import FlutterMacOS
import AppKit
#else
import Flutter
import UIKit
#endif

import CoreMIDI
import os.log
import CoreBluetooth
import Foundation
import CoreVideo

///
/// Credit to
/// http://mattg411.com/coremidi-swift-programming/
/// https://github.com/genedelisa/Swift3MIDI
/// http://www.gneuron.com/?p=96
/// https://learn.sparkfun.com/tutorials/midi-ble-tutorial/all

func isVirtualEndpoint(endpoint: MIDIEndpointRef) -> Bool {
    var entity : MIDIEntityRef = 0
    MIDIEndpointGetEntity(endpoint, &entity)
    let result = entity == 0;
    return result;
}

func displayName(endpoint: MIDIEndpointRef) -> String {
    return SwiftFlutterMidiCommandPlugin.getMIDIProperty(kMIDIPropertyDisplayName, fromObject: endpoint);
}

func appName() -> String {
    return Bundle.main.infoDictionary?[kCFBundleNameKey as String] as? String ?? "Flutter MIDI Command";
}

func stringToId(str: String) -> UInt32 {
    return UInt32(str.hash & 0xFFFF)
}

public class SwiftFlutterMidiCommandPlugin: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, FlutterPlugin {
    
    // MIDI
    var midiClient = MIDIClientRef()
    var connectedDevices = Dictionary<String, ConnectedDevice>()
    
    // Flutter
    var midiRXChannel:FlutterEventChannel?
    var rxStreamHandler = StreamHandler()
    
    var midiSetupChannel:FlutterEventChannel?
    var setupStreamHandler = StreamHandler()
    
    var bluetoothStateChannel: FlutterEventChannel?
    var bluetoothStateHandler = StreamHandler()

    var disconnectChannel: FlutterEventChannel?
    var disconnectStreamHandler = StreamHandler()

    var batteryChannel: FlutterEventChannel?
    var batteryStreamHandler = StreamHandler()

    
#if os(iOS)
    // Network Session
    var session:MIDINetworkSession?
#endif
    
    // BLE
    var manager:CBCentralManager!
    var discoveredDevices:Set<CBPeripheral> = []


    var ongoingConnections = Dictionary<String, FlutterResult>()

    // BLE MIDI service UUID.
    let midiServiceCBUUID = CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")

    // True while the Dart side believes a scan it started is active. Used to
    // resume scanning after a connect attempt (which stops the scan) resolves.
    var scanRequested = false

    // Low-frequency reconcile while scanning, plus debounce for burst triggers.
    var reconcileTimer: Timer?
    var lastReconcile: Date?

    // Owns the ".connecting" state: reap a connect that never completes.
    let connectTimeout: TimeInterval = 15.0
    // Half-open window: connected link but MIDI characteristic never discovered.
    let characteristicGrace: TimeInterval = 10.0
    // Insert-to-".connecting" window before a disconnected peripheral is reaped.
    let connectGrace: TimeInterval = 1.0
    let reconcileTimerInterval: TimeInterval = 5.0
    let reconcileDebounceInterval: TimeInterval = 1.0


    let midiLog = OSLog(subsystem: "com.invisiblewrench.FlutterMidiCommand", category: "MIDI")
    
    public static func register(with registrar: FlutterPluginRegistrar) {
#if os(macOS)
        let channel = FlutterMethodChannel(name: "plugins.invisiblewrench.com/flutter_midi_command", binaryMessenger: registrar.messenger)
#else
        let channel = FlutterMethodChannel(name: "plugins.invisiblewrench.com/flutter_midi_command", binaryMessenger: registrar.messenger())
#endif
        let instance = SwiftFlutterMidiCommandPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        
        instance.setup(registrar)
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        stopReconcileTimer()
        MIDIClientDispose(midiClient)
    }
    
    func setup(_ registrar: FlutterPluginRegistrar) {
        // Stream setup
#if os(macOS)
        midiRXChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/rx_channel", binaryMessenger: registrar.messenger)
#else
        midiRXChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/rx_channel", binaryMessenger: registrar.messenger())
#endif
        midiRXChannel?.setStreamHandler(rxStreamHandler)
        
        
#if os(macOS)
        midiSetupChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/setup_channel", binaryMessenger: registrar.messenger)
        bluetoothStateChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/bluetooth_central_state", binaryMessenger: registrar.messenger)
#else
        midiSetupChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/setup_channel", binaryMessenger: registrar.messenger())
        bluetoothStateChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/bluetooth_central_state", binaryMessenger: registrar.messenger())
#endif
        midiSetupChannel?.setStreamHandler(setupStreamHandler)
        bluetoothStateChannel?.setStreamHandler(bluetoothStateHandler)

#if os(macOS)
        disconnectChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/disconnect_channel", binaryMessenger: registrar.messenger)
#else
        disconnectChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/disconnect_channel", binaryMessenger: registrar.messenger())
#endif
        disconnectChannel?.setStreamHandler(disconnectStreamHandler)

#if os(macOS)
        batteryChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/battery_channel", binaryMessenger: registrar.messenger)
#else
        batteryChannel = FlutterEventChannel(name: "plugins.invisiblewrench.com/flutter_midi_command/battery_channel", binaryMessenger: registrar.messenger())
#endif
        batteryChannel?.setStreamHandler(batteryStreamHandler)

        
        // MIDI client with notification handler
        MIDIClientCreateWithBlock("plugins.invisiblewrench.com.FlutterMidiCommand" as CFString, &midiClient) { (notification) in
            self.handleMIDINotification(notification)
        }

        // Reconcile connected devices whenever the app becomes active again.
        // While suspended, CoreMIDI's setup-changed notification and
        // CoreBluetooth's didDisconnectPeripheral callback may not be delivered,
        // leaving a stale "connected" device behind. Diffing on activation
        // guarantees a disconnect event is emitted for anything that vanished
        // while we were backgrounded.
#if os(iOS)
        // Modern UIScene lifecycle (Flutter 3.44+ scene-based embedding):
        // UIApplication.didBecomeActiveNotification is not the right signal once
        // scenes are adopted, so observe the per-scene activation notification.
        NotificationCenter.default.addObserver(self, selector: #selector(reconcileConnectedDevices), name: UIScene.didActivateNotification, object: nil)
#elseif os(macOS)
        NotificationCenter.default.addObserver(self, selector: #selector(reconcileConnectedDevices), name: NSApplication.didBecomeActiveNotification, object: nil)
#endif

#if os(iOS)
        session = MIDINetworkSession.default()
        session?.connectionPolicy = MIDINetworkConnectionPolicy.anyone
#endif
    }
    
    func updateSetupState(data: Any) {
        DispatchQueue.main.async {
            self.setupStreamHandler.send(data:data)
        }
    }
    
    func updateBluetoothState(data: Any) {
        DispatchQueue.main.async {
            self.bluetoothStateHandler.send(data:data)
        }
    }

    func sendDisconnect(info: [String: String?]) {
        // Omit nil values rather than bridging optionals through the Flutter codec;
        // the Dart side falls back to the id when the name is missing.
        var data: [String: Any] = [:]
        for (key, value) in info {
            if let value = value {
                data[key] = value
            }
        }
        DispatchQueue.main.async {
            self.disconnectStreamHandler.send(data: data)
        }
    }
    
    
    func sendBatteryLevel(_ device: ConnectedBLEDevice) {
        guard let level = device.batteryLevel else { return }
        let data: [String: Any] = [
            "id": device.id,
            "name": device.peripheral.name ?? device.id,
            "type": "BLE",
            "batteryLevel": level
        ]
        DispatchQueue.main.async {
            self.batteryStreamHandler.send(data: data)
        }
    }

    func extractName(arguments: Any?) -> String?{
        var name: String? = nil
        if let packet = arguments as? Dictionary<String, Any> {
            name = packet["name"] as? String
        }
        return name
    }
    
    
    // Create an own virtual device appearing in other apps.
    // Other apps can use that device to send and receive MIDI to and from this app.
    var ownVirtualDevices = Set<ConnectedOwnVirtualDevice>()
    
    func findOrCreateOwnVirtualDevice(name: String) -> ConnectedOwnVirtualDevice{
        let existingDevice = ownVirtualDevices.first(where: { device in
            device.name == name
        })
        
        let result = existingDevice ?? ConnectedOwnVirtualDevice(name: name, streamHandler: rxStreamHandler, client: midiClient);
        if(existingDevice == nil){
            ownVirtualDevices.insert(result)
        }
        
        return result
    }
    
    func removeOwnVirtualDevice(name: String){
        let existingDevice = ownVirtualDevices.first(where: { device in
            device.name == name
        })
        
        if let existingDevice = existingDevice {
            existingDevice.close()
            ownVirtualDevices.remove(existingDevice)
        }
    }
    
    // Check if an endpoint is an own virtual destination or source
    func isOwnVirtualEndpoint(endpoint: MIDIEndpointRef) -> Bool{
        return ownVirtualDevices.contains { device in
            device.virtualSourceEndpoint == endpoint || device.virtualDestinationEndpoint == endpoint
        }
    }
    
    
    // BLE
    public func startBluetoothCentralWhenNeeded(){
        if(manager == nil){
            // Deliver all CoreBluetooth events on the main queue (passing nil uses
            // the main queue). This serializes every access to the shared
            // connectedDevices / discoveredDevices state with the rest of the
            // plugin (method-channel handlers, CoreMIDI-driven reconciliation),
            // which also runs on main, so there is no cross-thread data race and
            // the disconnect bookkeeping stays idempotent. It additionally ensures
            // FlutterResult/FlutterEventSink callbacks fire on the platform thread.
            manager = CBCentralManager.init(delegate: self, queue: nil)

            updateBluetoothState(data: getBluetoothCentralStateAsString())
        }
    }
    
    public func getBluetoothCentralStateAsString() -> String {
        startBluetoothCentralWhenNeeded();
        switch(manager.state){
        case CBManagerState.poweredOn:
            return "poweredOn"
        case CBManagerState.poweredOff:
            return "poweredOff"
        case CBManagerState.resetting:
            return "resetting"
        case CBManagerState.unauthorized:
            return "unauthorized"
        case CBManagerState.unknown:
            return "unknown"
        case CBManagerState.unsupported:
            return "unsupported"
        @unknown default:
            return "other"
        }
    }
    
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        //        print("call method \(call.method)")
        switch call.method {
        case "startBluetoothCentral":
            startBluetoothCentralWhenNeeded();
            result(nil);
            break;
        case "bluetoothState":
            result(getBluetoothCentralStateAsString());
            break;
        case "scanForDevices":
            startBluetoothCentralWhenNeeded();
            print("\(manager.state.rawValue)")
            if manager.state == CBManagerState.poweredOn {
                print("Start discovery")
                manager.stopScan()
                // Surface peripherals already connected at the system level (e.g.
                // paired via another app, or held by the system after our app
                // restarted); manager.connect on these completes immediately.
                let alreadyConnected = manager.retrieveConnectedPeripherals(withServices: [midiServiceCBUUID])
                for periph in alreadyConnected {
                    if !discoveredDevices.contains(periph) {
                        discoveredDevices.insert(periph)
                        updateSetupState(data: "deviceAppeared")
                    }
                }
                scanRequested = true
                startReconcileTimer()
                manager.scanForPeripherals(withServices: [midiServiceCBUUID], options: nil)
                result(nil)
            } else {
                print("BT not ready")
                result(FlutterError(code: "MESSAGEERROR", message: "bluetoothNotAvailable", details: call.arguments))
            }
            break
        case "stopScanForDevices":
            startBluetoothCentralWhenNeeded();
            scanRequested = false
            stopReconcileTimer()
            manager.stopScan()
            // Prune discovered-but-not-connected peripherals so a later
            // getDevices() call no longer lists BLE devices that went out of
            // range while scanning (CoreBluetooth provides no "scan result
            // removed" event, so this is the point at which we know the
            // discovered set is stale). Connected peripherals are kept so the
            // active session survives. Mirrors the Android backend, which
            // prunes the discovered set on scan stop (it can clear the whole
            // set because it tracks connected devices separately; here
            // connected peripherals share this set).
            discoveredDevices = discoveredDevices.filter { connectedDevices.keys.contains($0.identifier.uuidString) }
            break
        case "getDevices":
            // Reconcile BLE synchronously here (the handler already runs on main)
            // so a stale connected/discovered pair is cleaned for this same call.
            // Native devices are enumerated live below and cannot go stale here,
            // so they keep their event-driven/async removal path.
            handleBLEDeviceRemovalSync()
            let devices = getDevices()
            print("--- devices ---\n\(devices)")
            result(devices)
            break
        case "connectToDevice":
            if let args = call.arguments as? Dictionary<String, Any> {
                if let deviceInfo = args["device"] as? Dictionary<String, Any> {
                    if let deviceId = deviceInfo["id"] as? String {
                        if connectedDevices[deviceId] != nil {
                            result(FlutterError.init(code: "MESSAGEERROR", message: "Device already connected", details: call.arguments))
                        } else if let type = deviceInfo["type"] as? String {
                            ongoingConnections[deviceId] = result
                            connectToDevice(deviceId: deviceId, type: type, ports: nil)
                        } else {
                            result(FlutterError.init(code: "MESSAGEERROR", message: "No device type", details: deviceInfo))
                        }
                    } else {
                        result(FlutterError.init(code: "MESSAGEERROR", message: "No device Id", details: deviceInfo))
                    }
                } else {
                    result(FlutterError.init(code: "MESSAGEERROR", message: "Could not parse deviceInfo", details: call.arguments))
                }
            } else {
                result(FlutterError.init(code: "MESSAGEERROR", message: "Could not parse args", details: call.arguments))
            }
            break
        case "disconnectDevice":
            if let deviceInfo = call.arguments as? Dictionary<String, Any> {
                if let deviceId = deviceInfo["id"] as? String {
                    disconnectDevice(deviceId: deviceId)
                    result(nil)
                } else {
                    result(FlutterError.init(code: "MESSAGEERROR", message: "No device Id", details: call.arguments))
                }
            } else {
                result(FlutterError.init(code: "MESSAGEERROR", message: "Could not parse device id", details: call.arguments))
            }
            break
            
        case "sendData":
            if let packet = call.arguments as? Dictionary<String, Any>,
               let data = packet["data"] as? FlutterStandardTypedData {
                sendData(data, deviceId: packet["deviceId"] as? String, timestamp: packet["timestamp"] as? UInt64)
                result(nil)
            } else {
                result(FlutterError.init(code: "MESSAGEERROR", message: "Could not form midi packet", details: call.arguments))
            }
            break
        case "teardown":
            teardown()
            result(nil)
            break
            
        case "addVirtualDevice":
            let name = extractName(arguments: call.arguments) ?? appName()
            let ownVirtualDevice = findOrCreateOwnVirtualDevice(name: name)
            let error = ownVirtualDevice.errors.count > 0 ? ownVirtualDevice.errors.joined(separator: "\n") : nil;
            if(error != nil){
                removeOwnVirtualDevice(name: name)
            }
            
            result(error == nil ? error : FlutterError.init(code: "AUDIOERROR", message: error, details: call.arguments))
            break;
            
        case "removeVirtualDevice":
            let name = extractName(arguments: call.arguments) ?? appName()
            removeOwnVirtualDevice(name: name)
            result(nil)
            break;
            
        case "enableNetworkSession":
            if let enabled = call.arguments as? Bool {
#if os(iOS)
                session?.isEnabled = enabled
#endif
            }
            result(nil)
            break;
        case "isNetworkSessionEnabled":
#if os(iOS)
            result(session?.isEnabled ?? false)
#else
            result(nil)
#endif
            break;
        default:
            result(FlutterMethodNotImplemented)
        }
    }
    
    func teardown() {
        // Snapshot: disconnectDevice mutates connectedDevices while we iterate.
        for device in Array(connectedDevices.values) {
            disconnectDevice(deviceId: device.id)
        }
        scanRequested = false
        stopReconcileTimer()
    }
    
    
    func connectToDevice(deviceId:String, type:String, ports:[Port]?) {
        print("connect \(deviceId) \(type)")
        
        if type == "BLE" {
            if let periph = discoveredDevices.filter({ (p) -> Bool in p.identifier.uuidString == deviceId }).first {
                let device = ConnectedBLEDevice(id: deviceId, type: type, streamHandler: rxStreamHandler, result:ongoingConnections[deviceId], peripheral: periph, ports:ports)
                device.onBatteryLevel = { [weak self] dev in
                    self?.sendBatteryLevel(dev)
                }
                connectedDevices[deviceId] = device
                manager.stopScan()
                manager.connect(periph, options: nil)
                startConnectTimeout(for: device)
            } else {
                print("error connecting to device \(deviceId) [\(type)]")
                if let result = ongoingConnections[deviceId] {
                    result(FlutterError(code: "MESSAGEERROR", message: "Device not found", details: deviceId))
                }
                ongoingConnections.removeValue(forKey: deviceId)
            }
        } else if type == "own-virtual" {
            let device = ownVirtualDevices.first { device in
                String(device.id) == deviceId
            }
            
            if let device = device {
                connectedDevices[device.id] = device
                (device as ConnectedOwnVirtualDevice).isConnected = true
                updateSetupState(data: "deviceConnected")
                if let result = ongoingConnections[deviceId] {
                    result(nil)
                }
            }
        } else // if type == "native" || if type == "virtual"
        {
            let device = (type == "native" || type == "network") ? ConnectedNativeDevice(id: deviceId, type: type, streamHandler: rxStreamHandler, client: midiClient, ports:ports)
            : ConnectedVirtualDevice(id: deviceId, type: type, streamHandler: rxStreamHandler, client: midiClient, ports:ports)
            print("connected to \(device) \(deviceId)")
            connectedDevices[deviceId] = device
            updateSetupState(data: "deviceConnected")
            if let result = ongoingConnections[deviceId] {
                result(nil)
            }
        }
    }
    
    func disconnectDevice(deviceId:String) {
        let device = connectedDevices[deviceId]
        print("disconnect \(String(describing: device)) for id \(deviceId)")
        if let device = device {
            if device.deviceType == "BLE", let ble = device as? ConnectedBLEDevice {
                removeBLEDevice(ble, error: FlutterError(code: "BLEERROR", message: "Disconnected by request", details: deviceId))
                return
            }
            let info = device.disconnectInfo()
            if device.deviceType == "own-virtual" {
                print("disconnected MIDI")
                (device as! ConnectedOwnVirtualDevice).isConnected = false
                updateSetupState(data: "deviceDisconnected")
            }
            else {
                print("disconnected MIDI")
                device.close()
                updateSetupState(data: "deviceDisconnected")
            }
            connectedDevices.removeValue(forKey: deviceId)
            sendDisconnect(info: info)
        }
    }

    /// Single removal path for BLE devices (pending-result discipline). Fails any
    /// pending connect result exactly once, cancels the connection, tears down the
    /// device object, removes the entry and emits disconnect events.
    func removeBLEDevice(_ device: ConnectedBLEDevice, error: FlutterError?) {
        let info = device.disconnectInfo()
        device.cancelConnectTimeout()
        if let result = device.connectResult {
            result(error ?? FlutterError(code: "BLEERROR", message: "Device disconnected", details: device.id))
            device.connectResult = nil
        }
        ongoingConnections.removeValue(forKey: device.id)
        // Skip when not powered on: CoreBluetooth has already invalidated every
        // peripheral, and cancelling then only logs an API-misuse warning.
        if manager != nil, manager.state == .poweredOn {
            manager.cancelPeripheralConnection(device.peripheral)
        }
        device.close()
        connectedDevices.removeValue(forKey: device.id)
        sendDisconnect(info: info)
        updateSetupState(data: "deviceDisconnected")
        refreshDiscoveredAfterBLEDisconnect(device.peripheral)
    }

    /// Called after a BLE peripheral is removed. Drops it from the discovered
    /// set and restarts the scan so we can tell "still present" from "gone".
    ///
    /// CoreBluetooth de-duplicates advertisements within a scan session (we scan
    /// with `options: nil`), so a peripheral that has already advertised will not
    /// deliver another `didDiscover` until the scan is restarted. If we merely
    /// removed it, a device that is actually still reachable would disappear and
    /// never come back. Restarting the scan resets de-dup: a peripheral that is
    /// still around re-advertises within ~1-2s and is re-added (firing
    /// `deviceAppeared`, which drives reconnect), while a powered-off device
    /// never re-advertises and stays absent, surfacing as a remembered device.
    /// Only the just-removed peripheral is dropped, so other discovered devices
    /// are left untouched. No rescan when no scan is active; the peripheral is
    /// still dropped so getDevices stops reporting it as a stale entry.
    func refreshDiscoveredAfterBLEDisconnect(_ peripheral: CBPeripheral) {
        discoveredDevices.remove(peripheral)
        guard scanRequested, manager != nil, manager.state == .poweredOn else { return }
        manager.stopScan()
        manager.scanForPeripherals(withServices: [midiServiceCBUUID], options: nil)
    }

    /// Completes a successful BLE connect: fires the pending result once, clears
    /// bookkeeping, and resumes the scan if one is still requested.
    func completeBLEConnectSuccess(_ device: ConnectedBLEDevice) {
        device.cancelConnectTimeout()
        if let result = device.connectResult {
            result(nil)
            device.connectResult = nil
        }
        ongoingConnections.removeValue(forKey: device.id)
        resumeScanIfNeeded()
    }

    /// Reap a connect attempt that never reaches didConnect / didFailToConnect.
    func startConnectTimeout(for device: ConnectedBLEDevice) {
        device.connectTimeoutTimer?.invalidate()
        // .common mode so the timeout still fires while the UI is tracking (e.g.
        // the user is scrolling a device list during the connect attempt).
        let timer = Timer(timeInterval: connectTimeout, repeats: false) { [weak self, weak device] _ in
            guard let self = self, let device = device else { return }
            print("connect timeout for \(device.id)")
            self.removeBLEDevice(device, error: FlutterError(code: "BLEERROR", message: "Connection timed out", details: device.id))
        }
        RunLoop.main.add(timer, forMode: .common)
        device.connectTimeoutTimer = timer
    }

    /// Restart scanning after a connect attempt (which stops the scan) resolves,
    /// as long as the Dart side still considers a scan active.
    func resumeScanIfNeeded() {
        if scanRequested, manager != nil, manager.state == .poweredOn {
            manager.scanForPeripherals(withServices: [midiServiceCBUUID], options: nil)
        }
    }

    func startReconcileTimer() {
        reconcileTimer?.invalidate()
        let timer = Timer(timeInterval: reconcileTimerInterval, repeats: true) { [weak self] _ in
            self?.triggerReconcile()
        }
        RunLoop.main.add(timer, forMode: .common)
        reconcileTimer = timer
    }

    func stopReconcileTimer() {
        reconcileTimer?.invalidate()
        reconcileTimer = nil
    }

    /// Debounced BLE reconcile trigger for the scan-driven entry points (the
    /// repeating timer and didDiscover). Coalesces bursts to at most once per
    /// window. Native removal stays on its notification-driven path.
    func triggerReconcile() {
        let now = Date()
        if let last = lastReconcile, now.timeIntervalSince(last) < reconcileDebounceInterval {
            return
        }
        lastReconcile = now
        handleBLEDeviceRemoval()
    }
    
    
    func sendData(_ data:FlutterStandardTypedData, deviceId: String?, timestamp: UInt64?) {
        let bytes = [UInt8](data.data)
        
        if let deviceId = deviceId {
            if let device = connectedDevices[deviceId] {
                device.send(bytes: bytes, timestamp: timestamp)
            }
        } else {
            connectedDevices.values.forEach({ (device) in
                device.send(bytes: bytes, timestamp: timestamp)
            })
        }
    }
    
    
    static func getMIDIProperty(_ prop:CFString, fromObject obj:MIDIObjectRef) -> String {
        var param: Unmanaged<CFString>?
        var result: String = "Error"
        let err: OSStatus = MIDIObjectGetStringProperty(obj, prop, &param)
        if err == OSStatus(noErr) { result = param!.takeRetainedValue() as String }
        return result
    }
    
    static func isNetwork(device:MIDIObjectRef) -> Bool {
        var isNetwork:Bool = false
        
        var list: Unmanaged<CFPropertyList>?
        MIDIObjectGetProperties(device, &list, true)
        if let list = list {
            let dict = list.takeRetainedValue() as! NSDictionary
            if dict["apple.midirtp.session"] != nil {
                isNetwork = true
            }
        }
        return isNetwork
    }
    
    
    func createPortDict(count:Int) -> Array<Dictionary<String, Any>> {
        return (0..<count).map { (id) -> Dictionary<String, Any> in
            return ["id": id, "connected" : false]
        }
    }

    /// Builds the deviceId ("\(device):\(entityIndex)") for a MIDI endpoint,
    /// matching the id scheme used in getDevices().
    private func deviceId(forEndpoint endpoint: MIDIEndpointRef) -> String? {
        var entity : MIDIEntityRef = 0
        if MIDIEndpointGetEntity(endpoint, &entity) != noErr { return nil }
        var device : MIDIDeviceRef = 0
        if MIDIEntityGetDevice(entity, &device) != noErr { return nil }
        let entityCount = MIDIDeviceGetNumberOfEntities(device)
        var entityIndex = 0
        for e in 0..<entityCount {
            if MIDIDeviceGetEntity(device, e) == entity {
                entityIndex = e
            }
        }
        return "\(device):\(entityIndex)"
    }

    /// The set of currently present native (wired/network) device ids.
    func currentNativeDeviceIds() -> Set<String> {
        var ids = Set<String>()
        let destinationCount = MIDIGetNumberOfDestinations()
        for d in 0..<destinationCount {
            let destination = MIDIGetDestination(d)
            if isVirtualEndpoint(endpoint: destination) { continue }
            if let id = deviceId(forEndpoint: destination) { ids.insert(id) }
        }
        let sourceCount = MIDIGetNumberOfSources()
        for s in 0..<sourceCount {
            let source = MIDIGetSource(s)
            if isVirtualEndpoint(endpoint: source) { continue }
            if let id = deviceId(forEndpoint: source) { ids.insert(id) }
        }
        return ids
    }

    /// Detects connected native/wired devices that have been physically removed
    /// (e.g. USB unplug) by diffing against the currently present endpoints, and
    /// emits a disconnect event for each.
    func handleNativeDeviceRemoval() {
        // CoreMIDI delivers notifications on an arbitrary thread. Hop to main so
        // that all access to connectedDevices (and the device teardown) is
        // serialized with the rest of the plugin, which runs on the main thread.
        // Deferring also lets the MIDI subsystem settle before we diff the
        // endpoints, avoiding a false positive from a transient enumeration in
        // the middle of a setup change.
        DispatchQueue.main.async {
            self.handleNativeDeviceRemovalSync()
        }
    }

    func handleNativeDeviceRemovalSync() {
        let presentIds = currentNativeDeviceIds()
        let removed = connectedDevices.filter { (_, device) in
            (device.deviceType == "native" || device.deviceType == "network")
                && !presentIds.contains(device.id)
        }
        for (key, device) in removed {
            print("native device removed \(device.id)")
            let info = device.disconnectInfo()
            device.close()
            connectedDevices.removeValue(forKey: key)
            sendDisconnect(info: info)
        }
    }

    /// Detects connected BLE devices whose peripheral is no longer connected
    /// (e.g. moved out of range while the app was suspended, where
    /// didDisconnectPeripheral may not have been delivered) and emits a
    /// disconnect event for each.
    func handleBLEDeviceRemoval() {
        DispatchQueue.main.async {
            self.handleBLEDeviceRemovalSync()
        }
    }

    /// Removes connected BLE devices that are dead weight: peripherals that
    /// disconnected/are disconnecting (past the insert-to-connecting grace), and
    /// "half-open" peripherals still linked but with no MIDI characteristic past
    /// the characteristic grace. ".connecting" is deliberately excluded; that
    /// state is owned by the per-connect timeout (Change 4).
    func handleBLEDeviceRemovalSync() {
        let now = Date()
        let removed = connectedDevices.values.compactMap { $0 as? ConnectedBLEDevice }.filter { ble in
            let elapsed = now.timeIntervalSince(ble.connectRequestTime)
            switch ble.peripheral.state {
            case .disconnected, .disconnecting:
                return elapsed > connectGrace
            case .connected:
                return ble.characteristic == nil && elapsed > characteristicGrace
            default:
                return false
            }
        }
        for device in removed {
            print("ble device removed \(device.id)")
            removeBLEDevice(device, error: FlutterError(code: "BLEERROR", message: "Device disconnected", details: device.id))
        }
    }

    /// Reconciles all connected devices against the system's live state. Invoked
    /// on app/scene activation so that a device which disconnected while we were
    /// backgrounded still produces a disconnect event, leaving no stale entries.
    @objc func reconcileConnectedDevices() {
        handleNativeDeviceRemoval()
        handleBLEDeviceRemoval()
    }


    func getDevices() -> [Dictionary<String, Any>] {
        var devices:[Dictionary<String, Any>] = []
        
        // ######
        // Native
        // ######
        
        var nativeDevices = Dictionary<MIDIEntityRef, Dictionary<String, Any>>()
        
        let destinationCount = MIDIGetNumberOfDestinations()
        for d in 0..<destinationCount {
            let destination = MIDIGetDestination(d)
            //            print("dest \(destination) \(SwiftFlutterMidiCommandPlugin.getMIDIProperty(kMIDIPropertyName, fromObject: destination))")
            
            if(isVirtualEndpoint(endpoint: destination)){
                continue;
            }
            
            var entity : MIDIEntityRef = 0
            var status = MIDIEndpointGetEntity(destination, &entity)
            if(status != noErr){
                print("Error \(status) while calling MIDIEndpointGetEntity");
            }
            
            let isNetwork = SwiftFlutterMidiCommandPlugin.isNetwork(device: entity)
            
            var device : MIDIDeviceRef = 0
            status = MIDIEntityGetDevice(entity, &device)
            if(status != noErr){
                print("Error \(status) while calling MIDIEntityGetDevice");
            }
            
            let name = displayName(endpoint: destination);
            
            let entityCount = MIDIDeviceGetNumberOfEntities(device)
            //            print("entityCount \(entityCount)")
            
            var entityIndex = 0;
            for e in 0..<entityCount {
                let ent = MIDIDeviceGetEntity(device, e)
                //                print("ent \(ent)")
                if (ent == entity) {
                    entityIndex = e
                }
            }
            //            print("entityIndex \(entityIndex)")
            let deviceId = "\(device):\(entityIndex)"
            
            let entityDestinationCount = MIDIEntityGetNumberOfDestinations(entity)
            //            print("entiry dest count \(entityDestinationCount)")
            
            nativeDevices[entity] = [
                "name" : name,
                "id" :  deviceId,
                "type" : isNetwork ? "network" : "native",
                "connected":(connectedDevices.keys.contains(deviceId) ? "true" : "false"),
                "outputs" : createPortDict(count: entityDestinationCount)
            ]
        }
        
        
        let sourceCount = MIDIGetNumberOfSources()
        for s in 0..<sourceCount {
            let source = MIDIGetSource(s)
            //            print("src \(source) \(SwiftFlutterMidiCommandPlugin.getMIDIProperty(kMIDIPropertyName, fromObject: source))")
            
            if(isVirtualEndpoint(endpoint: source)){
                continue;
            }
            
            var entity : MIDIEntityRef = 0
            var status = MIDIEndpointGetEntity(source, &entity)
            if(status != noErr){
                print("Error \(status) while calling MIDIEndpointGetEntity");
            }
            let isNetwork = SwiftFlutterMidiCommandPlugin.isNetwork(device: entity)
            let name = displayName(endpoint: source);
            
            var device : MIDIDeviceRef = 0
            status = MIDIEntityGetDevice(entity, &device)
            if(status != noErr){
                print("Error \(status) while calling MIDIEntityGetDevice");
            }
            
            let entityCount = MIDIDeviceGetNumberOfEntities(device)
            //            print("entityCount \(entityCount)")
            
            var entityIndex = 0;
            for e in 0..<entityCount {
                let ent = MIDIDeviceGetEntity(device, e)
                //                print("ent \(ent)")
                if (ent == entity) {
                    entityIndex = e
                }
            }
            //            print("entityIndex \(entityIndex)")
            
            let deviceId = "\(device):\(entityIndex)"
            
            let entitySourceCount = MIDIEntityGetNumberOfSources(entity)
            //            print("entiry source count \(entitySourceCount)")
            
            if var deviceDict = nativeDevices[entity] {
                //                print("add inputs to dict")
                deviceDict["inputs"] = createPortDict(count: entitySourceCount)
                //                print(type(of: createPortDict(count: entitySourceCount)))
                nativeDevices[entity] = deviceDict
            } else {
                //                print("create inputs dict")
                nativeDevices[entity] = [
                    "name" : name,
                    "id" : deviceId,
                    "type" : isNetwork ? "network" : "native",
                    "connected":(connectedDevices.keys.contains(deviceId) ? "true" : "false"),
                    "inputs" : createPortDict(count: entitySourceCount)
                ]
            }
        }
        
        devices.append(contentsOf: nativeDevices.values)
        
        // ######
        // BLE
        // ######
        
        for periph:CBPeripheral in discoveredDevices {
            let id = periph.identifier.uuidString
            devices.append([
                "name" : periph.name ?? "Unknown",
                "id" : id,
                "type" : "BLE",
                "connected":(connectedDevices.keys.contains(id) ? "true" : "false"),
                "inputs" : [["id":0, "connected":false] as [String:Any]],
                "outputs" : [["id":0, "connected":false] as [String:Any]]
            ])
        }
        
        
        // ###########
        // CONNECTED BLE DEVICES (which are no longer discoverable)
        // ###########
        
        connectedDevices.forEach({ (key: String, value: ConnectedDevice) in
            if (value.deviceType == "BLE" && !discoveredDevices.contains(where: { periph in
                periph.identifier.uuidString == key
            })) {
                if let bleDev = value as? ConnectedBLEDevice {
                    devices.append([
                        "name" : bleDev.peripheral.name ?? "Unknown",
                        "id" : key,
                        "type" : "BLE",
                        "connected":"true",
                        "inputs" : [["id":0, "connected":true] as [String:Any]],
                        "outputs" : [["id":0, "connected":true] as [String:Any]]
                    ])
                }
            }
        })
        
        // #######
        // VIRTUAL
        // #######
        
        var virtualDevices = Dictionary<MIDIEntityRef, Dictionary<String, Any>>()
        
        for d in 0..<destinationCount {
            let destination = MIDIGetDestination(d)
            
            if(!isVirtualEndpoint(endpoint: destination)){
                continue;
            }
            
            if(isOwnVirtualEndpoint(endpoint: destination)){
                continue;
            }
            
            let displayName = SwiftFlutterMidiCommandPlugin.getMIDIProperty(kMIDIPropertyDisplayName, fromObject: destination);
            let id = stringToId(str: displayName); // Will cause conflicts when multiple virtual endpoints with the same name exist
            
            virtualDevices[id] = [
                "name" : displayName,
                "id" : "\(destination)",
                "type" : "virtual",
                "connected":(connectedDevices.keys.contains(String(destination)) ? "true" : "false"),
                "outputs" : createPortDict(count: 1)
            ]
        }
        
        
        for s in 0..<sourceCount {
            let source = MIDIGetSource(s)
            
            if(!isVirtualEndpoint(endpoint: source)){
                continue;
            }
            
            if(isOwnVirtualEndpoint(endpoint: source)){
                continue;
            }
            
            let displayName = SwiftFlutterMidiCommandPlugin.getMIDIProperty(kMIDIPropertyDisplayName, fromObject: source);
            let id = stringToId(str: displayName);  // Will cause conflicts when multiple virtual endpoints with the same name exist
            
            
            if var deviceDict = virtualDevices[id] {
                deviceDict["inputs"] = createPortDict(count: 1)
                let destination = deviceDict["id"] as? String ?? ""
                let id2 = "\(destination):\(source)"
                deviceDict["id"] = id2
                deviceDict["connected"] = (connectedDevices.keys.contains(id2) ? "true" : "false")
                virtualDevices[id] = deviceDict
                
            } else {
                //                print("create inputs dict")
                let id2 = ":\(source)"
                virtualDevices[id] = [
                    "name" : displayName,
                    "id" : id2,
                    "type" : "virtual",
                    "connected":(connectedDevices.keys.contains(id2) ? "true" : "false"),
                    "inputs" : createPortDict(count: 1)
                ]
            }
        }
        
        devices.append(contentsOf: virtualDevices.values)
        
        
        
        // ###########
        // OWN VIRTUAL
        // ###########
        
        var ownVirtualDevices = Dictionary<MIDIEntityRef, Dictionary<String, Any>>()
        
        for ownVirtualDevice in self.ownVirtualDevices {
            let displayName = ownVirtualDevice.deviceName
            let id = stringToId(str: displayName)
            
            ownVirtualDevices[id] = [
                "name" : displayName,
                "id" : "\(id)",
                "type" : "own-virtual",
                "connected":(connectedDevices.keys.contains(String(id)) ? "true" : "false"),
                "outputs" : createPortDict(count: 1),
                "inputs" : createPortDict(count: 1),
            ]
        }
        
        devices.append(contentsOf: ownVirtualDevices.values)
        
        
        return devices.map { device in
            guard let id = device["id"] as? String,
                  let level = (connectedDevices[id] as? ConnectedBLEDevice)?.batteryLevel else { return device }
            var withBattery = device
            withBattery["batteryLevel"] = level
            return withBattery
        }
    }
    
    
    func handleMIDINotification(_ midiNotification: UnsafePointer<MIDINotification>) {
        print("\ngot a MIDINotification!")
        
        let notification = midiNotification.pointee
        print("MIDI Notify, messageId= \(notification.messageID) \(notification.messageSize)")
        
        updateSetupState(data: "\(notification.messageID)")
        
        switch notification.messageID {
            
            // Some aspect of the current MIDISetup has changed.  No data.  Should ignore this  message if messages 2-6 are handled.
        case .msgSetupChanged:
            print("MIDI setup changed")
            let ptr = UnsafeMutablePointer<MIDINotification>(mutating: midiNotification)
            //            let ptr = UnsafeMutablePointer<MIDINotification>(midiNotification)
            let m = ptr.pointee
            print(m)
            print("id \(m.messageID)")
            print("size \(m.messageSize)")
            break
            
            
            // A device, entity or endpoint was added. Structure is MIDIObjectAddRemoveNotification.
        case .msgObjectAdded:
            
            print("added")
            //            let ptr = UnsafeMutablePointer<MIDIObjectAddRemoveNotification>(midiNotification)
            
            midiNotification.withMemoryRebound(to: MIDIObjectAddRemoveNotification.self, capacity: 1) {
                let m = $0.pointee
                print(m)
                print("id \(m.messageID)")
                print("size \(m.messageSize)")
                print("child \(m.child)")
                print("child type \(m.childType)")
                showMIDIObjectType(m.childType)
                print("parent \(m.parent)")
                print("parentType \(m.parentType)")
                showMIDIObjectType(m.parentType)
                //                print("childName \(String(describing: getDisplayName(m.child)))")
            }
            
            
            break
            
            // A device, entity or endpoint was removed. Structure is MIDIObjectAddRemoveNotification.
        case .msgObjectRemoved:
            print("kMIDIMsgObjectRemoved")
            //            let ptr = UnsafeMutablePointer<MIDIObjectAddRemoveNotification>(midiNotification)
            midiNotification.withMemoryRebound(to: MIDIObjectAddRemoveNotification.self, capacity: 1) {
                
                let m = $0.pointee
                print(m)
                print("id \(m.messageID)")
                print("size \(m.messageSize)")
                print("child \(m.child)")
                print("child type \(m.childType)")
                print("parent \(m.parent)")
                print("parentType \(m.parentType)")

                //                print("childName \(String(describing: getDisplayName(m.child)))")
            }
            // A wired/native device may have been physically removed; diff against
            // the currently present endpoints and notify clients of any drops.
            handleNativeDeviceRemoval()
            break
            
            // An object's property was changed. Structure is MIDIObjectPropertyChangeNotification.
        case .msgPropertyChanged:
            print("kMIDIMsgPropertyChanged")
            midiNotification.withMemoryRebound(to: MIDIObjectPropertyChangeNotification.self, capacity: 1) {
                
                let m = $0.pointee
                print(m)
                print("id \(m.messageID)")
                print("size \(m.messageSize)")
                print("object \(m.object)")
                print("objectType  \(m.objectType)")
                print("propertyName  \(m.propertyName)")
                print("propertyName  \(m.propertyName.takeUnretainedValue())")
                
                if m.propertyName.takeUnretainedValue() as String == "apple.midirtp.session" {
                    print("connected")
                }
            }
            
            break
            
            //     A persistent MIDI Thru connection wasor destroyed.  No data.
        case .msgThruConnectionsChanged:
            print("MIDI thru connections changed.")
            break
            
            //A persistent MIDI Thru connection was created or destroyed.  No data.
        case .msgSerialPortOwnerChanged:
            print("MIDI serial port owner changed.")
            break
            
        case .msgIOError:
            print("MIDI I/O error.")
            
            //let ptr = UnsafeMutablePointer<MIDIIOErrorNotification>(midiNotification)
            midiNotification.withMemoryRebound(to: MIDIIOErrorNotification.self, capacity: 1) {
                let m = $0.pointee
                print(m)
                print("id \(m.messageID)")
                print("size \(m.messageSize)")
                print("driverDevice \(m.driverDevice)")
                print("errorCode \(m.errorCode)")
            }
            break
        @unknown default:
            break
        }
    }
    
    func showMIDIObjectType(_ ot: MIDIObjectType) {
        switch ot {
        case .other:
            os_log("midiObjectType: Other", log: midiLog, type: .debug)
            break
            
        case .device:
            os_log("midiObjectType: Device", log: midiLog, type: .debug)
            break
            
        case .entity:
            os_log("midiObjectType: Entity", log: midiLog, type: .debug)
            break
            
        case .source:
            os_log("midiObjectType: Source", log: midiLog, type: .debug)
            break
            
        case .destination:
            os_log("midiObjectType: Destination", log: midiLog, type: .debug)
            break
            
        case .externalDevice:
            os_log("midiObjectType: ExternalDevice", log: midiLog, type: .debug)
            break
            
        case .externalEntity:
            print("midiObjectType: ExternalEntity")
            os_log("midiObjectType: ExternalEntity", log: midiLog, type: .debug)
            break
            
        case .externalSource:
            os_log("midiObjectType: ExternalSource", log: midiLog, type: .debug)
            break
            
        case .externalDestination:
            os_log("midiObjectType: ExternalDestination", log: midiLog, type: .debug)
            break
        @unknown default:
            break
        }
        
    }
    
#if os(iOS)
    /// MIDI Network Session
    @objc func midiNetworkChanged(notification:NSNotification) {
        print("\(#function)")
        print("\(notification)")
        if let session = notification.object as? MIDINetworkSession {
            print("session \(session)")
            for con in session.connections() {
                print("con \(con)")
            }
            print("isEnabled \(session.isEnabled)")
            print("sourceEndpoint \(session.sourceEndpoint())")
            print("destinationEndpoint \(session.destinationEndpoint())")
            print("networkName \(session.networkName)")
            print("localName \(session.localName)")
            
            //            if let name = getDeviceName(session.sourceEndpoint()) {
            //                print("source name \(name)")
            //            }
            //
            //            if let name = getDeviceName(session.destinationEndpoint()) {
            //                print("destination name \(name)")
            //            }
        }
        updateSetupState(data: "\(#function) \(notification)")
    }
    
    @objc func midiNetworkContactsChanged(notification:NSNotification) {
        print("\(#function)")
        print("\(notification)")
        if let session = notification.object as? MIDINetworkSession {
            print("session \(session)")
            for con in session.contacts() {
                print("contact \(con)")
            }
        }
        updateSetupState(data: "\(#function) \(notification)")
    }
#endif
    
    /// BLE handling
    
    // Central
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        print("central did update state \(getBluetoothCentralStateAsString())")
        updateBluetoothState(data: getBluetoothCentralStateAsString());

        // Anything other than poweredOn (except the pre-init unknown state)
        // invalidates every peripheral. Reap all BLE state event-driven instead
        // of waiting for a reconcile, so stale connected entries stop suppressing
        // app-side auto-reconnect once Bluetooth returns.
        if central.state != .poweredOn && central.state != .unknown {
            let bleDevices = connectedDevices.values.compactMap { $0 as? ConnectedBLEDevice }
            for device in bleDevices {
                removeBLEDevice(device, error: FlutterError(code: "BLEERROR", message: "Bluetooth unavailable", details: device.id))
            }
            if !discoveredDevices.isEmpty {
                discoveredDevices.removeAll()
                updateSetupState(data: "deviceDisappeared")
            }
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        print("central didDiscover \(peripheral)")
        if !discoveredDevices.contains(peripheral) {
            discoveredDevices.insert(peripheral)
            updateSetupState(data: "deviceAppeared")
        }
        // A fresh advertisement is the moment a stale connected/discovered pair
        // materializes, so reconcile (debounced against discovery bursts).
        triggerReconcile()
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        print("central did connect \(peripheral)")
        // The entry may have been removed while the async connection was in
        // flight (teardown / disconnect / a fail-then-connect race), so don't
        // force-unwrap.
        if let device = connectedDevices[peripheral.identifier.uuidString] as? ConnectedBLEDevice {
            // The link is up; the per-connect timeout has done its job. From here
            // the characteristic grace (Change 2) is the backstop.
            device.cancelConnectTimeout()
            device.setupBLE(stream: setupStreamHandler, onSuccess: { [weak self] dev in
                self?.completeBLEConnectSuccess(dev)
            }, onFailure: { [weak self] dev, err in
                self?.removeBLEDevice(dev, error: err)
            })
        } else {
            print("connected peripheral \(peripheral.identifier.uuidString) is no longer tracked, cancelling")
            manager.cancelPeripheralConnection(peripheral)
        }
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        print("central did fail to connect state \(peripheral) \(String(describing: error?.localizedDescription))")

        updateSetupState(data: "connectionFailed")
        let uuid = peripheral.identifier.uuidString
        if let device = connectedDevices[uuid] as? ConnectedBLEDevice {
            removeBLEDevice(device, error: FlutterError(code: "BLEERROR", message: error?.localizedDescription ?? "Failed to connect", details: uuid))
        } else {
            connectedDevices.removeValue(forKey: uuid)
        }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        print("central didDisconnectPeripheral \(peripheral)")

        // Runs on main (the manager's delivery queue), serialized with
        // disconnectDevice / handleNativeDeviceRemoval / handleBLEDeviceRemoval.
        // The check-remove-emit is therefore atomic: only whichever path runs
        // first emits, any later one finds the entry already gone and is ignored.
        let uuid = peripheral.identifier.uuidString
        if let device = connectedDevices[uuid] as? ConnectedBLEDevice {
            removeBLEDevice(device, error: FlutterError(code: "BLEERROR", message: "Device disconnected", details: uuid))
        }
    }
}

class StreamHandler : NSObject, FlutterStreamHandler {
    
    var sink:FlutterEventSink?
    
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }
    
    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }
    
    func send(data: Any) {
        if let sink = sink {
            sink(data)
            //        } else {
            //            print("no sink")
        }
    }
}

class Port {
    var id:Int
    var type:String
    
    init(id:Int, type:String) {
        self.id = id;
        self.type = type
    }
}

class ConnectedDevice : NSObject {
    var id:String
    var deviceType:String
    var streamHandler : StreamHandler
    
    init(id:String, type:String, streamHandler:StreamHandler) {
        self.id = id
        self.deviceType = type
        self.streamHandler = streamHandler
    }
    
    func openPorts() {}

    func send(bytes:[UInt8], timestamp: UInt64?) {}

    func close() {}

    /// Device identity sent to clients when the device disconnects.
    func disconnectInfo() -> [String: String?] {
        return ["id": id, "name": nil, "type": deviceType]
    }
}

class ConnectedVirtualOrNativeDevice : ConnectedDevice {
    var ports:[Port]?
    var outputPort = MIDIPortRef()
    var inputPort = MIDIPortRef()
    var client : MIDIClientRef
    var name : String? {
        didSet { deviceInfo["name"] = name }
    }
    var outEndpoint : MIDIEndpointRef?
    var inSource : MIDIEndpointRef?
    var deviceInfo:Dictionary<String, String?>
    
    init(id:String, type:String, streamHandler:StreamHandler, client: MIDIClientRef, ports:[Port]?) {
        self.client = client
        self.ports = ports
        
        
        deviceInfo = ["name" : name,
                      "id": String(id),
                      "type":type,
                      "connected": String(true),]
        
        super.init(id: id, type: type, streamHandler: streamHandler)
    }

    override func disconnectInfo() -> [String: String?] {
        return ["id": id, "name": name, "type": deviceType]
    }

    override func send(bytes: [UInt8], timestamp: UInt64?) {
        print("send \(bytes.count) bytes to \(String(describing: name))")
        
        if let ep = outEndpoint {
            splitDataIntoMIDIPackets(bytes: bytes, timestamp: timestamp) { packetListPointer in
                MIDISend(outputPort, ep, packetListPointer)
            }
        } else {
            print("No MIDI destination for id \(name!)")
        }
    }
    
    func splitDataIntoMIDIPackets(bytes:[UInt8], timestamp: UInt64?, packetCallback:(UnsafePointer<MIDIPacketList>) -> Void) {
        let maxPacketSize = 256 // Maximum size for a single packet's data field
        var offset = 0
        let ts = timestamp ?? mach_absolute_time()
        
        while offset < bytes.count {
            var packetList = MIDIPacketList()
            
            // Calculate the size of the current chunk
            let chunkSize = min(maxPacketSize, bytes.count - offset)
            let chunk = Array(bytes[offset..<offset + chunkSize])
            
            // Create the packet
            chunk.withUnsafeBufferPointer { buffer in
                packetList = buffer.withMemoryRebound(to: UInt8.self) { dataBuffer in
                    var tempPacketList = MIDIPacketList(numPackets: 1, packet: MIDIPacket())
                    
                    var packet = MIDIPacket()
                    packet.timeStamp = ts
                    packet.length = UInt16(dataBuffer.count)
                    withUnsafeMutablePointer(to: &packet.data) {
                        $0.withMemoryRebound(to: UInt8.self, capacity: dataBuffer.count) { dataPtr in
                            for i in 0..<dataBuffer.count {
                                dataPtr[i] = dataBuffer[i]
                            }
                        }
                    }
                    
                    tempPacketList.packet = packet
                    return tempPacketList
                }
            }
            
            // Send the packet
            withUnsafePointer(to: &packetList) { packetListPointer in
                packetCallback(packetListPointer)
            }
            
            // Move to the next chunk
            offset += chunkSize
        }
    }
    
    override func close() {
        // We did not create the endpoint so we should not dispose it.
        // if let oEP = outEndpoint {
        //   MIDIEndpointDispose(oEP)
        // }
        
        if let iS = inSource {
            MIDIPortDisconnectSource(inputPort, iS)
        }
        
        MIDIPortDispose(inputPort)
        MIDIPortDispose(outputPort)
    }
    
    var buffer = UnsafeMutablePointer<MIDIPacket>.allocate(capacity: 2) // Don't know why I need to a capacity of 2 here. If I setup 1 I'm getting a crash.

    deinit {
        // MIDIPacket is a trivial value type, so deallocating without an explicit
        // deinitialize is safe; this releases the per-device packet buffer.
        buffer.deallocate()
    }

    func handlePacketList(_ packetList:UnsafePointer<MIDIPacketList>, srcConnRefCon:UnsafeMutableRawPointer?) {
        let packets = packetList.pointee
        let packet:MIDIPacket = packets.packet
        var ap = buffer;
        buffer.initialize(to:packet)
        
        for _ in 0 ..< packets.numPackets {
            let p = ap.pointee
            var tmp = p.data
            let data = Data(bytes: &tmp, count: Int(p.length))
            let timestamp = p.timeStamp
            parseData(data: data, timestamp: timestamp)
            ap = MIDIPacketNext(ap)
        }
    }
    
    enum PARSER_STATE
    {
        case HEADER
        case PARAMS
        case SYSEX
    }
    
    var parserState = PARSER_STATE.HEADER
    var sysExBuffer:[UInt8] = []
    var midiBuffer:[UInt8] = []
    var midiPacketLength:Int = 0
    var statusByte:UInt8 = 0
    
    func parseData(data:Data, timestamp:UInt64) {
        if (data.count > 0) {
            for i in 0...data.count-1 {
                let midiByte:UInt8 = data[i]
                let midiInt = midiByte & 0xFF
                
                //          Log.d("FlutterMIDICommand", "parserState $parserState byte $midiByte")
                
                switch (parserState) {
                case PARSER_STATE.HEADER:
                    if (midiInt == 0xF0) {
                        parserState = PARSER_STATE.SYSEX
                        sysExBuffer.removeAll()
                        sysExBuffer.append(midiByte)
                    } else if (midiInt & 0x80 == 0x80) {
                        // some kind of midi msg
                        statusByte = midiByte
                        midiPacketLength = lengthOfMessageType(type: midiInt)
                        midiBuffer.removeAll()
                        midiBuffer.append(midiByte)
                        parserState = PARSER_STATE.PARAMS
                        finalizeMessageIfComplete(timestamp: timestamp)
                    } else if (statusByte & 0x80 == 0x80) {
                        // in header state but no status byte, do running status
                        midiBuffer.removeAll()
                        midiBuffer.append(statusByte)
                        midiBuffer.append(midiByte)
                        parserState = PARSER_STATE.PARAMS
                        finalizeMessageIfComplete(timestamp: timestamp)
                    } else {
                        // Stray data byte with no running status established
                        // (e.g. the stream started mid-message); drop it rather
                        // than emitting a bogus message built on a zero status
                        // byte, which would also wedge the parser when
                        // midiPacketLength is 0.
                    }
                    break
                    
                    
                case PARSER_STATE.SYSEX:
                    //                if (midiInt == 0xF0) {
                    //                  // Android can skip SysEx end bytes, when more sysex messages are coming in succession.
                    //                  // in an attempt to save the situation, add an end byte to the current buffer and start a new one.
                    //                  sysExBuffer.append(0xF7)
                    ////                Log.d("FlutterMIDICommand", "sysex force finalized $sysExBuffer")
                    //                    streamHandler.send(data: ["data": sysExBuffer, "timestamp":timestamp, "device":deviceInfo])
                    //                  sysExBuffer.removeAll();
                    //                }
                    sysExBuffer.append(midiByte)
                    if (midiInt == 0xF7) {
                        // Sysex complete
                        let sysExBufferCopy:[UInt8] = self.sysExBuffer; // local copy of data to be handled async
                        DispatchQueue.main.async {
                            self.streamHandler.send(data: ["data": sysExBufferCopy, "timestamp":timestamp, "device":self.deviceInfo] as [String:Any])
                        }
                        parserState = PARSER_STATE.HEADER
                    }
                    break
                    
                case PARSER_STATE.PARAMS:
                    midiBuffer.append(midiByte)
                    finalizeMessageIfComplete(timestamp: timestamp)
                    break
                }
            }
        }
    }
    
    func finalizeMessageIfComplete(timestamp: UInt64) {
        if (midiBuffer.count == midiPacketLength) {
            let midiData = ["data": midiBuffer, "timestamp":timestamp, "device":deviceInfo] as [String : Any]
            DispatchQueue.main.async {
                self.streamHandler.send(data: midiData)
            }
            parserState = PARSER_STATE.HEADER
        }
    }
    
    func lengthOfMessageType(type:UInt8) -> Int {
        let midiType:UInt8 = type & 0xF0
        
        switch (type) {
        case 0xF6, 0xF8, 0xFA, 0xFB, 0xFC, 0xFF, 0xFE: return 1
        case 0xF1, 0xF3: return 2
        case 0xF2: return 3
        default:
            break
        }
        
        switch (midiType) {
        case 0xC0, 0xD0: return 2
        case 0x80, 0x90, 0xA0, 0xB0, 0xE0: return 3
        default: break
        }
        return 0
    }
    
}


class ConnectedNativeDevice : ConnectedVirtualOrNativeDevice {
    
    var entity : MIDIEntityRef?
    
    override init(id:String, type:String, streamHandler:StreamHandler, client: MIDIClientRef, ports:[Port]?) {
        super.init(id:id, type: type, streamHandler: streamHandler, client: client, ports: ports)
        
        self.ports = ports
        let idParts = id.split(separator: ":")
        
        // Store entity and get device/entity name
        if let deviceId = MIDIDeviceRef(idParts[0]) {
            if let entityId = Int(idParts[1]) {
                entity = MIDIDeviceGetEntity(deviceId, entityId)
                if let e = entity {
                    let entityName = SwiftFlutterMidiCommandPlugin.getMIDIProperty(kMIDIPropertyName, fromObject: e)
                    
                    var device:MIDIDeviceRef = 0
                    MIDIEntityGetDevice(e, &device)
                    let deviceName = SwiftFlutterMidiCommandPlugin.getMIDIProperty(kMIDIPropertyName, fromObject: device)
                    
                    name = "\(deviceName) \(entityName)"
                } else {
                    print("no entity")
                }
            } else {
                print("no entityId")
            }
        } else {
            print("no deviceId")
        }
        
        
        deviceInfo = ["name" : name,
                      "id": String(id),
                      "type":"native"]
        
        
        // MIDI Input with handler
        MIDIInputPortCreateWithBlock(client, "FlutterMidiCommand_InPort" as CFString, &inputPort) { (packetList, srcConnRefCon) in
            self.handlePacketList(packetList, srcConnRefCon: srcConnRefCon)
        }
        
        // MIDI output
        MIDIOutputPortCreate(client, "FlutterMidiCommand_OutPort" as CFString, &outputPort);
        
        openPorts()
    }
    
    override func openPorts() {
        print("open native ports")
        
        if let e = entity {
            
            let ref = Unmanaged.passUnretained(self).toOpaque()
            
            if let ps = ports {
                for port in ps {
                    inSource = MIDIEntityGetSource(e, port.id)
                    
                    switch port.type {
                    case "MidiPortType.IN":
                        let status = MIDIPortConnectSource(inputPort, inSource!, ref)
                        print("port open status \(status)")
                    case "MidiPortType.OUT":
                        outEndpoint = MIDIEntityGetDestination(e, port.id)
                        //                    print("port endpoint \(endpoint)")
                        break
                    default:
                        print("unknown port type \(port.type)")
                    }
                }
            } else {
                print("open default ports")
                inSource = MIDIEntityGetSource(e, 0)
                let status = MIDIPortConnectSource(inputPort, inSource!, ref)
                if(status != noErr){
                    print("Error \(status) while calling MIDIPortConnectSource");
                }
                outEndpoint = MIDIEntityGetDestination(e, 0)
            }
        }
    }
    
    override func close() {
        /*
         if let oEP = outEndpoint {
         MIDIEndpointDispose(oEP)
         }
         */
        if let iS = inSource {
            MIDIPortDisconnectSource(inputPort, iS)
        }
        
        MIDIPortDispose(inputPort)
        MIDIPortDispose(outputPort)
    }
    
    override func handlePacketList(_ packetList:UnsafePointer<MIDIPacketList>, srcConnRefCon:UnsafeMutableRawPointer?) {
        //        let deviceInfo = ["name" : name,
        //                          "id": String(id),
        //                          "type":"native"]
        
        var timestampFactor : Double = 1.0
        var tb = mach_timebase_info_data_t()
        let kError = mach_timebase_info(&tb)
        if (kError == 0) {
            timestampFactor = Double(tb.numer) / Double(tb.denom)
        }
        
        // New implementation: Handles packages with a size larger then 256 bytes
        if #available(macOS 10.15, iOS 13.0, *) {
            let packetListSize = MIDIPacketList.sizeInBytes(pktList: packetList)
            
            // Copy raw data from packetList
            let packetListAsRawData = Data(bytes: packetList, count: packetListSize)
            var packetNumber = 0
            
            for packet in packetList.unsafeSequence() {
                let offsetStart = getOffsetForPackageData(packetList: packetList, packageNumber: (Int)(packetNumber))
                let offsetEnd = (offsetStart + (Int)(packet.pointee.length) - 1)
                // getOffsetForPackageData returns -1 if the packet can't be
                // located; guard the range so a malformed/empty packet is skipped
                // rather than crashing on an invalid Range.
                if offsetStart < 0 || offsetEnd < offsetStart || offsetEnd >= packetListAsRawData.count {
                    packetNumber += 1
                    continue
                }
                let packetData = packetListAsRawData.subdata(in: Range(offsetStart...offsetEnd))

                let timestamp = UInt64(round(Double(packet.pointee.timeStamp) * timestampFactor))

                parseData(data: packetData, timestamp: timestamp)

                packetNumber += 1
            }
        } else {
            // Original implementation: This implementation will not work with packages larger than 256 bytes
            // The issue is due to the line (see below): let packet:MIDIPacket = packets.packet
            // which will only copy the first 256 bytes from the received data
            let packets = packetList.pointee
            let packet:MIDIPacket = packets.packet // This will only copy the first 256 bytes!
            var ap = buffer
            ap.initialize(to:packet)
            
            //        print("tb \(tb) timestamp \(timestampFactor)")
            for _ in 0 ..< packets.numPackets {
                let p = ap.pointee
                var tmp = p.data
                let data = Data(bytes: &tmp, count: Int(p.length))
                let timestamp = UInt64(round(Double(p.timeStamp) * timestampFactor))
                parseData(data: data, timestamp: timestamp)
                ap = MIDIPacketNext(ap)
            }
            //        ap.deallocate()
        }
    }
    
    func getOffsetForPackageData(packetList: UnsafePointer<MIDIPacketList>, packageNumber: Int) -> Int {
            if #available(macOS 10.15, iOS 13.0, *) {
                var packageCount = 0
                for packet in packetList.unsafeSequence() {
                    if (packageCount == packageNumber) {
                        return (Int)(UInt(bitPattern:Int(Int(bitPattern: packet))) - UInt(bitPattern:Int(Int(bitPattern: packetList)))) + MemoryLayout.offset(of: \MIDIPacket.data)!
                    }
                        
                    packageCount += 1
                }
            }
            return -1
        }
}

class ConnectedVirtualDevice : ConnectedVirtualOrNativeDevice {
    
    override init(id:String, type:String, streamHandler:StreamHandler, client: MIDIClientRef, ports:[Port]?) {
        
        super.init(id:id, type: type, streamHandler: streamHandler, client: client, ports: ports)
        
        let idParts = id.split(separator: ":", omittingEmptySubsequences: false)
        assert(idParts.count > 0);
        outEndpoint = idParts.count > 0 && idParts[0].count > 0 ? MIDIEndpointRef(idParts[0]) : nil;
        inSource = idParts.count > 1 && idParts[1].count > 0 ? MIDIEndpointRef(idParts[1]) : nil;
        
        name = displayName(endpoint: outEndpoint ?? inSource ?? 0);
        
        // MIDI Input with handler
        MIDIInputPortCreateWithBlock(client, "FlutterMidiCommand_InPort" as CFString, &inputPort) { (packetList, srcConnRefCon) in
            self.handlePacketList(packetList, srcConnRefCon: srcConnRefCon)
        }
        
        // MIDI output
        MIDIOutputPortCreate(client, "FlutterMidiCommand_OutPort" as CFString, &outputPort);
        
        openPorts()
    }
    
    override func openPorts() {
        
        if(inSource != nil){
            let ref = Unmanaged.passUnretained(self).toOpaque()
            MIDIPortConnectSource(inputPort, inSource!, ref);
        }
    }
}

class ConnectedOwnVirtualDevice : ConnectedVirtualOrNativeDevice {
    init(name: String, streamHandler:StreamHandler, client: MIDIClientRef) {
        self.deviceName = name
        self.midiClient = client
        super.init(id: String(stringToId(str: name)), type: "own-virtual", streamHandler: streamHandler, client: client, ports: [])
        initVirtualSource()
        initVirtualDestination()
        self.name = name
    }
    
    override func openPorts() {}
    
    var virtualSourceEndpoint: MIDIClientRef = 0
    var virtualDestinationEndpoint: MIDIClientRef = 0
    let midiClient: MIDIClientRef
    let deviceName: String
    var isConnected = false
    var errors: Array<String> = []
    
    
    override func send(bytes: [UInt8], timestamp: UInt64?) {
        
        if(!isConnected){
            return;
        }
        
        
        splitDataIntoMIDIPackets(bytes: bytes, timestamp: timestamp) { packetListPointer in
            let status = MIDIReceived(virtualSourceEndpoint, packetListPointer)
            if(status != noErr){
                let error = "Error \(status) while publishing MIDI on own virtual source endpoint."
                errors.append(error)
                print(error)
            }
        }
        
//        let packetList = UnsafeMutablePointer<MIDIPacketList>.allocate(capacity: 1)
//        var packet = MIDIPacketListInit(packetList)
//        let time = MIDITimeStamp(timestamp ?? mach_absolute_time())
//        packet = MIDIPacketListAdd(packetList, 1024, packet, time, bytes.count, bytes)
        
//        let status = MIDIReceived(virtualSourceEndpoint, packetList)
//        if(status != noErr){
//            let error = "Error \(status) while publishing MIDI on own virtual source endpoint."
//            errors.append(error)
//            print(error)
//        }
        
//        packetList.deallocate()
    }
    
    override func close() {
        closeVirtualSource()
        closeVirtualDestination()
    }
    
    
    func initVirtualSource(){
        let s = MIDISourceCreate(midiClient, deviceName as CFString, &virtualSourceEndpoint);
        if(s != noErr){
            let error = "Error \(s) while create MIDI virtual source"
            errors.append(error)
            print(error)
            return
        }
        
        // Attempt to use saved unique ID
        let defaults = UserDefaults.standard
        var uniqueID = Int32(defaults.integer(forKey: "FlutterMIDICommand Saved Virtual Source ID \(deviceName)"))
        
        //Set unique ID if available
        if ( uniqueID != 0 )
        {
            let s = MIDIObjectSetIntegerProperty(virtualSourceEndpoint, kMIDIPropertyUniqueID, uniqueID);
            
            if ( s == kMIDIIDNotUnique )
            {
                uniqueID = 0;
            }
        }
        
        // Create and save a new unique id
        if ( uniqueID == 0 ) {
            let s = MIDIObjectGetIntegerProperty(virtualSourceEndpoint, kMIDIPropertyUniqueID, &uniqueID);
            if(s != noErr){
                let error = "Error \(s) while getting MIDI virtual source ID"
                errors.append(error)
                print(error)
            }
            
            if ( s == noErr ) {
                defaults.set(uniqueID, forKey: "FlutterMIDICommand Saved Virtual Source ID \(deviceName)")
            }
        }
    }
    
    func closeVirtualSource(){
        let s = MIDIEndpointDispose(virtualSourceEndpoint);
        if(s != noErr){
            let error = "Error \(s) while disposing MIDI virtual source."
            errors.append(error)
            print(error)
        }
    }
    
    func initVirtualDestination(){
        
        
        let s = MIDIDestinationCreateWithBlock(midiClient, deviceName as CFString, &virtualDestinationEndpoint) { (packetList, srcConnRefCon) in
            if(self.isConnected){
                self.handlePacketList(packetList, srcConnRefCon: srcConnRefCon)
            }
        }
        
        
        if ( s != noErr ) {
            if(s == -10844){
                let error = "Error while creating virtual MIDI destination. You need to add the key 'UIBackgroundModes' with value 'audio' to your Info.plist file"
                errors.append(error)
                print(error)
            }
            return;
        }
        
        // Attempt to use saved unique ID
        let defaults = UserDefaults.standard
        var uniqueID = Int32(defaults.integer(forKey: "FlutterMIDICommand Saved Virtual Destination ID  \(deviceName)"))
        
        if ( uniqueID != 0 )
        {
            let s = MIDIObjectSetIntegerProperty(virtualDestinationEndpoint, kMIDIPropertyUniqueID, uniqueID)
            if ( s == kMIDIIDNotUnique )
            {
                uniqueID = 0;
            }
        }
        // Save the ID
        if ( uniqueID == 0 ) {
            let s = MIDIObjectGetIntegerProperty(virtualDestinationEndpoint, kMIDIPropertyUniqueID, &uniqueID)
            
            if ( s == noErr ) {
                defaults.set(uniqueID, forKey: "FlutterMIDICommand Saved Virtual Destination ID \(deviceName)")
            }
            else {
                let error = "Error: \(s) while setting unique ID for virtuel endpoint"
                errors.append(error)
                print(error)
            }
        }
    }
    
    func closeVirtualDestination(){
        let s = MIDIEndpointDispose(virtualDestinationEndpoint);
        if(s != 0){
            let error = "Error: \(s) while disposing MIDI endpoint"
            errors.append(error)
            print(error)
        }
    }
}

class ConnectedBLEDevice : ConnectedDevice, CBPeripheralDelegate {
    var peripheral:CBPeripheral
    var characteristic:CBCharacteristic?
    
    
    // BLE MIDI parsing
    enum BLE_HANDLER_STATE
    {
        case HEADER
        case TIMESTAMP
        case STATUS
        case STATUS_RUNNING
        case PARAMS
        case SYSTEM_RT
        case SYSEX
        case SYSEX_END
        case SYSEX_INT
    }
    
    var bleHandlerState = BLE_HANDLER_STATE.HEADER
    
    var sysExBuffer: [UInt8] = []
    var timestamp: UInt64 = 0
    var bleMidiBuffer:[UInt8] = []
    var bleMidiPacketLength:UInt8 = 0
    var bleSysExHasFinished = true
    
    var isBusy = false
    
    var setupStream : StreamHandler?
    var connectResult : FlutterResult?

    // When the connect was requested; drives the reconcile grace windows.
    let connectRequestTime = Date()
    // Per-connect timeout owned by the plugin (Change 4).
    var connectTimeoutTimer : Timer?
    // Plugin callbacks so the device can request its own teardown / completion.
    // Held towards the plugin weakly by the closures the plugin installs.
    var onSetupSucceeded : ((ConnectedBLEDevice) -> Void)?
    var onSetupFailed : ((ConnectedBLEDevice, FlutterError) -> Void)?

    static let midiServiceUUID = CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")
    static let batteryServiceUUID = CBUUID(string: "180F")
    static let batteryLevelUUID = CBUUID(string: "2A19")

    // Last reported charge in percent, nil when the device reports none.
    var batteryLevel : Int?
    var onBatteryLevel : ((ConnectedBLEDevice) -> Void)?

    init(id:String, type:String, streamHandler:StreamHandler, result:FlutterResult?, peripheral:CBPeripheral, ports:[Port]?) {
        self.peripheral = peripheral
        self.connectResult = result
        super.init(id: id, type: type, streamHandler: streamHandler)
    }

    func setupBLE(stream: StreamHandler, onSuccess: @escaping (ConnectedBLEDevice) -> Void, onFailure: @escaping (ConnectedBLEDevice, FlutterError) -> Void) {
        setupStream = stream
        onSetupSucceeded = onSuccess
        onSetupFailed = onFailure
        peripheral.delegate = self
        peripheral.discoverServices([ConnectedBLEDevice.midiServiceUUID, ConnectedBLEDevice.batteryServiceUUID])
    }

    func cancelConnectTimeout() {
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
    }

    override func close() {
        // Only tear down our own state here. The actual connection is cancelled
        // by the plugin via its shared CBCentralManager (in disconnectDevice /
        // handleBLEDeviceRemoval); a freshly constructed CBCentralManager does
        // not own this peripheral's connection and could not cancel it anyway.
        cancelConnectTimeout()
        peripheral.delegate = nil
        characteristic = nil
    }

    override func disconnectInfo() -> [String: String?] {
        return ["id": id, "name": peripheral.name, "type": "BLE"]
    }
    
    override func send(bytes:[UInt8], timestamp: UInt64?) {
//        print("ble send \(id) \(bytes)")
        if (characteristic != nil) {
            
            
            let packetSize = peripheral.maximumWriteValueLength(for:writeType)
//             print("packetSize = \(packetSize)")
            
            var dataBytes = Data(bytes)
            
            if bytes.first == 0xF0 && bytes.last == 0xF7 { //  this is a sysex message, handle carefully
                if bytes.count > packetSize-3 { // Split into multiple messages of 20 bytes total
                    
                    // First packet
                    var packet = dataBytes.subdata(in: 0..<packetSize-2)
                    
//                    print("count \(dataBytes.count)")
                    
                    // Insert header(and empty timstamp high) and timestamp low in front Sysex Start
                    packet.insert(0x80, at: 0)
                    packet.insert(0x80, at: 0)
                    
                    //                        print("packet \(packet)")
                    //                        print("packet \(hexEncodedString(packet))")
                    
                    enqueueMidiData(bytes: packet)
                    
                    dataBytes = dataBytes.advanced(by: packetSize-2)
                    
                    // More packets
                    while dataBytes.count > 0 {
                        
                        print("count \(dataBytes.count)")
                        
                        let pickCount = min(dataBytes.count, packetSize-1)
                        //                            print("pickCount \(pickCount)")
                        packet = dataBytes.subdata(in: 0..<pickCount) // Pick bytes for packet
                        
                        // Insert header
                        packet.insert(0x80, at: 0)
                        
                        if (packet.count < packetSize) { // Last packet
                            // Timestamp before Sysex End byte
                            print("insert end")
                            packet.insert(0x80, at: packet.count-1)
                        }
                        
                        //                            print("packet \(hexEncodedString(packet))")
                        
                        // Wait for buffer to clear
                        enqueueMidiData(bytes: packet)
                        
                        if (dataBytes.count > packetSize-2) {
                            dataBytes = dataBytes.advanced(by: pickCount) // Advance buffer
                        }
                        else {
                            print("done")
                            return
                        }
                    }
                } else {
                    // Insert timestamp low in front of Sysex End-byte
                    dataBytes.insert(0x80, at: bytes.count-1)
                    
                    // Insert header(and empty timstamp high) and timestamp low in front of BLE Midi message
                    dataBytes.insert(0x80, at: 0)
                    dataBytes.insert(0x80, at: 0)
                    
                    enqueueMidiData(bytes: dataBytes)
                }
                return
            }
            
            // In bluetooth MIDI we need to send each midi command separately
            var currentBuffer = Data();
            for i in 0..<dataBytes.count {
                let byte = dataBytes[i]
                
                // Insert header(and empty timstamp high) and timestamp
                // low in front of BLE Midi message
                if((byte & 0x80) != 0){
                    currentBuffer.insert(0x80, at: 0)
                    currentBuffer.insert(0x80, at: 0)
                }
                currentBuffer.append(byte);
                
                // Send each MIDI command separately
                let endReached = i == (dataBytes.count - 1);
                let isCompleteCommand = endReached || (dataBytes[i+1] & 0x80) != 0;
                
                if(isCompleteCommand){
                    enqueueMidiData(bytes: currentBuffer)
                    currentBuffer = Data()
                }
            }
        } else {
            print("No peripheral/characteristic in device")
        }
    }
    
    let writeType = CBCharacteristicWriteType.withoutResponse
    var outboundMessageQueue = [Data]()
    
    func enqueueMidiData(bytes:Data) {
        outboundMessageQueue.append(bytes)
        
        if (peripheral.canSendWriteWithoutResponse && !isBusy){
            dequeueMidiBytes()
        }
    }
    
    func dequeueMidiBytes() {
        if (outboundMessageQueue.isEmpty) {
            print("Can't dequeue empty queue - return")
            isBusy = false
            return
        }
        isBusy = true
        let messageBytes = outboundMessageQueue.removeFirst()
        peripheral.writeValue(messageBytes, for: characteristic!, type: writeType)
    }
    
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        dequeueMidiBytes()
    }
    
    
    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let err = error {
            print("error writing to characteristic \(String(describing: characteristic.properties)): \(err.localizedDescription)")
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        print("perif didDiscoverServices  \(String(describing: peripheral.services))")
        // On error the services array is nil; force-unwrapping would crash before
        // the failure branch could run. Treat error / no services as discovery
        // failure and tear the device down.
        guard error == nil, let services = peripheral.services, services.contains(where: { $0.uuid == ConnectedBLEDevice.midiServiceUUID }) else {
            onSetupFailed?(self, FlutterError(code: "BLEERROR", message: error?.localizedDescription ?? "Did not discover MIDI services", details: id))
            return
        }
        for service:CBService in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        print("perif didDiscoverCharacteristicsFor  \(String(describing: service.characteristics))")
        // The battery level is optional, it must never fail the MIDI setup.
        if service.uuid == ConnectedBLEDevice.batteryServiceUUID {
            if let battery = service.characteristics?.first(where: { $0.uuid == ConnectedBLEDevice.batteryLevelUUID }) {
                peripheral.readValue(for: battery)
                if battery.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: battery)
                }
            }
            return
        }
        guard error == nil, let characteristics = service.characteristics, !characteristics.isEmpty else {
            onSetupFailed?(self, FlutterError(code: "BLEERROR", message: error?.localizedDescription ?? "Did not discover MIDI characteristics", details: id))
            return
        }
        for characteristic:CBCharacteristic in characteristics {
            if characteristic.uuid.uuidString == "7772E5DB-3868-4112-A1A9-F2669D106BF3" {
                self.characteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
                print("set up characteristic for device")
                DispatchQueue.main.async {
                    self.setupStream?.send(data: "deviceConnected")
                }
                onSetupSucceeded?(self)
                return;
            }
        }

        onSetupFailed?(self, FlutterError(code: "BLEERROR", message: "Did not discover MIDI characteristics", details: id))
    }
    
    func createMessageEvent(_ bytes:[UInt8], timestamp:UInt64, peripheral:CBPeripheral) {
        //        print("send rx event \(bytes)")
        let data = Data(bytes: bytes, count: Int(bytes.count))
        DispatchQueue.main.async {
            self.streamHandler.send(data: ["data": data, "timestamp":timestamp, "device":[
                "name" : peripheral.name ?? "-",
                "id":peripheral.identifier.uuidString,
                "type":"BLE"]] as [String:Any])
        }
    }
    
    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        // print("perif didUpdateValueFor  \(String(describing: characteristic))")
        if characteristic.uuid == ConnectedBLEDevice.batteryLevelUUID {
            if let level = characteristic.value?.first.map({ min(Int($0), 100) }), level != batteryLevel {
                batteryLevel = level
                onBatteryLevel?(self)
            }
            return
        }
        if let value = characteristic.value {
            parseBLEPacket(value, peripheral:peripheral)
        }
    }
    
    func parseBLEPacket(_ packet:Data, peripheral:CBPeripheral) -> Void {
        //        print("parse \(packet.map { String(format: "%02hhx ", $0) }.joined())")
        
        if (packet.count > 1)
        {
            // parse BLE message
            bleHandlerState = BLE_HANDLER_STATE.HEADER
            
            let header = packet[0]
            var statusByte:UInt8 = 0
            
            for i in 1...packet.count-1 {
                let midiByte:UInt8 = packet[i]
                //              print ("from bleHandlerState \(bleHandlerState) byte \(midiByte)")
                
                if ((((midiByte & 0x80) == 0x80) && (bleHandlerState != BLE_HANDLER_STATE.TIMESTAMP)) && (bleHandlerState != BLE_HANDLER_STATE.SYSEX_INT)) {
                    if (!bleSysExHasFinished) {
                        //                      print("Set to SYSEX_INT")
                        bleHandlerState = BLE_HANDLER_STATE.SYSEX_INT
                    } else {
                        bleHandlerState = BLE_HANDLER_STATE.TIMESTAMP
                    }
                } else {
                    
                    // State handling
                    switch (bleHandlerState)
                    {
                    case BLE_HANDLER_STATE.HEADER:
                        if (!bleSysExHasFinished)
                        {
                            if ((midiByte & 0x80) == 0x80)
                            { // System messages can interrupt ongoing sysex
                                bleHandlerState = BLE_HANDLER_STATE.SYSEX_INT
                            }
                            else
                            {
                                // Sysex continue
                                //print("sysex continue")
                                bleHandlerState = BLE_HANDLER_STATE.SYSEX
                            }
                        }
                        break
                        
                    case BLE_HANDLER_STATE.TIMESTAMP:
                        if ((midiByte & 0xFF) == 0xF0)
                        { // Sysex start
                            bleSysExHasFinished = false
                            sysExBuffer.removeAll()
                            bleHandlerState = BLE_HANDLER_STATE.SYSEX
                        }
                        else if ((midiByte & 0x80) == 0x80)
                        { // Status/System start
                            bleHandlerState = BLE_HANDLER_STATE.STATUS
                        }
                        else
                        {
                            bleHandlerState = BLE_HANDLER_STATE.STATUS_RUNNING
                        }
                        break
                        
                    case BLE_HANDLER_STATE.STATUS:
                        bleHandlerState = BLE_HANDLER_STATE.PARAMS
                        break
                        
                    case BLE_HANDLER_STATE.STATUS_RUNNING:
                        bleHandlerState = BLE_HANDLER_STATE.PARAMS
                        break;
                        
                    case BLE_HANDLER_STATE.PARAMS: // After params can come TSlow or more params
                        break
                        
                    case BLE_HANDLER_STATE.SYSEX:
                        break
                        
                    case BLE_HANDLER_STATE.SYSEX_INT:
                        if ((midiByte & 0xFF) == 0xF7)
                        { // Sysex end
                            //                        print("sysex end")
                            bleSysExHasFinished = true
                            bleHandlerState = BLE_HANDLER_STATE.SYSEX_END
                        }
                        else
                        {
                            bleHandlerState = BLE_HANDLER_STATE.SYSTEM_RT
                        }
                        break;
                        
                    case BLE_HANDLER_STATE.SYSTEM_RT:
                        if (!bleSysExHasFinished)
                        { // Continue incomplete Sysex
                            bleHandlerState = BLE_HANDLER_STATE.SYSEX
                        }
                        break
                        
                    default:
                        print ("Unhandled state \(bleHandlerState)")
                        break
                    }
                }
                
                //                print ("handle \(bleHandlerState) - \(midiByte) [\(String(format:"%02X", midiByte))]")
                
                // Data handling
                switch (bleHandlerState)
                {
                case BLE_HANDLER_STATE.TIMESTAMP:
                    //                print ("set timestamp")
                    let tsHigh = header & 0x3f
                    let tsLow = midiByte & 0x7f
                    timestamp = UInt64(tsHigh) << 7 | UInt64(tsLow)
                    //                print ("timestamp is \(timestamp)")
                    break
                    
                case BLE_HANDLER_STATE.STATUS:
                    
                    bleMidiPacketLength = lengthOfMessageType(midiByte)
                    //                print("message length \(bleMidiPacketLength)")
                    bleMidiBuffer.removeAll()
                    bleMidiBuffer.append(midiByte)
                    
                    if bleMidiPacketLength == 1 {
                        createMessageEvent(bleMidiBuffer, timestamp: timestamp, peripheral:peripheral) // TODO Add timestamp
                    } else {
                        //                    print ("set status")
                        statusByte = midiByte
                    }
                    break
                    
                case BLE_HANDLER_STATE.STATUS_RUNNING:
                    //                print("set running status")
                    // Only apply running status when a valid status byte was
                    // previously established. Without it (e.g. the stream started
                    // mid-message) the stray data byte would build a bogus message
                    // on a zero status byte, so drop it instead.
                    if (statusByte & 0x80 == 0x80) {
                        bleMidiPacketLength = lengthOfMessageType(statusByte)
                        bleMidiBuffer.removeAll()
                        bleMidiBuffer.append(statusByte)
                        bleMidiBuffer.append(midiByte)

                        if bleMidiPacketLength == 2 {
                            createMessageEvent(bleMidiBuffer, timestamp: timestamp, peripheral:peripheral)
                        }
                    }
                    break
                    
                case BLE_HANDLER_STATE.PARAMS:
                    //                print ("add param \(midiByte)")
                    bleMidiBuffer.append(midiByte)
                    
                    if bleMidiPacketLength == bleMidiBuffer.count {
                        createMessageEvent(bleMidiBuffer, timestamp: timestamp, peripheral:peripheral)
                        bleMidiBuffer.removeLast(Int(bleMidiPacketLength)-1) // Remove all but status, which might be used for running msgs
                    }
                    break
                    
                case BLE_HANDLER_STATE.SYSTEM_RT:
                    //                print("handle RT")
                    createMessageEvent([midiByte], timestamp: timestamp, peripheral:peripheral)
                    break
                    
                case BLE_HANDLER_STATE.SYSEX:
                    //                print("add sysex")
                    sysExBuffer.append(midiByte)
                    break
                    
                case BLE_HANDLER_STATE.SYSEX_INT:
                    //                print("sysex int")
                    break
                    
                case BLE_HANDLER_STATE.SYSEX_END:
                    //                print("finalize sysex")
                    sysExBuffer.append(midiByte)
                    createMessageEvent(sysExBuffer, timestamp: timestamp, peripheral:peripheral)
                    break
                    
                default:
                    print ("Unhandled state (data) \(bleHandlerState)")
                    break
                }
            }
        }
    }
    
    func lengthOfMessageType(_ type:UInt8) -> UInt8 {
        let midiType:UInt8 = type & 0xF0
        
        switch (type) {
        case 0xF6, 0xF8, 0xFA, 0xFB, 0xFC, 0xFF, 0xFE:
            return 1
        case 0xF1, 0xF3:
            return 2
        case 0xF2:
            return 3
        default:
            break
        }
        
        switch (midiType) {
        case 0xC0, 0xD0:
            return 2
        case 0x80, 0x90, 0xA0, 0xB0, 0xE0:
            return 3
        default:
            break
        }
        return 0
    }
    
}
