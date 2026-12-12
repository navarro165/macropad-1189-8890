//
//  macropad.swift — configure a generic 6-key + 1-knob USB macropad
//  (CH552-based "MINI KeyBoard", USB vendor 0x1189, product 0x8890).
//
//  Wire protocol: every packet is exactly 64 bytes (the bytes listed below,
//  then zero-padded), sent one at a time to the interrupt OUT endpoint 0x02
//  of USB interface 1, with a ~1 second timeout per packet.
//    init:      64 zero bytes (once, before anything else)
//    START:     03 FE LW 01 01                       LW = layer + 1
//    keyboard:  03 KEYID (LW<<4|01) N i MOD CODE      N = chord count,
//               one packet per i = 0..N (i=0 is the empty packet) 
//    media:     03 KEYID (LW<<4|02) CODE_LO CODE_HI  (16-bit consumer usage, LE)
//    FINISH:    03 AA AA
//    LED:       03 A1 01, then 03 B0 18 MODE, then 03 AA A1 (after init)
//  Key ids: key1..key6 = 0x01..0x06, knob-ccw = 0x0D, knob-press = 0x0E,
//  knob-cw = 0x0F. Interfaces 0/2/3 are the live keyboard/consumer/mouse HID
//  interfaces and are never opened.
//
//  Commands: list | dry-run <config> | self-test | upload <config> | led <mode> | reset
//  Only upload and led write to the device; list opens interface 1 to read its
//  descriptors and sends nothing; reset asks macOS to re-enumerate the keypad and
//  sends nothing on interface 1; dry-run and self-test never touch it.
//

import Foundation
import IOKit
import IOUSBHost

let VID = 0x1189
let PID = 0x8890
let PACKET_SIZE = 64
let ENDPOINT_OUT = 0x02       // interrupt OUT endpoint of interface 1
let INTERFACE_NUMBER = 1
let TRANSFER_TIMEOUT: TimeInterval = 1.0

// MARK: - Name tables (all lookups are case-insensitive)

var keyCodes: [String: UInt8] = {
    var t: [String: UInt8] = [:]
    for (i, c) in "abcdefghijklmnopqrstuvwxyz".utf8.enumerated() {
        t[String(UnicodeScalar(c))] = UInt8(0x04 + i)          // a..z = 0x04..0x1D
    }
    for d in 1...9 { t[String(d)] = UInt8(0x1D + d) }          // 1..9 = 0x1E..0x26
    t["0"] = 0x27
    let named: [String: UInt8] = ["enter": 0x28, "esc": 0x29, "backspace": 0x2A, "tab": 0x2B, "space": 0x2C,
                 "minus": 0x2D, "equal": 0x2E, "leftbracket": 0x2F, "rightbracket": 0x30,
                 "backslash": 0x31, "semicolon": 0x33, "quote": 0x34, "grave": 0x35,
                 "comma": 0x36, "dot": 0x37, "slash": 0x38, "home": 0x4A, "pageup": 0x4B,
                 "delete": 0x4C, "end": 0x4D, "pagedown": 0x4E, "right": 0x4F, "left": 0x50,
                 "down": 0x51, "up": 0x52]
    for (k, v) in named { t[k] = v }
    for i in 1...12 { t["f\(i)"] = UInt8(0x39 + i) }           // f1..f12 = 0x3A..0x45
    for i in 13...24 { t["f\(i)"] = UInt8(0x68 - 13 + i) }     // f13..f24 = 0x68..0x73
    return t
}()

let modBits: [String: UInt8] = ["ctrl": 0x01, "shift": 0x02, "alt": 0x04, "opt": 0x04,
                                "cmd": 0x08, "gui": 0x08, "rctrl": 0x10, "rshift": 0x20,
                                "ralt": 0x40, "ropt": 0x40, "rcmd": 0x80, "rgui": 0x80]

let mediaCodes: [String: UInt16] = ["next": 0xB5, "prev": 0xB6, "stop": 0xB7, "play": 0xCD,
                                    "mute": 0xE2, "volup": 0xE9, "voldown": 0xEA,
                                    "brightnessup": 0x6F, "brightnessdown": 0x70]

let targetIDs: [String: UInt8] = ["key1": 0x01, "key2": 0x02, "key3": 0x03, "key4": 0x04,
                                 "key5": 0x05, "key6": 0x06,
                                 "knob-ccw": 0x0D, "knob-press": 0x0E, "knob-cw": 0x0F]

// MARK: - Errors

