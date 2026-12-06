import Foundation
import CoreAudio

/// Tells whether the default input device is being used by any app — the
/// signal for audio-only calls, which camera detection misses. Reads device
/// state only; no audio is ever captured, so no microphone permission is
/// needed.
@MainActor
final class MicrophoneMonitor {
    static let shared = MicrophoneMonitor()

    private var isMonitoring = false
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var runningListener: AudioObjectPropertyListenerBlock?

    private init() {}

    var isInUse: Bool {
        guard deviceID != kAudioObjectUnknown,
              Self.readUInt32(deviceID, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
        else { return false }
        // A headset is one device for input and output, so music playing
        // through it keeps it running too. Where the system can say whether
        // any app is actually recording, require that as well.
        return Self.anyProcessRunningInput() ?? true
    }

    /// Starts listening so smart pause reacts as soon as the microphone
    /// turns on or off, rather than at its next periodic check.
    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.attachToDefaultInputDevice() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener) == noErr {
            defaultDeviceListener = listener
        }
        attachToDefaultInputDevice()
    }

    func stop() {
        guard isMonitoring else { return }
        isMonitoring = false
        detachFromDevice()
        if let listener = defaultDeviceListener {
            var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
            defaultDeviceListener = nil
        }
    }

    private func attachToDefaultInputDevice() {
        detachFromDevice()
        deviceID = Self.readUInt32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
            ?? AudioObjectID(kAudioObjectUnknown)
        if deviceID != kAudioObjectUnknown {
            var address = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            let listener: AudioObjectPropertyListenerBlock = { _, _ in
                Task { @MainActor in
                    NotificationCenter.default.post(name: .smartPauseConditionsChanged, object: nil)
                }
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &address, .main, listener) == noErr {
                runningListener = listener
            }
        }
        NotificationCenter.default.post(name: .smartPauseConditionsChanged, object: nil)
    }

    private func detachFromDevice() {
        if let listener = runningListener {
            var address = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(deviceID, &address, .main, listener)
            runningListener = nil
        }
        deviceID = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: - CoreAudio helpers

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func readUInt32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// Whether any app has an active input stream, or nil if the system
    /// can't say.
    private static func anyProcessRunningInput() -> Bool? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard !processes.isEmpty,
              AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr
        else { return nil }
        return processes.contains { readUInt32($0, kAudioProcessPropertyIsRunningInput) == 1 }
    }
}
