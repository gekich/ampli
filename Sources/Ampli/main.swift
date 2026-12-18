// Ampli: shows the battery charge of Logitech devices in the menu bar.
//
// Devices are found, not configured. Each is read the cheapest way it allows:
// - Bluetooth devices: macOS already knows the charge of some of them; read it from
//   `system_profiler SPBluetoothDataType -json`. (Their HID++ collection is part of the
//   keyboard or mouse HID device, which needs the Input Monitoring permission to open.)
// - Devices on a Logitech USB receiver (Unifying, Bolt, LIGHTSPEED): Logitech HID++ 2.0
//   through the receiver. Each device reports which features it has, so any device with a
//   battery feature works without being listed here.
// - Headsets that don't speak HID++: listed by USB product ID with their own protocol.
//
// None of this needs a macOS permission prompt: only vendor-defined HID collections are
// opened, not keyboard or mouse input.

import AppKit
import IOKit.hid
import IOKit.ps
import ServiceManagement

struct Reading {
    let percent: Int
    let charging: Bool
    var text: String { "\(percent)%" + (charging ? "⚡" : "") }
}

struct Device {
    let name: String
    let symbol: String
    let reading: Reading
}

/// SF Symbol for a device kind, as Bluetooth's `device_minorType` names it.
func symbol(kind: String?) -> String {
    switch kind {
    case "Keyboard": "keyboard"
    case "Mouse": "computermouse"
    case "Headset", "Headphones": "headphones"
    default: "dot.radiowaves.left.and.right"
    }
}

// MARK: - HID request/response

/// One opened Logitech USB HID device. Input reports are collected by a callback on the
/// run loop of the thread that calls `transact`.
final class HIDDevice {
    private let device: IOHIDDevice
    // IOKit writes every later input report into this buffer, so it must stay valid (and
    // at one address) for the device's whole life: a Swift array passed as `&array` is not.
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var reports: [[UInt8]] = []
    var name: String { IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Logitech device" }

    /// Opens every Logitech device that matches `matching` (IOHIDManager matching keys), except
    /// keyboards and mice (primary usage page Generic Desktop): opening those needs the Input
    /// Monitoring permission.
    static func all(matching: [String: Int]) -> [HIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerSetDeviceMatching(manager, matching.merging([kIOHIDVendorIDKey: 0x046d]) { $1 } as CFDictionary)
        return ((IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? [])
            .filter { IOHIDDeviceGetProperty($0, kIOHIDPrimaryUsagePageKey as CFString) as? Int != kHIDPage_GenericDesktop }
            .compactMap(HIDDevice.init)
    }

    private init?(_ device: IOHIDDevice) {
        guard IOHIDDeviceOpen(device, 0) == kIOReturnSuccess else { return nil }
        self.device = device
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { context, _, _, _, _, report, length in
            let me = Unmanaged<HIDDevice>.fromOpaque(context!).takeUnretainedValue()
            me.reports.append(Array(UnsafeBufferPointer(start: report, count: length)))
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    deinit {
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(device, 0)
        buffer.deallocate()
    }

    /// Sends `request` as an output report (its first byte is the report ID) and returns the
    /// first input report accepted by `match`, or nil if none arrives within `timeout` seconds.
    func transact(_ request: [UInt8], timeout: TimeInterval = 1, match: ([UInt8]) -> Bool) -> [UInt8]? {
        reports.removeAll()
        guard IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(request[0]), request, request.count) == kIOReturnSuccess
        else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
            if let reply = reports.first(where: match) { return reply }
        }
        return nil
    }
}

// MARK: - Bluetooth

func readBluetooth() -> [Device] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
    process.arguments = ["SPBluetoothDataType", "-json"]
    let pipe = Pipe()
    process.standardOutput = pipe
    guard (try? process.run()) != nil else { return [] }
    // A hung system_profiler would block every later refresh; it normally takes ~0.1 s.
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if process.isRunning { process.terminate() } }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    // {"SPBluetoothDataType": [{"device_connected": [{"<device name>": {"device_vendorID": "0x046D",
    //   "device_minorType": "Keyboard", "device_batteryLevelMain": "100%", ...}}]}]}
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let controller = (json["SPBluetoothDataType"] as? [[String: Any]])?.first,
          let connected = controller["device_connected"] as? [[String: [String: Any]]] else { return [] }
    return connected.flatMap { $0 }.compactMap { name, info in
        guard info["device_vendorID"] as? String == "0x046D",
              let level = (info["device_batteryLevelMain"] as? String)?.dropLast(), let percent = Int(level) else { return nil }
        return Device(name: name, symbol: symbol(kind: info["device_minorType"] as? String),
                      reading: Reading(percent: percent, charging: false))
    }
}