enum MacropadError: Error, CustomStringConvertible {
    case config(line: Int, message: String)
    case plain(String)

    var description: String {
        switch self {
        case .config(let line, let message): return "line \(line): \(message)"
        case .plain(let message): return message
        }
    }
}

// MARK: - Config parsing
//
//  One binding per line:  layer <0-2> <target> = key <mods+key> | keys <c>[, <c>]... | media <name>
//  '#' starts a comment; blank lines are ignored.

struct Chord {
    var mod: UInt8
    var code: UInt8
}

enum Action {
    case keys([Chord])
    case media(UInt16)
}

struct Binding {
    var layer: Int
    var targetID: UInt8
    var targetName: String
    var spec: String    // right-hand side, for display
    var action: Action
}

func parseChord(_ text: Substring, line: Int) throws -> Chord {
    let parts = text.split(separator: "+", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    guard let keyName = parts.last, !keyName.isEmpty else {
        throw MacropadError.config(line: line, message: "empty chord")
    }
    guard let code = keyCodes[keyName] else {
        throw MacropadError.config(line: line, message: "unknown key name '\(keyName)'")
    }
    var mod: UInt8 = 0
    for m in parts.dropLast() {
        guard let bit = modBits[m] else {
            throw MacropadError.config(line: line, message: "unknown modifier '\(m)'")
        }
        mod |= bit
    }
    return Chord(mod: mod, code: code)
}

func parseConfig(_ text: String) throws -> [Binding] {
    var bindings: [Binding] = []
    // Split on \n only and drop a trailing \r, so CRLF files keep correct line numbers.
    for (i, rawLine) in text.components(separatedBy: "\n").enumerated() {
        let lineNo = i + 1
        var line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if let comment = line.firstIndex(of: "#") { line = String(line[..<comment]) }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { continue }

        guard let eq = trimmed.firstIndex(of: "=") else {
            throw MacropadError.config(line: lineNo, message: "expected 'layer <0-2> <target> = <binding>'")
        }
        let left = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
        let right = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)

        let fields = left.split(separator: " ").map(String.init)
        guard fields.count == 3, fields[0].lowercased() == "layer" else {
            throw MacropadError.config(line: lineNo, message: "expected 'layer <0-2> <target> = <binding>', got '\(trimmed)'")
        }
        guard let layer = Int(fields[1]), (0...2).contains(layer) else {
            throw MacropadError.config(line: lineNo, message: "layer must be 0, 1 or 2, got '\(fields[1])'")
        }
        let targetName = fields[2].lowercased()
        guard let targetID = targetIDs[targetName] else {
            throw MacropadError.config(line: lineNo, message: "unknown target '\(fields[2])' (expected key1..key6, knob-ccw, knob-press, knob-cw)")
        }

        let tokens = right.split(separator: " ").map(String.init)
        guard let kindToken = tokens.first, tokens.count >= 2 else {
            throw MacropadError.config(line: lineNo, message: "expected 'key <name>', 'keys <chord>[, <chord>...]' or 'media <name>', got '\(right)'")
        }
        let kind = kindToken.lowercased()
        let rest = tokens.dropFirst().joined(separator: " ")

        let action: Action
        switch kind {
        case "key":
            action = .keys([try parseChord(Substring(rest), line: lineNo)])
        case "keys":
            let chords = rest.components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard (1...5).contains(chords.count) else {
                throw MacropadError.config(line: lineNo, message: "keys takes 1 to 5 chords, got \(chords.count)")
            }
            action = .keys(try chords.map { try parseChord(Substring($0), line: lineNo) })
        case "media":
            let name = rest.lowercased()
            guard let code = mediaCodes[name] else {
                throw MacropadError.config(line: lineNo, message: "unknown media code '\(name)'")
            }
            action = .media(code)
        default:
            throw MacropadError.config(line: lineNo, message: "unknown binding kind '\(kindToken)' (expected key, keys or media)")
        }
        bindings.append(Binding(layer: layer, targetID: targetID, targetName: targetName,
                                spec: right, action: action))
    }
    return bindings
}

// MARK: - Packet encoding

func paddedPacket(_ bytes: [UInt8]) -> [UInt8] {
    var p = bytes
    p.append(contentsOf: [UInt8](repeating: 0, count: PACKET_SIZE - p.count))
    return p
}

let initPacket = [UInt8](repeating: 0, count: PACKET_SIZE)

