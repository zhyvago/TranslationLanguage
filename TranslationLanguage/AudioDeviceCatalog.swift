import CoreAudio
import Darwin
import Foundation

public nonisolated struct AudioProcessInfo: Identifiable, Sendable, Equatable {
    public let id: AudioObjectID
    public let pid: pid_t
    public let bundleID: String
    public let executablePath: String
    public let isRunningOutput: Bool

    public var displayName: String {
        if executablePath.contains("/Slack.app/") || bundleID.localizedCaseInsensitiveContains("slack") {
            return "Slack"
        }
        if executablePath.contains("/Microsoft Teams.app/") || bundleID.localizedCaseInsensitiveContains("microsoft.teams") {
            return "Microsoft Teams"
        }
        if !bundleID.isEmpty { return bundleID }
        return URL(fileURLWithPath: executablePath).lastPathComponent
    }

    public var isSlackOrTeams: Bool {
        executablePath.contains("/Slack.app/")
            || executablePath.contains("/Microsoft Teams.app/")
            || bundleID.localizedCaseInsensitiveContains("tinyspeck.slack")
            || bundleID.localizedCaseInsensitiveContains("microsoft.teams")
    }
}

public nonisolated enum AudioDeviceCatalog {
    /// Returns all processes registered with Core Audio
    public static func allAudioProcesses() -> [AudioProcessInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var objectIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &dataSize, &objectIDs
        ) == noErr else {
            return []
        }

        return objectIDs.compactMap { objID in
            guard let pid = readPID(of: objID) else { return nil }
            let bundleID = readCFString(of: objID, selector: kAudioProcessPropertyBundleID) ?? ""
            let path = executablePath(for: pid)
            let running = readUInt32(of: objID, selector: kAudioProcessPropertyIsRunningOutput) ?? 0
            return AudioProcessInfo(
                id: objID,
                pid: pid,
                bundleID: bundleID,
                executablePath: path,
                isRunningOutput: running != 0
            )
        }
    }

    /// All Core Audio processes belonging to Slack and Microsoft Teams (including helpers/renderers)
    public static func slackAndTeamsProcesses() -> [AudioProcessInfo] {
        allAudioProcesses().filter(\.isSlackOrTeams)
    }

    /// AudioObjectID of the current app process (used to exclude self audio in global tap mode)
    public static func selfProcessObjectID() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var objID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objID
        )
        guard status == noErr, objID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return objID
    }

    /// Current system default output device UID (used to clock the Aggregate Device)
    public static func defaultOutputDeviceUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return readCFString(of: deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    /// Finds the AudioDeviceID for BlackHole 2ch (verifying it has output streams)
    public static func findBlackHole2chOutputDevice() -> AudioDeviceID? {
        allDevices().first { deviceID in
            let name = readCFString(of: deviceID, selector: kAudioObjectPropertyName) ?? ""
            let uid = readCFString(of: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? ""
            let isBlackHole = name.localizedCaseInsensitiveContains("BlackHole 2ch")
                || uid.localizedCaseInsensitiveContains("BlackHole2ch")
            return isBlackHole && hasStreams(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput)
        }
    }

    /// Finds a real physical microphone (excluding BlackHole to prevent feedback loops in Bypass mode)
    public static func findPhysicalInputDevice() -> AudioDeviceID? {
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defaultID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        if AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr, 0, nil, &size, &defaultID
        ) == noErr, defaultID != AudioDeviceID(kAudioObjectUnknown) {
            let name = readCFString(of: defaultID, selector: kAudioObjectPropertyName) ?? ""
            if !name.localizedCaseInsensitiveContains("BlackHole") {
                return defaultID
            }
        }

        return allDevices().first { deviceID in
            let name = readCFString(of: deviceID, selector: kAudioObjectPropertyName) ?? ""
            return !name.localizedCaseInsensitiveContains("BlackHole")
                && hasStreams(deviceID: deviceID, scope: kAudioDevicePropertyScopeInput)
        }
    }

    // MARK: - Helpers

    private static func allDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &devices
        ) == noErr else {
            return []
        }
        return devices
    }

    private static func hasStreams(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else {
            return false
        }
        return size > 0
    }

    private static func readPID(of objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &pid) == noErr else {
            return nil
        }
        return pid
    }

    private static func readUInt32(of objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func readCFString(of objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &cfStr) == noErr,
              let retained = cfStr?.takeRetainedValue()
        else {
            return nil
        }
        return retained as String
    }

    private static func executablePath(for pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return "" }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