// MARK: - HID++ 2.0 through a USB receiver

/// Every device paired with every Logitech receiver that has a battery feature and is on.
func readReceivers() -> [Device] {
    // The receiver's HID++ collection: primary usage page 0xFF00 (not a keyboard or mouse
    // collection, which would need Input Monitoring), usage 2 = long HID++ reports.
    HIDDevice.all(matching: [kIOHIDPrimaryUsagePageKey: 0xff00, kIOHIDDeviceUsagePageKey: 0xff00, kIOHIDDeviceUsageKey: 2])
        .flatMap { receiver in (1...6).compactMap { readHIDPP(receiver, index: $0) } }
}

/// Reads the device at `index` (1–6) of `receiver`, or nil if the slot is empty, the
/// device is off, or it has no battery feature.
func readHIDPP(_ receiver: HIDDevice, index: UInt8) -> Device? {
    // Long HID++ message: report 0x11, 20 bytes:
    // [0x11, device index, feature index, function << 4 | software ID, params...].
    // Each request gets the next software ID (1–15): a sleeping device can answer a request
    // after Ampli has given up on it, and two getFeature replies differ only in that ID.
    var softwareID: UInt8 = 0
    func call(_ feature: UInt8, _ function: UInt8, _ params: [UInt8] = []) -> [UInt8]? {
        softwareID = softwareID % 15 + 1
        var message = [UInt8](repeating: 0, count: 20)
        message[0] = 0x11; message[1] = index; message[2] = feature; message[3] = function << 4 | softwareID
        message.replaceSubrange(4..<4 + params.count, with: params)
        // A reply echoes feature index and function. An error carries 0xFF (HID++ 2.0, from
        // the device) or 0x8F (HID++ 1.0, from the receiver: empty slot, device off) there,
        // followed by the feature index and function; matching it ends the wait at once.
        // A device that was asleep can take over a second to answer its first request.
        let reply = receiver.transact(message, timeout: 3) { r in
            r.count >= 7 && r[1] == index && (r[2] == feature && r[3] == message[3] || [0xff, 0x8f].contains(r[2]) && r[3] == feature && r[4] == message[3])
        }
        return reply?[2] == feature ? reply : nil
    }
    /// Root feature (index 0), function 0 getFeature(id) -> the feature's index, 0 if absent.
    func feature(_ id: UInt16) -> UInt8? {
        call(0, 0, [UInt8(id >> 8), UInt8(id & 0xff)]).flatMap { $0[4] == 0 ? nil : $0[4] }
    }

    let reading: Reading
    if let unified = feature(0x1004), let status = call(unified, 1) {
        // Unified Battery get_status -> [charge %, level flags, charging status: 0 discharging,
        // 1 charging, 2 charging slowly, 3 full, 4 charging error].
        reading = Reading(percent: Int(status[4]), charging: [1, 2].contains(status[6]))
    } else if let battery = feature(0x1000), let status = call(battery, 0) {
        // Battery Status (older devices) GetBatteryLevelStatus -> [charge %, next level,
        // status: 0 discharging, 1 charging, 2 almost full, 3 full, 4 charging slowly, 5+ errors].
        reading = Reading(percent: Int(status[4]), charging: [1, 2, 4].contains(status[6]))
    } else {
        return nil
    }

    // Device Name & Type: function 0 -> name length, 1 (offset) -> up to 16 name bytes,
    // 2 -> type (0 keyboard, 2 numpad, 3 mouse, 4 trackpad, 5 trackball, 8 headset).
    var name: [UInt8] = [], kind: String?
    if let names = feature(0x0005), let length = call(names, 0).map({ Int($0[4]) }) {
        while name.count < length, let part = call(names, 1, [UInt8(name.count)]) {
            name += part[4..<4 + min(16, length - name.count)]
        }
        kind = call(names, 2).flatMap { [0: "Keyboard", 2: "Keyboard", 3: "Mouse", 4: "Mouse", 5: "Mouse", 8: "Headset"][$0[4]] }
    }
    return Device(name: name.isEmpty ? "Logitech device" : String(decoding: name, as: UTF8.self), symbol: symbol(kind: kind), reading: reading)
}