func packets(for binding: Binding) -> [[UInt8]] {
    let lw = UInt8(binding.layer + 1)                      // wire layer value
    var packets: [[UInt8]] = [[0x03, 0xFE, lw, 0x01, 0x01]]        // START
    switch binding.action {
    case .keys(let chords):
        let n = UInt8(chords.count)
        packets.append([0x03, binding.targetID, (lw << 4) | 0x01, n, 0, 0, 0])  // empty packet
        for (i, chord) in chords.enumerated() {
            packets.append([0x03, binding.targetID, (lw << 4) | 0x01, n,
                            UInt8(i + 1), chord.mod, chord.code])
        }
    case .media(let code):
        packets.append([0x03, binding.targetID, (lw << 4) | 0x02,
                        UInt8(code & 0xFF), UInt8(code >> 8)])
    }
    packets.append([0x03, 0xAA, 0xAA])                            // FINISH
    return packets.map(paddedPacket)
}

func hex(_ packet: [UInt8]) -> String {
    var trimmed = packet
    while trimmed.last == 0 { trimmed.removeLast() }
    if trimmed.isEmpty { return "(all zero)" }
    return trimmed.map { String(format: "%02X", $0) }.joined(separator: " ")
}

// MARK: - IOKit registry helpers

func registryObject(_ service: io_service_t, _ key: String) -> Any? {
    guard let unmanaged = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else { return nil }
    return unmanaged.takeRetainedValue()
}

func intProp(_ service: io_service_t, _ key: String) -> Int? {
    (registryObject(service, key) as? NSNumber)?.intValue
}

func stringProp(_ service: io_service_t, _ key: String) -> String? {
    registryObject(service, key) as? String
}

/// Iterate registry children of `entry` in the IOService plane (the plane name
/// is a plain C string, so it needs a mutable buffer).
func childServices(_ entry: io_service_t) -> [io_service_t] {
    var iterator = io_iterator_t()
    var plane = Array("IOService".utf8CString)   // includes the terminating NUL
    let ok = plane.withUnsafeMutableBufferPointer { buffer in
        IORegistryEntryGetChildIterator(entry, buffer.baseAddress!, &iterator) == KERN_SUCCESS
    }
    guard ok else { return [] }
    defer { IOObjectRelease(iterator) }
    var children: [io_service_t] = []
    while true {
        let child = IOIteratorNext(iterator)
        if child == 0 { break }
        children.append(child)   // retained; caller must IOObjectRelease each
    }
    return children
}

/// Find the IOUSBHostDevice for the macropad (returns a retained service).
func findMacropad() -> io_service_t? {
    var iterator = io_iterator_t()
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iterator) }
    while true {
        let service = IOIteratorNext(iterator)
        if service == 0 { return nil }
        if intProp(service, "idVendor") == VID && intProp(service, "idProduct") == PID {
            return service      // keep the +1 retain from IOIteratorNext
        }
        IOObjectRelease(service)
    }
}

/// Children of `device` that are IOUSBHostInterface services, sorted by bInterfaceNumber.
/// Returns retained services; caller must IOObjectRelease each.
func interfaceServices(_ device: io_service_t) -> [io_service_t] {
    let interfaces = childServices(device).filter {
        IOObjectCopyClass($0)?.takeRetainedValue() as String? == "IOUSBHostInterface"
    }
    return interfaces.sorted { (intProp($0, "bInterfaceNumber") ?? 99) < (intProp($1, "bInterfaceNumber") ?? 99) }
}

// MARK: - IOUSBHost device access (upload / led / list endpoint check)

struct EndpointInfo {
    var address: UInt8      // bEndpointAddress (direction in bit 7)
    var attributes: UInt8   // bmAttributes (transfer type in bits 0-1)
    var maxPacketSize: Int
    var interval: Int

    var transferType: String { ["control", "isochronous", "bulk", "interrupt"][Int(attributes & 0x03)] }
    var direction: String { (address & 0x80) == 0 ? "OUT" : "IN" }
}

/// Read the endpoint descriptors of an interface service by creating an
/// IOUSBHostInterface user client. Does not open any pipes and sends nothing;
/// the user client is destroyed before returning.
func endpoints(ofInterface service: io_service_t) throws -> [EndpointInfo] {
    let iface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
    defer { iface.destroy() }
    let configuration = iface.configurationDescriptor
    let interface = iface.interfaceDescriptor
    var result: [EndpointInfo] = []
    var current: UnsafePointer<IOUSBDescriptorHeader>? = nil
    while let ep = IOUSBGetNextEndpointDescriptor(configuration, interface, current) {
        let raw = UnsafeRawPointer(ep)   // standard endpoint descriptor layout
        result.append(EndpointInfo(
            address: raw.load(fromByteOffset: 2, as: UInt8.self),
            attributes: raw.load(fromByteOffset: 3, as: UInt8.self),
            maxPacketSize: Int(raw.load(fromByteOffset: 4, as: UInt16.self)),
            interval: Int(raw.load(fromByteOffset: 6, as: UInt8.self))))
        current = raw.assumingMemoryBound(to: IOUSBDescriptorHeader.self)
    }
    return result
}

