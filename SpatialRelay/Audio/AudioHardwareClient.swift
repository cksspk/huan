import AppKit
import CoreAudio
import Foundation

struct AudioProcessInfo: Equatable, Identifiable, Sendable {
    let id: AudioObjectID
    let pid: pid_t
    let bundleIdentifier: String
    let applicationName: String
    let isRunningOutput: Bool
}

struct OutputDeviceInfo: Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let sampleRate: Double
    var airPodsMaxUSBUID: String?
    var modelUID = ""
    var manufacturer = ""

    var tapDeviceUID: String { airPodsMaxUSBUID ?? uid }

    /// 蓝牙耳机的 modelUID 形如「201b 4c」：产品编号加苹果的厂商编号 4c。
    /// 按编号段识别，耳机改过名字或是新型号也能认出；不区分是否支持空间音频。
    private var isAppleBluetoothHeadphones: Bool {
        let parts = modelUID.lowercased().split(separator: " ")
        guard parts.count == 2, parts[1] == "4c" || parts[1] == "004c",
              let product = UInt16(parts[0], radix: 16) else { return false }
        return (0x2000...0x20ff).contains(product)
    }

    var isLikelySpatialAudioHeadphones: Bool {
        if isAppleBluetoothHeadphones { return true }
        if modelUID.lowercased().contains("airpods") { return true }
        if airPodsMaxUSBUID != nil { return true }
        let normalized = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return normalized.contains("airpods") ||
            normalized.contains("beats fit pro") ||
            normalized.contains("beats studio pro")
    }
}

enum SourceProcessMatcher {
    static let automatic = "@music"
    static let players = ["com.soda.music", "com.spotify.client"]
    static var selected: String {
        let prefs = AppPreferences.store
        if let choice = prefs.string(forKey:"sourceModeV2") { return choice }
        if let old = prefs.string(forKey:"sourceBundle"), !players.contains(old) { return old }
        return automatic
    }
    static func matches(bundleIdentifier: String, applicationName: String, target: String = "com.soda.music") -> Bool {
        if target == automatic {
            return players.contains { matches(bundleIdentifier: bundleIdentifier, applicationName: applicationName, target: $0) }
        }
        let id = bundleIdentifier.lowercased()
        let root = target.lowercased()
        guard !root.isEmpty, root != "local.universal.spatialrelay" else { return false }
        if id.isEmpty { return root == "com.soda.music" && (applicationName == "汽水音乐" || applicationName.hasPrefix("汽水音乐 Helper")) }
        return id == root || id == root + ".helper" || id.hasPrefix(root + ".helper.")
    }
}