// MARK: - Headsets

// Headsets come with their own dongles, which are not HID++ receivers. Their protocols and
// product IDs are from HeadsetControl (github.com/Sapd/HeadsetControl, lib/devices/logitech_*.hpp
// and lib/devices/protocols/), which verified them on the real headsets.

func readHeadsets() -> [Device] {
    let centurion = centurionHeadsets.flatMap { id, prefix in
        HIDDevice.all(matching: [kIOHIDProductIDKey: id, kIOHIDDeviceUsagePageKey: 0xffa0]).compactMap { readCenturion($0, prefix: prefix) }
    }
    let voltage = voltageHeadsets.flatMap { id, model in
        // The first of the dongle's HID devices that answers HID++.
        HIDDevice.all(matching: [kIOHIDProductIDKey: id]).lazy.compactMap { readVoltage($0, model) }.first.map { [$0] } ?? []
    }
    return centurion + voltage
}

/// Centurion, Logitech's newer headset protocol, by USB product ID: the bytes every frame
/// starts with (the report ID, then for some models a fixed second byte).
let centurionHeadsets: [Int: [UInt8]] = [
    0x0af7: [0x51],         // PRO X 2 LIGHTSPEED
    0x0b45: [0x50, 0x23],   // PRO X 3 LIGHTSPEED
    0x0b18: [0x50, 0x23],   // G522 LIGHTSPEED
    0x0b35: [0x50, 0x23],   // ASTRO A20 X, wireless
    0x0b2e: [0x50, 0x23],   // ASTRO A20 X, USB wired mode
]

/// A Centurion frame is 64 bytes: prefix, length (payload + 1), flags (0), payload. Like HID++
/// 2.0, each device lists its features: Root (index 0) function 0 getFeature(id) -> [index].
/// The dongle has a bridge feature (0x0003) that relays requests to the headset, where the
/// battery feature (0x0104) lives; without a bridge (the A20 X wired) it answers directly.
func readCenturion(_ headset: HIDDevice, prefix: [UInt8]) -> Device? {
    // Each request gets the next software ID (1–15), so a late reply to an earlier request
    // is never taken for the answer to a later one.
    var softwareID: UInt8 = 0
    func nextSoftwareID() -> UInt8 {
        softwareID = softwareID % 15 + 1
        return softwareID
    }
    func payload(_ frame: [UInt8]) -> [UInt8]? {
        let start = prefix.count + 2
        guard frame.count > start, Array(frame.prefix(prefix.count)) == prefix else { return nil }
        let end = start + Int(frame[prefix.count]) - 1
        return end <= frame.count ? Array(frame[start..<end]) : nil
    }
    func send(_ request: [UInt8], match: @escaping ([UInt8]) -> Bool) -> [UInt8]? {
        let frame = prefix + [UInt8(request.count + 1), 0] + request
        return headset.transact(frame + [UInt8](repeating: 0, count: 64 - frame.count)) { payload($0).map(match) ?? false }.flatMap(payload)
    }
    /// A request to the dongle: [index, function << 4 | software ID, params], answered with the
    /// same two bytes and the result, or with an error [0xFF, index, ...].
    func direct(_ index: UInt8, _ function: UInt8, _ params: [UInt8] = []) -> [UInt8]? {
        let fn = function << 4 | nextSoftwareID()
        let reply = send([index, fn] + params) { $0.count >= 2 && ($0[0] == index && $0[1] == fn || $0[0] == 0xff && $0[1] == index) }
        return reply?[0] == index ? Array(reply!.dropFirst(2)) : nil
    }
    /// A request to the headset through the bridge (function 1, message size, message). The
    /// bridge acknowledges with its software ID, then relays the reply with software ID 0:
    /// [bridge, 0x10, size, size, 0, index, function, result...], 0xFF in place of the index if
    /// the headset rejected it. For an off headset the bridge rejects the request at once
    /// ([0xFF, bridge, ...]) or acknowledges it and sends nothing more.
    func bridged(_ bridge: UInt8, _ index: UInt8, _ function: UInt8, _ params: [UInt8] = []) -> [UInt8]? {
        let fn = function << 4 | nextSoftwareID()
        let message = [0, index, fn] + params
        let reply = send([bridge, 0x10 | softwareID, 0, UInt8(message.count)] + message) { r in
            r.count >= 2 && r[0] == 0xff && r[1] == bridge
                || r.count >= 7 && r[0] == bridge && r[1] == 0x10 && r[4] == 0 && (r[5] == index && r[6] == fn || r[5] == 0xff && r[6] == index)
        }
        return reply?[0] == bridge && reply?[5] == index ? Array(reply!.dropFirst(7)) : nil
    }

    let status: [UInt8]?
    if let bridge = direct(0, 0, [0x00, 0x03])?.first, bridge != 0 {
        guard let battery = bridged(bridge, 0, 0, [0x01, 0x04])?.first, battery != 0 else { return nil }
        status = bridged(bridge, battery, 0)
    } else if let battery = direct(0, 0, [0x01, 0x04])?.first, battery != 0 {
        status = direct(battery, 0)
    } else {
        return nil
    }
    // Battery function 0 -> [charge %, ?, state: 1 or 2 = charging].
    guard let status, status.count >= 3, status[0] <= 100 else { return nil }
    return Device(name: headset.name, symbol: "headphones", reading: Reading(percent: Int(status[0]), charging: [1, 2].contains(status[2])))
}