/// Open interface 1 and its interrupt OUT pipe. Caller must destroy() the
/// interface object; the service is released by the caller.
func openMacropadPipe() throws -> (iface: IOUSBHostInterface, pipe: IOUSBHostPipe) {
    guard let device = findMacropad() else {
        throw MacropadError.plain("macropad not found (vendor 0x\(String(VID, radix: 16)), product 0x\(String(PID, radix: 16))) — is it plugged in?")
    }
    defer { IOObjectRelease(device) }
    guard let service = interfaceServices(device).first(where: { intProp($0, "bInterfaceNumber") == INTERFACE_NUMBER }) else {
        throw MacropadError.plain("USB interface \(INTERFACE_NUMBER) of the macropad not found")
    }
    defer { IOObjectRelease(service) }
    let iface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
    let pipe = try iface.copyPipe(withAddress: ENDPOINT_OUT)
    if pipe.endpointAddress != ENDPOINT_OUT {
        throw MacropadError.plain("opened endpoint \(String(pipe.endpointAddress, radix: 16)) instead of 0x\(String(ENDPOINT_OUT, radix: 16))")
    }
    return (iface, pipe)
}

final class TransferResult {
    var status: IOReturn = kIOReturnInternalError
    var bytes: Int = 0
}

/// Send one 64-byte packet on the interrupt OUT pipe. Interrupt transfers
/// cannot carry a completion timeout, so the ~1s limit is enforced here:
/// if the completion handler hasn't fired in time, the request is aborted.
func sendPacket(_ pipe: IOUSBHostPipe, _ packet: [UInt8]) throws {
    precondition(packet.count == PACKET_SIZE)
    let data = NSMutableData(bytes: packet, length: PACKET_SIZE)
    let result = TransferResult()
    let semaphore = DispatchSemaphore(value: 0)
    try pipe.enqueueIORequest(with: data, completionTimeout: 0, completionHandler: { status, bytes in
        result.status = status
        result.bytes = bytes
        semaphore.signal()
    })
    if semaphore.wait(timeout: .now() + TRANSFER_TIMEOUT) == .timedOut {
        try? pipe.__abort(with: .synchronous)
        throw MacropadError.plain("transfer to endpoint 0x\(String(ENDPOINT_OUT, radix: 16)) timed out after \(Int(TRANSFER_TIMEOUT))s")
    }
    if result.status != kIOReturnSuccess {
        throw MacropadError.plain("transfer failed: \(String(cString: mach_error_string(result.status))) (\(result.status))")
    }
    if result.bytes != PACKET_SIZE {
        throw MacropadError.plain("wrote \(result.bytes) of \(PACKET_SIZE) bytes")
    }
}

// MARK: - Commands

func cmdDryRun(path: String) throws {
    let bindings = try parseConfig(try String(contentsOfFile: path, encoding: .utf8))
    let perBinding = bindings.map { packets(for: $0) }
    let total = 1 + perBinding.map { $0.count }.reduce(0, +)
    print("dry-run: \(bindings.count) binding(s), \(total) packet(s) total, nothing sent to the device")
    print("  packet 1 (init): \(hex(initPacket))  [64 zero bytes]")
    var index = 2
    for (binding, bindingPackets) in zip(bindings, perBinding) {
        print("  layer \(binding.layer) \(binding.targetName) = \(binding.spec)")
        for packet in bindingPackets {
            print("  packet \(index): \(hex(packet))  (\(PACKET_SIZE) bytes)")
            index += 1
        }
    }
}