final class AudioHardwareClient {
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)

    /// 此刻占用输出通道的进程，用来筛选可选来源。
    func outputBundleIDs() -> Set<String> {
        let ids = (try? readObjectIDs(
            systemObject,
            address: propertyAddress(kAudioHardwarePropertyProcessObjectList),
            operation: "Reading the audio process list"
        )) ?? []
        return Set(ids.compactMap { id in
            guard id != kAudioObjectUnknown,
                  (try? readUInt32(id, selector: kAudioProcessPropertyIsRunningOutput)) ?? 0 != 0,
                  let bundleID = try? readString(id, selector: kAudioProcessPropertyBundleID),
                  !bundleID.isEmpty else { return nil }
            return bundleID
        })
    }

    func sourceProcesses() throws -> [AudioProcessInfo] {
        let objectIDs = try readObjectIDs(
            systemObject,
            address: propertyAddress(kAudioHardwarePropertyProcessObjectList),
            operation: "Reading the audio process list"
        )
        let target = SourceProcessMatcher.selected
        return objectIDs.compactMap { objectID in
            guard objectID != kAudioObjectUnknown else { return nil }

            let coreAudioBundleID = (try? readString(objectID, selector: kAudioProcessPropertyBundleID)) ?? ""
            // Most objects belong to other apps. Avoid resolving their process
            // and AppKit metadata during every relay health check.
            if !coreAudioBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !SourceProcessMatcher.matches(bundleIdentifier: coreAudioBundleID, applicationName: "", target: target) {
                return nil
            }
            let pid = (try? readPID(objectID)) ?? 0
            let application = NSRunningApplication(processIdentifier: pid)
            let bundleID = coreAudioBundleID.isEmpty ? (application?.bundleIdentifier ?? "") : coreAudioBundleID
            let applicationName = application?.localizedName ?? ""

            guard SourceProcessMatcher.matches(
                bundleIdentifier: bundleID,
                applicationName: applicationName, target: target
            ) else {
                return nil
            }

            return AudioProcessInfo(
                id: objectID,
                pid: pid,
                bundleIdentifier: bundleID,
                applicationName: applicationName.isEmpty ? "source app" : applicationName,
                isRunningOutput: (try? readUInt32(objectID, selector: kAudioProcessPropertyIsRunningOutput) != 0) ?? false
            )
        }
        .sorted {
            if $0.isRunningOutput != $1.isRunningOutput {
                return $0.isRunningOutput && !$1.isRunningOutput
            }
            return $0.pid < $1.pid
        }
    }

    private func readObjectIDs(
        _ objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        operation: String
    ) throws -> [AudioObjectID] {
        var address = address
        let stride = MemoryLayout<AudioObjectID>.stride

        // Process and device lists can grow between the size query and read.
        for attempt in 0..<3 {
            var byteCount: UInt32 = 0
            try CoreAudioFailure.check(
                AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &byteCount),
                operation: "\(operation) size"
            )
            guard byteCount > 0 else { return [] }
            guard Int(byteCount) % stride == 0 else {
                throw CoreAudioFailure(
                    operation: operation,
                    status: kAudioHardwareBadPropertySizeError
                )
            }

            let allocatedByteCount = byteCount
            var objectIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(byteCount) / stride)
            let status = objectIDs.withUnsafeMutableBytes { bytes in
                AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, bytes.baseAddress!)
            }
            if status == kAudioHardwareBadPropertySizeError, attempt < 2 { continue }
            try CoreAudioFailure.check(status, operation: operation)
            guard byteCount <= allocatedByteCount, Int(byteCount) % stride == 0 else {
                throw CoreAudioFailure(
                    operation: operation,
                    status: kAudioHardwareBadPropertySizeError
                )
            }
            // A shrinking list may successfully return fewer objects.
            return Array(objectIDs.prefix(Int(byteCount) / stride))
        }
        throw CoreAudioFailure(
            operation: operation,
            status: kAudioHardwareBadPropertySizeError
        )
    }

    func defaultOutputDevice(for processes: [AudioProcessInfo]) throws -> OutputDeviceInfo {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var byteCount = UInt32(MemoryLayout<AudioDeviceID>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(systemObject, &address, 0, nil, &byteCount, &deviceID),
            operation: "Finding the default output device"
        )

        guard deviceID != kAudioObjectUnknown else {
            throw RelayError.noOutputDevice
        }

        let sampleRate = try readDouble(deviceID, selector: kAudioDevicePropertyNominalSampleRate)
        guard sampleRate.isFinite, sampleRate >= 1, sampleRate <= Double(Int32.max) else {
            throw CoreAudioFailure(
                operation: "Reading the output sample rate",
                status: kAudioDeviceUnsupportedFormatError
            )
        }

        return OutputDeviceInfo(
            id: deviceID,
            uid: try readString(deviceID, selector: kAudioDevicePropertyDeviceUID),
            name: try readString(deviceID, selector: kAudioObjectPropertyName),
            sampleRate: sampleRate,
            airPodsMaxUSBUID: try? airPodsMaxUSBUID(defaultDevice: deviceID, processes: processes),
            modelUID: (try? readString(deviceID, selector: kAudioDevicePropertyModelUID)) ?? "",
            manufacturer: (try? readString(deviceID, selector: kAudioObjectPropertyManufacturer)) ?? ""
        )
    }

    static func sourceOutputDeviceID(
        processes: [AudioProcessInfo],
        devices: (AudioObjectID) throws -> [AudioDeviceID]
    ) rethrows -> AudioDeviceID? {
        let active = processes.filter(\.isRunningOutput)
        let deviceIDs = Set(try (active.isEmpty ? processes : active).flatMap { try devices($0.id) })
        return deviceIDs.count == 1 ? deviceIDs.first : nil
    }

    // macOS keeps the spatial renderer on the Bluetooth identity while source app
    // plays through a hidden USB device. Tapping the Bluetooth stream yields silence.
    private func airPodsMaxUSBUID(defaultDevice: AudioDeviceID, processes: [AudioProcessInfo]) throws -> String? {
        let transport = try readUInt32(defaultDevice, selector: kAudioDevicePropertyTransportType)
        guard transport == kAudioDeviceTransportTypeBluetooth else { return nil }

        let device = try Self.sourceOutputDeviceID(processes: processes) { processID in
            try readObjectIDs(
                processID,
                address: propertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput),
                operation: "Reading source app output devices"
            )
        }
        guard let device, device != defaultDevice, device != kAudioObjectUnknown,
              try readUInt32(device, selector: kAudioDevicePropertyIsHidden) != 0,
              try readUInt32(device, selector: kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeUSB,
              try readString(device, selector: kAudioDevicePropertyModelUID).localizedCaseInsensitiveContains("AirPods Max")
        else { return nil }
        return try readString(device, selector: kAudioDevicePropertyDeviceUID)
    }

    static func sourceTapDescription(
        processes: [AudioProcessInfo],
        outputDevice: OutputDeviceInfo
    ) -> CATapDescription {
        // Use the selected device stream's format and clock. Enabling mixdown
        // selects a different capture path even when deviceUID is also set;
        // that path produced recurring dropouts and warble on Bluetooth output.
        let description = CATapDescription(
            processes: processes.map(\.id),
            deviceUID: outputDevice.tapDeviceUID,
            stream: 0
        )
        description.name = "Huan — source app"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        return description
    }

    func createSourceTap(processes: [AudioProcessInfo], outputDevice: OutputDeviceInfo) throws -> AudioObjectID {
        let description = Self.sourceTapDescription(processes: processes, outputDevice: outputDevice)
        var tapID = AudioObjectID(kAudioObjectUnknown)
        try CoreAudioFailure.check(
            AudioHardwareCreateProcessTap(description, &tapID),
            operation: "Creating the source app process tap"
        )
        return tapID
    }

    func tapUID(_ tapID: AudioObjectID) throws -> String {
        try readString(tapID, selector: kAudioTapPropertyUID)
    }

    func tapFormat(_ tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = propertyAddress(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var byteCount = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &byteCount, &format),
            operation: "Reading the process tap format"
        )
        return format
    }

    func createAggregateDevice(tapUID: String) throws -> AudioObjectID {
        let aggregateUID = "local.universal.SpatialRelay.aggregate.\(UUID().uuidString)"
        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: true
        ]
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Huan Capture",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [tapEntry]
        ]

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        try CoreAudioFailure.check(
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID),
            operation: "Creating the private tap device"
        )
        return aggregateID
    }

    @discardableResult
    func destroyAggregateDevice(_ deviceID: AudioObjectID) -> OSStatus {
        guard deviceID != kAudioObjectUnknown else { return noErr }
        return AudioHardwareDestroyAggregateDevice(deviceID)
    }

    @discardableResult
    func destroyTap(_ tapID: AudioObjectID) -> OSStatus {
        guard tapID != kAudioObjectUnknown else { return noErr }
        return AudioHardwareDestroyProcessTap(tapID)
    }

    /// Restores direct process audio even if a lower-level callback cannot be
    /// destroyed immediately. This is the teardown path's last-resort safety net.
    @discardableResult
    func unmuteTap(_ tapID: AudioObjectID) -> OSStatus {
        guard tapID != kAudioObjectUnknown else { return noErr }

        var address = propertyAddress(kAudioTapPropertyDescription)
        var description: CATapDescription?
        var byteCount = UInt32(MemoryLayout<CATapDescription?>.size)
        let readStatus = withUnsafeMutablePointer(to: &description) { pointer in
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &byteCount, pointer)
        }
        guard readStatus == noErr else { return readStatus }
        guard let description else { return kAudioHardwareUnspecifiedError }

        description.muteBehavior = .unmuted
        var updatedDescription: CATapDescription? = description
        byteCount = UInt32(MemoryLayout<CATapDescription?>.size)
        return withUnsafePointer(to: &updatedDescription) { pointer in
            AudioObjectSetPropertyData(tapID, &address, 0, nil, byteCount, pointer)
        }
    }

    private func readPID(_ objectID: AudioObjectID) throws -> pid_t {
        var address = propertyAddress(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var byteCount = UInt32(MemoryLayout<pid_t>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, &value),
            operation: "Reading an audio process identifier"
        )
        return value
    }

    private func readUInt32(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> UInt32 {
        var address = propertyAddress(selector)
        var value: UInt32 = 0
        var byteCount = UInt32(MemoryLayout<UInt32>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, &value),
            operation: "Reading an audio property"
        )
        return value
    }

    private func readDouble(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> Double {
        var address = propertyAddress(selector)
        var value: Float64 = 0
        var byteCount = UInt32(MemoryLayout<Float64>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, &value),
            operation: "Reading an audio property"
        )
        return value
    }

    private func readString(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> String {
        var address = propertyAddress(selector)
        // These HAL string properties return a retained CFString. Express that
        // ownership explicitly when writing through the untyped C API.
        var value: Unmanaged<CFString>?
        var byteCount = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, pointer)
        }
        let string = value?.takeRetainedValue()
        try CoreAudioFailure.check(status, operation: "Reading an audio property")
        guard let string else {
            throw CoreAudioFailure(operation: "Reading an audio property", status: kAudioHardwareUnspecifiedError)
        }
        return string as String
    }
}