/// Older G headsets speak HID++ 2.0 on their own dongle (device index 0xFF) and report the
/// battery voltage, which a discharge curve turns into a charge.
struct VoltageModel {
    /// Feature index and function | software ID of the battery request on this model.
    let request: [UInt8]
    /// (charge %, millivolts), from full to empty.
    let curve: [(percent: Int, millivolts: Int)]
}

let g533 = VoltageModel(request: [0x07, 0x01], curve: [(100, 4200), (50, 3850), (30, 3790), (20, 3750), (5, 3680), (0, 3330)])
let g535 = VoltageModel(request: [0x05, 0x0d], curve: [(100, 4175), (50, 3817), (30, 3766), (20, 3730), (5, 3664), (0, 3310)])
let g633 = VoltageModel(request: [0x08, 0x0a], curve: [(100, 4100), (80, 3950), (60, 3850), (40, 3750), (20, 3650), (10, 3500), (5, 3300), (0, 3150)])
let gPro = VoltageModel(request: [0x06, 0x0d], curve: [(100, 4150), (50, 3830), (30, 3780), (20, 3740), (5, 3670), (0, 3320)])

/// Voltage headsets by USB product ID.
let voltageHeadsets: [Int: VoltageModel] = [
    0x0a66: g533,
    0x0ac4: g535,
    0x0a5c: g633, 0x0a89: g633, 0x0a5b: g633, 0x0a87: g633, 0x0ab5: g633, 0x0afe: g633,  // G633, G635, G933, G935, G733 (2)
    0x0aa7: gPro, 0x0aaa: gPro, 0x0aba: gPro, 0x0afb: gPro, 0x0afc: gPro,                // G PRO, PRO X (2), PRO X 2 (2)
]

/// Reply: [0x11, 0xFF, feature index, function, millivolts (2 bytes), state: 3 = charging],
/// or [0x11, 0xFF, 0xFF, ...] while the headset is off.
func readVoltage(_ dongle: HIDDevice, _ model: VoltageModel) -> Device? {
    var request = [UInt8](repeating: 0, count: 20)
    request[0] = 0x11; request[1] = 0xff
    request.replaceSubrange(2..<4, with: model.request)
    guard let reply = dongle.transact(request, match: { $0.count >= 7 && $0[0] == 0x11 && $0[1] == 0xff && ($0[2] == model.request[0] && $0[3] == model.request[1] || $0[2] == 0xff) }),
          reply[2] != 0xff else { return nil }
    let millivolts = Int(reply[4]) << 8 | Int(reply[5])
    // Below the curve: not a real reading.
    guard let empty = model.curve.last, millivolts >= empty.millivolts else { return nil }
    // Linear between the two points of the curve around the reading. A plain loop: the
    // same computation as one zip/first/map chain took Xcode 26.6's type checker too long.
    var percent = 0
    for (high, low) in zip(model.curve, model.curve.dropFirst()) where millivolts >= low.millivolts {
        let span = high.millivolts - low.millivolts
        percent = min(100, low.percent + (high.percent - low.percent) * (millivolts - low.millivolts) / span)
        break
    }
    return Device(name: dongle.name, symbol: "headphones", reading: Reading(percent: percent, charging: reply[6] == 3))
}

