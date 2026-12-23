import Foundation
import CoreAudio
import Darwin

/// Core Audio hog mode belongs to a process, not an individual player node.
/// All transitions run on the main thread. Never write to an unrelated owner.
enum ExclusiveDevice {
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
    struct Failure: LocalizedError {
        let reason: String
        init(_ message: String) { reason = message }
        var errorDescription: String? { reason }
    }
    static func owner(_ id: AudioDeviceID) throws -> pid_t {
        var a = address(kAudioDevicePropertyHogMode)
        guard AudioObjectHasProperty(id, &a) else { throw Failure("This output does not expose exclusive access.") }
        var result: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        let code = AudioObjectGetPropertyData(id, &a, 0, nil, &size, &result)
        guard code == noErr, size == UInt32(MemoryLayout<pid_t>.size) else {
            throw Failure("Cannot verify the audio owner (Core Audio \(code)).")
        }
        return result
    }
    static func transport(_ id: AudioDeviceID) -> String {
        var a = address(kAudioDevicePropertyTransportType)
        var kind: UInt32 = 0
        var size: UInt32 = 4
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &kind) == noErr else { return "Unknown" }
        switch kind {
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        default: return "Other"
        }
    }
    static func set(_ id: AudioDeviceID, enabled: Bool) throws {
        var a = address(kAudioDevicePropertyHogMode)
        let current = try owner(id)
        if enabled {
            if current == getpid() { return }
            guard current == -1 else { throw Failure("Another process owns this output (PID \(current)).") }
        } else if current != getpid() { return }
        var writable: DarwinBoolean = false
        let query = AudioObjectIsPropertySettable(id, &a, &writable)
        guard query == noErr, writable.boolValue else {
            throw Failure("Exclusive access is unavailable on this device (property read-only, \(query)).")
        }
        var request: pid_t = enabled ? getpid() : -1
        let code = AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<pid_t>.size), &request)
        let observed = try owner(id)
        guard (observed == getpid()) == enabled else {
            throw Failure("Core Audio did not confirm the change (status \(code), owner \(observed)).")
        }
    }
}