func cmdSelfTest() -> Int32 {
    let vectors: [(String, [[UInt8]])] = [
        ("layer 0 key1 = key 1",
         [[0x03, 0xFE, 0x01, 0x01, 0x01],
          [0x03, 0x01, 0x11, 0x01, 0x00, 0x00, 0x00],
          [0x03, 0x01, 0x11, 0x01, 0x01, 0x00, 0x1E],
          [0x03, 0xAA, 0xAA]]),
        ("layer 0 key1 = key ctrl+a",
         [[0x03, 0xFE, 0x01, 0x01, 0x01],
          [0x03, 0x01, 0x11, 0x01, 0x00, 0x00, 0x00],
          [0x03, 0x01, 0x11, 0x01, 0x01, 0x01, 0x04],
          [0x03, 0xAA, 0xAA]]),
        ("layer 0 key2 = media volup",
         [[0x03, 0xFE, 0x01, 0x01, 0x01],
          [0x03, 0x02, 0x12, 0xE9, 0x00],
          [0x03, 0xAA, 0xAA]]),
        ("layer 0 knob-ccw = media voldown",
         [[0x03, 0xFE, 0x01, 0x01, 0x01],
          [0x03, 0x0D, 0x12, 0xEA, 0x00],
          [0x03, 0xAA, 0xAA]]),
    ]
    var failures = 0
    for (i, (line, want)) in vectors.enumerated() {
        do {
            let bindings = try parseConfig(line)
            let got = packets(for: bindings[0])
            let expected = want.map(paddedPacket)
            if got == expected {
                print("vector \(i + 1): PASS  (\(line))")
            } else {
                failures += 1
                print("vector \(i + 1): FAIL  (\(line))")
                print("  want: \(expected.map(hex))")
                print("  got:  \(got.map(hex))")
            }
        } catch {
            failures += 1
            print("vector \(i + 1): FAIL  (\(line)) — \(error)")
        }
    }
    if failures == 0 {
        print("self-test: all \(vectors.count) vectors PASS")
        return 0
    }
    print("self-test: \(failures) of \(vectors.count) vectors FAILED")
    return 1
}

func cmdList() throws {
    guard let device = findMacropad() else {
        throw MacropadError.plain("macropad not found (vendor 0x\(String(VID, radix: 16)), product 0x\(String(PID, radix: 16))) — is it plugged in?")
    }
    defer { IOObjectRelease(device) }
    print("found macropad: vendor 0x\(String(VID, radix: 16)), product 0x\(String(PID, radix: 16))" +
          (stringProp(device, "USB Product Name").map { ", \($0)" } ?? ""))
    if let address = intProp(device, "kUSBAddress") { print("  USB address \(address), configuration \(intProp(device, "kUSBCurrentConfiguration") ?? 0)") }

    let interfaces = interfaceServices(device)
    defer { interfaces.forEach { IOObjectRelease($0) } }

    var interface1: io_service_t? = nil
    for service in interfaces {
        let number = intProp(service, "bInterfaceNumber") ?? -1
        // A matched HID driver publishes itself as a child service of the
        // interface; interface 1 has none, which is what makes it user-space
        // accessible. (IOMatchedPersonality sits on the driver, not here.)
        let driver = childServices(service).count > 0
        let parts = [intProp(service, "bInterfaceClass"), intProp(service, "bInterfaceSubClass"), intProp(service, "bInterfaceProtocol")]
        if let cls = parts[0], let sub = parts[1], let proto = parts[2] {
            print("  interface \(number): class \(cls), subclass \(sub), protocol \(proto), " +
                  "\(intProp(service, "bNumEndpoints") ?? 0) endpoint(s), " +
                  (driver ? "driver attached" : "no driver attached"))
        } else {
            print("  interface \(number): (properties unavailable)")
        }
        if number == INTERFACE_NUMBER { interface1 = service }
    }

    guard let service = interface1 else {
        print("interface \(INTERFACE_NUMBER) not found — cannot configure this device")
        return
    }
    let endpoints = try endpoints(ofInterface: service)
    for endpoint in endpoints {
        print("    endpoint 0x\(String(format: "%02X", endpoint.address)): \(endpoint.transferType) \(endpoint.direction), maxPacketSize \(endpoint.maxPacketSize), interval \(endpoint.interval)")
    }
    let ok = endpoints.contains { $0.address == ENDPOINT_OUT && $0.transferType == "interrupt" }
    print(ok ? "interface 1 with interrupt OUT endpoint 0x\(String(format: "%02X", ENDPOINT_OUT)): PRESENT — ready for upload"
             : "interface 1 with interrupt OUT endpoint 0x\(String(format: "%02X", ENDPOINT_OUT)): NOT FOUND")
    if !ok { exit(1) }
}