// MARK: - Batteries widget

// macOS's Batteries widget lists the system's accessory power sources (`pmset -g accps`),
// and any process may add its own. These functions are exported by IOKit but missing from
// its public headers; a source lives until it is released or its process exits.
@_silgen_name("IOPSCreatePowerSource") private func IOPSCreatePowerSource(_ source: UnsafeMutablePointer<OpaquePointer?>) -> IOReturn
@_silgen_name("IOPSSetPowerSourceDetails") private func IOPSSetPowerSourceDetails(_ source: OpaquePointer, _ details: CFDictionary) -> IOReturn
@_silgen_name("IOPSReleasePowerSource") private func IOPSReleasePowerSource(_ source: OpaquePointer) -> IOReturn

/// Ampli's devices in the Batteries widget, one power source per device name.
final class BatteriesWidget {
    private var sources: [String: OpaquePointer] = [:]

    /// Shows exactly `devices`: a device no longer among them is removed from the widget.
    func show(_ devices: [Device]) {
        for (name, source) in sources where !devices.contains(where: { $0.name == name }) {
            _ = IOPSReleasePowerSource(source)
            sources[name] = nil
        }
        for device in devices {
            if sources[device.name] == nil {
                var source: OpaquePointer?
                guard IOPSCreatePowerSource(&source) == kIOReturnSuccess, let source else { continue }
                sources[device.name] = source
            }
            let details: [String: Any] = [
                kIOPSNameKey: device.name, kIOPSTypeKey: "Accessory Source", kIOPSTransportTypeKey: kIOPSUSBTransportType,
                kIOPSIsPresentKey: true, kIOPSCurrentCapacityKey: device.reading.percent, kIOPSMaxCapacityKey: 100,
                kIOPSIsChargingKey: device.reading.charging,
                kIOPSPowerSourceStateKey: device.reading.charging ? kIOPSACPowerValue : kIOPSBatteryPowerValue,
                // The widget's icon: a keyboard, mouse or headphones; a plug for any other category or none.
                "Accessory Category": ["keyboard": "Keyboard", "computermouse": "Mouse", "headphones": "Headset"][device.symbol] ?? "",
            ]
            _ = IOPSSetPowerSourceDetails(sources[device.name]!, details as CFDictionary)
        }
    }
}

// MARK: - Menu bar

/// The menu-bar title: the device's SF Symbol, its charge in digits (no "%") and, while
/// charging, a small bolt. Drawn as one template image so macOS tints it for light and dark
/// menu bars.
func barImage(symbol: String, reading: Reading) -> NSImage {
    func sfSymbol(_ name: String, _ size: CGFloat) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))!
    }
    let icon = sfSymbol(symbol, 11)
    let text = NSAttributedString(string: "\(reading.percent)", attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.black])
    let bolt = reading.charging ? sfSymbol("bolt.fill", 8) : nil
    let textX = icon.size.width + 2, boltX = textX + text.size().width + 1
    let size = NSSize(width: boltX + (bolt.map { $0.size.width } ?? 0), height: 18)
    let image = NSImage(size: size, flipped: false) { _ in
        func draw(_ symbol: NSImage, at x: CGFloat) {
            symbol.draw(in: NSRect(origin: NSPoint(x: x, y: (size.height - symbol.size.height) / 2), size: symbol.size))
        }
        draw(icon, at: 0)
        text.draw(at: NSPoint(x: textX, y: (size.height - text.size().height) / 2))
        if let bolt { draw(bolt, at: boltX) }
        return true
    }
    image.isTemplate = true
    return image
}

/// The Refresh row: "Refresh" on the left, how long ago the readings were taken on the right.
/// A plain menu item always closes its menu when chosen; a view-based one does not, so the
/// new readings and time appear in the menu that is already open.
final class RefreshRow: NSView {
    private let label = NSTextField(labelWithString: "Refresh")
    private let age = NSTextField(labelWithString: "")
    private let action: () -> Void

    /// Right-hand text: "…" while refreshing, else "now", seconds in steps of 5 ("15s ago"),
    /// then minutes ("5m ago") and hours ("2h ago").
    func showAge(since date: Date?, refreshing: Bool) {
        let seconds = date.map { Int(Date().timeIntervalSince($0)) } ?? 0
        age.stringValue = refreshing || date == nil ? "…"
            : seconds < 5 ? "now" : seconds < 60 ? "\(seconds / 5 * 5)s ago" : seconds < 3600 ? "\(seconds / 60)m ago" : "\(seconds / 3600)h ago"
        age.sizeToFit()
        age.frame.origin = NSPoint(x: bounds.width - 14 - age.frame.width, y: (bounds.height - age.frame.height) / 2)
    }

    init(action: @escaping () -> Void) {
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        label.font = .menuFont(ofSize: 0)
        label.frame.origin = NSPoint(x: 14, y: (22 - label.fittingSize.height) / 2)
        label.sizeToFit()
        addSubview(label)
        age.font = .menuFont(ofSize: 0)
        age.autoresizingMask = .minXMargin
        addSubview(age)
        autoresizingMask = .width
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseUp(with event: NSEvent) { action() }

    // The menu redraws view-based items when their highlight changes.
    override func draw(_ dirtyRect: NSRect) {
        let highlighted = enclosingMenuItem?.isHighlighted == true
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        label.textColor = highlighted ? .white : .labelColor
        age.textColor = highlighted ? .white : .secondaryLabelColor
    }
}

/// The Launch at Login row: a switch on the right, like the toggles in macOS's own menus.
/// View-based like the Refresh row, so toggling keeps the menu open. Clicking anywhere on the
/// row flips the switch.
///
/// The switch is drawn here, not an NSSwitch: NSSwitch shows "on" in the accent colour only
/// in the key window, and a menu's window isn't key until it is clicked, so an "on" switch
/// showed grey whenever the menu opened.
final class SwitchRow: NSView {
    /// Gets the requested state, returns the state actually reached (shown by the switch).
    private let action: (Bool) -> Bool
    var isOn = false {
        didSet {
            needsDisplay = true
            setAccessibilityValue(isOn)
        }
    }