func cmdUpload(path: String) throws {
    let bindings = try parseConfig(try String(contentsOfFile: path, encoding: .utf8))
    guard !bindings.isEmpty else { throw MacropadError.plain("\(path) has no bindings; nothing to upload") }
    let allPackets = [initPacket] + bindings.flatMap { packets(for: $0) }
    print("uploading \(bindings.count) binding(s) as \(allPackets.count) packets to the device...")
    let (iface, pipe) = try openMacropadPipe()
    defer { iface.destroy() }
    for (i, packet) in allPackets.enumerated() {
        try sendPacket(pipe, packet)
        print("  \(i + 1)/\(allPackets.count): \(hex(packet))")
    }
    print("upload complete.")
}

func cmdLed(modeArgument: String) throws {
    let text = modeArgument.lowercased()
    let (digits, radix) = text.hasPrefix("0x") ? (String(text.dropFirst(2)), 16) : (text, 10)
    guard let mode = UInt8(digits, radix: radix) else {
        throw MacropadError.plain("invalid led mode '\(modeArgument)' (expected 0-255)")
    }
    let allPackets = [initPacket,
                      paddedPacket([0x03, 0xA1, 0x01]),
                      paddedPacket([0x03, 0xB0, 0x18, mode]),
                      paddedPacket([0x03, 0xAA, 0xA1])]
    print("setting led mode \(mode) (\(allPackets.count) packets)...")
    let (iface, pipe) = try openMacropadPipe()
    defer { iface.destroy() }
    for (i, packet) in allPackets.enumerated() {
        try sendPacket(pipe, packet)
        print("  \(i + 1)/\(allPackets.count): \(hex(packet))")
    }
    print("led command complete.")
}

/// reset — ask macOS to reset the keypad's USB port and re-enumerate it, the software
/// equivalent of unplugging the cable (power stays on). Sends nothing on interface 1
/// and changes no stored binding. Useful from a wake hook: after the Mac slept, the
/// knob has been seen sending wrong-direction clicks until the keypad was replugged.
func cmdReset() throws {
    guard let device = findMacropad() else {
        throw MacropadError.plain("macropad not found (vendor 0x\(String(VID, radix: 16)), product 0x\(String(PID, radix: 16))) — is it plugged in?")
    }
    var oldID: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(device, &oldID)
    let host: IOUSBHostDevice
    do {
        host = try IOUSBHostDevice(__ioService: device, options: [], queue: nil, interestHandler: nil)
    } catch {
        IOObjectRelease(device)
        throw error
    }
    IOObjectRelease(device)
    try host.reset()
    host.destroy()
    // The old registry entry is terminated; wait for the new one to appear.
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
        Thread.sleep(forTimeInterval: 0.25)
        guard let fresh = findMacropad() else { continue }
        var newID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(fresh, &newID)
        let ready = interfaceServices(fresh).contains { intProp($0, "bInterfaceNumber") == INTERFACE_NUMBER }
        IOObjectRelease(fresh)
        if newID != oldID && ready {
            print("macropad reset: re-enumerated (registry id 0x\(String(oldID, radix: 16)) -> 0x\(String(newID, radix: 16)))")
            return
        }
    }
    throw MacropadError.plain("reset sent, but the keypad did not re-enumerate within 10s")
}

// MARK: - Main

func usage() -> Never {
    let text = """
    usage: macropad <command>
      macropad list                 find the device, show interfaces and endpoint 0x02
      macropad dry-run <config>     parse config and print every packet, no device I/O
      macropad self-test            check the 4 protocol test vectors, no device I/O
      macropad upload <config>      send init packet + every binding to the device
      macropad led <mode>           send the LED command (mode 0-255)
      macropad reset                USB-reset the keypad so macOS re-enumerates it (like a replug)

    """
    FileHandle.standardError.write(text.data(using: .utf8)!)
    exit(2)
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { usage() }
do {
    switch command.lowercased() {
    case "list":
        try cmdList()
    case "reset":
        guard arguments.count == 1 else { usage() }
        try cmdReset()
    case "dry-run":
        guard arguments.count == 2 else { usage() }
        try cmdDryRun(path: arguments[1])
    case "self-test":
        exit(cmdSelfTest())
    case "upload":
        guard arguments.count == 2 else { usage() }
        try cmdUpload(path: arguments[1])
    case "led":
        guard arguments.count == 2 else { usage() }
        try cmdLed(modeArgument: arguments[1])
    default:
        usage()
    }
} catch {
    FileHandle.standardError.write("macropad: error: \(error)\n".data(using: .utf8)!)
    exit(1)
}
exit(0)