    init(title: String, action: @escaping (Bool) -> Bool) {
        self.action = action
        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        label.sizeToFit()
        // Wide enough for the title, a gap and the switch; the menu widens the row further to fit.
        super.init(frame: NSRect(x: 0, y: 0, width: max(200, 14 + label.frame.width + 16 + 43), height: 24))
        label.frame.origin = NSPoint(x: 14, y: (24 - label.frame.height) / 2)
        addSubview(label)
        autoresizingMask = .width
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseUp(with event: NSEvent) { isOn = action(!isOn) }
    override func accessibilityPerformPress() -> Bool {
        isOn = action(!isOn)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: bounds.width - 17 - 26, y: (bounds.height - 15) / 2, width: 26, height: 15)
        (isOn ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setFill()
        NSBezierPath(roundedRect: track, xRadius: 7.5, yRadius: 7.5).fill()
        let knob = NSRect(x: isOn ? track.maxX - 14 : track.minX + 1, y: track.minY + 1, width: 13, height: 13)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 1
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    // Menu items are only ever added and retitled, never rebuilt: rebuilding the items of an
    // open menu leaves it with stale empty space at the bottom.
    private var rows: [NSMenuItem] = []
    /// Every device seen since launch, in the order first seen: one that disappears stays
    /// listed as "not connected" instead of vanishing from the menu.
    private var known: [String] = []
    private lazy var refreshRow = RefreshRow { [weak self] in self?.refresh() }
    /// Off by default: the app never adds itself to the login items unasked.
    private let loginRow = SwitchRow(title: "Launch at Login") { on in
        let service = SMAppService.mainApp
        try? on ? service.register() : service.unregister()
        return service.status == .enabled
    }
    private let widget = BatteriesWidget()
    /// The devices the widget gets: those not on Bluetooth, which macOS lists there itself.
    private var widgetDevices: [Device] = []
    /// Off by default, like Launch at Login; remembered between launches.
    private lazy var widgetRow = SwitchRow(title: "Show in Batteries Widget") { [weak self] on in
        UserDefaults.standard.set(on, forKey: "showInBatteriesWidget")
        self?.widget.show(on ? self?.widgetDevices ?? [] : [])
        return on
    }
    private var updatedAt: Date?
    private var refreshing = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.title = "…"
        menu.addItem(.separator())
        // The action is never called (the view handles clicks), but without one the item is
        // disabled, and a disabled item is never highlighted.
        let refreshItem = NSMenuItem(title: "", action: #selector(ignore), keyEquivalent: "")
        refreshItem.target = self
        refreshItem.view = refreshRow
        menu.addItem(refreshItem)
        let loginItem = NSMenuItem(title: "", action: #selector(ignore), keyEquivalent: "")
        loginItem.target = self
        loginItem.view = loginRow
        menu.addItem(loginItem)
        let widgetItem = NSMenuItem(title: "", action: #selector(ignore), keyEquivalent: "")
        widgetItem.target = self
        widgetItem.view = widgetRow
        widgetRow.isOn = UserDefaults.standard.bool(forKey: "showInBatteriesWidget")
        menu.addItem(widgetItem)
        menu.addItem(.separator())
        let about = NSMenuItem(title: "About Ampli", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        item.menu = menu
        refresh()
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.refresh() }
        // Keeps the age text ticking while the menu is open: .common includes the run-loop mode
        // a menu runs in, where default-mode timers are paused.
        RunLoop.main.add(Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, !refreshing else { return }
            refreshRow.showAge(since: updatedAt, refreshing: false)
        }, forMode: .common)
    }

    /// Opening the menu also refreshes, so the numbers in it are at most a second old.
    /// The Launch at Login switch is read each time too: it can be switched off in System
    /// Settings → General → Login Items.
    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        loginRow.isOn = SMAppService.mainApp.status == .enabled
    }


    @objc private func ignore() {}

    /// The standard About panel: icon, name and version from Info.plist (a release build gets
    /// its version from the release tag), plus these credits. A menu-bar-only app must activate itself, or the panel opens behind.
    @objc private func showAbout() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        let credits = NSMutableAttributedString(string: "Battery charge of Logitech devices\nin the menu bar.\n", attributes: style)
        credits.append(NSAttributedString(string: "github.com/gekich/ampli", attributes: style.merging([.link: URL(string: "https://github.com/gekich/ampli")!]) { $1 }))
        credits.append(NSAttributedString(string: "\n\nNot affiliated with or endorsed by Logitech.", attributes: style.merging([.foregroundColor: NSColor.secondaryLabelColor]) { $1 }))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        refreshRow.showAge(since: updatedAt, refreshing: true)
        // HID reads block for up to a second each while their run loop spins: keep them off
        // the main thread.
        Thread.detachNewThread {
            let bluetooth = readBluetooth(), others = readReceivers() + readHeadsets()
            DispatchQueue.main.async {
                self.refreshing = false
                self.show(bluetooth + others)
                self.widgetDevices = others
                if self.widgetRow.isOn { self.widget.show(others) }
            }
        }
    }

    private func show(_ devices: [Device]) {
        // The menu-bar title is only the most discharged device: the one to charge next.
        if let lowest = devices.min(by: { $0.reading.percent < $1.reading.percent }) {
            item.button?.title = ""
            item.button?.image = barImage(symbol: lowest.symbol, reading: lowest.reading)
        } else {
            item.button?.image = nil
            item.button?.title = "–"
        }
        for device in devices where !known.contains(device.name) {
            known.append(device.name)
            // Device rows get a do-nothing action: an item without one is drawn greyed out.
            let row = NSMenuItem(title: "", action: #selector(ignore), keyEquivalent: "")
            row.target = self
            row.image = NSImage(systemSymbolName: device.symbol, accessibilityDescription: nil)
            menu.insertItem(row, at: rows.count)
            rows.append(row)
        }
        for (row, name) in zip(rows, known) {
            row.title = "\(name): \(devices.first { $0.name == name }?.reading.text ?? "not connected")"
        }
        updatedAt = Date()
        refreshRow.showAge(since: updatedAt, refreshing: false)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
