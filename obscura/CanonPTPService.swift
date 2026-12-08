@preconcurrency import ImageCaptureCore
import Foundation

/// Thread-safe flag ensuring a continuation is resumed exactly once.
private final class OnceFlag: @unchecked Sendable {
    private var fired = false
    private let lock = NSLock()

    func tryFire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }
}

// MARK: - Event Poll Result

struct EventPollResult: Sendable {
    /// Property code → current value
    var currentValues: [UInt32: UInt32] = [:]
    /// Property code → list of valid/available values
    var availableValues: [UInt32: [UInt32]] = [:]
    /// How many new pictures the camera reported: written to its card, or waiting to be transferred.
    var picturesAdded = 0
    /// Whether the camera said it had started taking a picture.
    var becameBusy = false
    /// The last thing the camera said about being busy (taking a picture) or done, if it said either.
    var isBusy: Bool?
}

// MARK: - Canon Event Types

private enum CanonEventType {
    static let propValueChanged: UInt32  = 0xC189
    static let availListChanged: UInt32  = 0xC18A
    /// 1 while the camera is taking a picture, 0 when it's done.
    static let cameraStatusChanged: UInt32 = 0xC18B
    /// A picture was written to the card. Which of the three a body sends depends on its age (an EOS RP sends 0xC1A7).
    static let objectAdded: Set<UInt32> = [0xC181, 0xC1A7, 0xC1B6]
    /// A picture is waiting to be transferred, when the camera is set to save to the computer instead of a card.
    static let requestObjectTransfer: Set<UInt32> = [0xC186, 0xC1A9, 0xC1B8]
}

// MARK: - PTP Service

class CanonPTPService {
    private let device: ICCameraDevice
    private var transactionID: UInt32 = 0

    init(device: ICCameraDevice) {
        self.device = device
    }

    // MARK: - PTP Command Building

    private func buildPTPCommand(operation: CanonPTPOperation, parameters: [UInt32] = []) -> Data {
        let headerSize = 12
        let totalSize = headerSize + parameters.count * 4

        var data = Data(capacity: totalSize)
        data.appendLittleEndian(UInt32(totalSize))
        data.appendLittleEndian(UInt16(0x0001))
        data.appendLittleEndian(operation.rawValue)
        transactionID += 1
        data.appendLittleEndian(transactionID)

        for param in parameters {
            data.appendLittleEndian(param)
        }

        return data
    }

    private func hexDump(_ data: Data, max: Int = 48) -> String {
        data.prefix(max).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    // MARK: - Send Command

    /// Sends a PTP command and returns the data-in payload.
    ///
    /// `requestSendPTPCommand` completion handler returns:
    /// - First param: data-in phase payload (empty for commands without data-in)
    /// - Second param: PTP response container (12+ bytes)
    func sendCommand(
        operation: CanonPTPOperation,
        parameters: [UInt32] = [],
        outData: Data = Data(),
        timeout: TimeInterval = 10
    ) async throws -> Data {
        let command = buildPTPCommand(operation: operation, parameters: parameters)

        print("[PTP] >> 0x\(String(operation.rawValue, radix: 16)) params=\(parameters.map { "0x" + String($0, radix: 16) }) outData=\(outData.count)B txID=\(transactionID)")

        let (dataInPayload, ptpResponse): (Data, Data) = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.tryFire() {
                    print("[PTP] TIMEOUT for 0x\(String(operation.rawValue, radix: 16))")
                    continuation.resume(throwing: CameraError.timeout)
                }
            }

            device.requestSendPTPCommand(command, outData: outData) { dataIn, response, error in
                if once.tryFire() {
                    if let error {
                        print("[PTP] << ERROR: \(error)")
                        continuation.resume(throwing: error)
                    } else {
                        print("[PTP] << dataIn=\(dataIn.count)B response=\(response.count)B")
                        continuation.resume(returning: (dataIn, response))
                    }
                }
            }
        }

        // Validate PTP response code from the response container
        if ptpResponse.count >= 8 {
            let responseCode: UInt16 = ptpResponse.readLittleEndian(at: 6)
            if responseCode != PTPResponseCode.ok {
                print("[PTP] PTP error: 0x\(String(responseCode, radix: 16, uppercase: true))")
                throw CameraError.ptpError(responseCode)
            }
        }

        // Return data-in payload if available
        if !dataInPayload.isEmpty {
            return dataInPayload
        }

        // Otherwise return response parameters (after 12-byte header)
        if ptpResponse.count > 12 {
            return Data(ptpResponse[ptpResponse.startIndex + 12 ..< ptpResponse.endIndex])
        }

        return Data()
    }

    // MARK: - Remote Mode

    func enableRemoteMode() async throws {
        print("[PTP] Enabling remote mode...")
        _ = try await sendCommand(operation: .setRemoteMode, parameters: [0x01])
        _ = try await sendCommand(operation: .setEventMode, parameters: [0x01])
        print("[PTP] Remote mode enabled.")
    }

    func disableRemoteMode() async throws {
        _ = try await sendCommand(operation: .setRemoteMode, parameters: [0x00])
    }

    // MARK: - Shutter

    // The shutter button is pressed in two steps, like the real one, so focusing can be done ahead of the moment the picture is wanted.

    /// Half press: the camera focuses, and answers once it has. Measured on an EOS RP: 15 ms with live view running, 0.2 to 0.6 s without.
    func pressShutterHalfway() async throws {
        _ = try await sendCommand(operation: .remoteReleaseOn, parameters: [0x01, 0x00])
    }

    /// Full press: the camera fires (an EOS RP answers within about 0.1 s), then the full press is let go. The half press stays held until `releaseShutter()`.
    func pressShutterFully() async throws {
        _ = try await sendCommand(operation: .remoteReleaseOn, parameters: [0x02, 0x00])
        try await Task.sleep(for: .milliseconds(200)) // letting go too soon can cut the capture short on some bodies
        _ = try await sendCommand(operation: .remoteReleaseOff, parameters: [0x02])
    }

    /// Lets go of the half press.
    func releaseShutter() async throws {
        _ = try await sendCommand(operation: .remoteReleaseOff, parameters: [0x01])
    }

    // MARK: - Focus

    /// Drives the lens focus motor by the given step.
    /// Only works when live view is active.
    func driveLens(step: FocusStep) async throws {
        _ = try await sendCommand(operation: .driveLens, parameters: [step.parameterValue])
    }

    // MARK: - Properties (Canon EOS format)

    /// Sets a Canon EOS device property.
    /// Canon format: no PTP command params; data-out = [totalSize][propCode][value]
    func setProperty(_ property: CanonProperty, value: UInt32) async throws {
        var outData = Data(capacity: 12)
        outData.appendLittleEndian(UInt32(12))
        outData.appendLittleEndian(property.rawValue)
        outData.appendLittleEndian(value)

        _ = try await sendCommand(
            operation: .setDevicePropValueEx,
            parameters: [],
            outData: outData
        )
    }

    // MARK: - Events

    /// Polls the camera for pending events. Returns current property values and lists of available/valid values for each property.
    func pollEvents() async throws -> EventPollResult {
        let data = try await sendCommand(operation: .getEvent)
        return parseEventRecords(data)
    }

    /// Scans forward from `badOffset` (4-byte aligned) looking for the next plausible Canon event record header. Tries backing up 4 bytes first, since that is the most common misalignment.
    private func resyncEventOffset(in data: Data, after badOffset: Int) -> Int? {
        // Start one step before the bad offset so we catch the "4-byte over-advance" case.
        let searchFrom = max(0, badOffset - 4)
        var pos = searchFrom
        while pos + 8 <= data.count {
            guard pos != badOffset else { pos += 4; continue }
            let size: UInt32 = data.readLittleEndian(at: pos)
            let type: UInt32 = data.readLittleEndian(at: pos + 4)
            if size >= 8, pos + Int(size) <= data.count,
               type == CanonEventType.propValueChanged ||
               type == CanonEventType.availListChanged ||
               (size == 8 && type == 0) {
                return pos
            }
            pos += 4
        }
        return nil
    }

    private func parseEventRecords(_ data: Data) -> EventPollResult {
        var result = EventPollResult()
        var offset = 0

        print("[PTP] parseEventRecords: \(data.count)B — \(data.prefix(32).map { String(format: "%02X", $0) }.joined(separator: " "))\(data.count > 32 ? "…" : "")")

        while offset + 8 <= data.count {
            let recordSize: UInt32 = data.readLittleEndian(at: offset)
            let eventType: UInt32 = data.readLittleEndian(at: offset + 4)

            // End marker: size=8, type=0
            if recordSize == 8 && eventType == 0 { break }
            guard recordSize >= 8, offset + Int(recordSize) <= data.count else {
                if let next = resyncEventOffset(in: data, after: offset) {
                    print("[PTP] Bad record at \(offset) (size=\(recordSize)) — resynced to \(next)")
                    offset = next
                    continue
                }
                print("[PTP] Bad record at offset \(offset): size=\(recordSize) data.count=\(data.count) — could not resync")
                break
            }

            switch eventType {
            case CanonEventType.propValueChanged:
                // [size=16][type=0xC189][propCode][currentValue]
                if recordSize >= 16 {
                    let propCode: UInt32 = data.readLittleEndian(at: offset + 8)
                    let value: UInt32 = data.readLittleEndian(at: offset + 12)
                    result.currentValues[propCode] = value
                }

            case CanonEventType.availListChanged:
                // [size][type=0xC18A][propCode][dataType][count][val0][val1]...
                if recordSize >= 16 {
                    let propCode: UInt32 = data.readLittleEndian(at: offset + 8)

                    // Read a 4-byte field at offset+12 — interpret as dataType if present (recordSize ≥ 20), otherwise treat it as the count directly (some Canon bodies omit dataType).
                    let (count, valuesBase): (UInt32, Int)
                    if recordSize >= 20 {
                        let dataType: UInt32 = data.readLittleEndian(at: offset + 12)
                        let countCandidate: UInt32 = data.readLittleEndian(at: offset + 16)
                        // Sanity-check: if the "count" field is implausibly large relative to recordSize, the dataType field is probably absent — retry at offset+12.
                        let expectedSizeWithDataType = 20 + Int(countCandidate) * 4
                        let expectedSizeWithout    = 16 + Int(dataType) * 4
                        if Int(recordSize) == expectedSizeWithDataType {
                            count = countCandidate
                            valuesBase = offset + 20
                        } else if Int(recordSize) == expectedSizeWithout {
                            // Camera omits dataType field
                            count = dataType
                            valuesBase = offset + 16
                        } else {
                            // Fall back to the canonical layout
                            count = countCandidate
                            valuesBase = offset + 20
                        }
                    } else {
                        count = data.readLittleEndian(at: offset + 12)
                        valuesBase = offset + 16
                    }

                    var values: [UInt32] = []
                    for i in 0..<Int(count) {
                        let valOffset = valuesBase + i * 4
                        guard valOffset + 4 <= offset + Int(recordSize) else { break }
                        let val: UInt32 = data.readLittleEndian(at: valOffset)
                        values.append(val)
                    }
                    print("[PTP] 0xC18A prop=0x\(String(propCode, radix: 16)) count=\(count) values=[\(values.prefix(8).map { "0x\(String($0, radix: 16))" }.joined(separator: ","))\(values.count > 8 ? ",…" : "")]")
                    result.availableValues[propCode] = values
                }

            case CanonEventType.cameraStatusChanged:
                // [size=12][type=0xC18B][status]
                if recordSize >= 12 {
                    let status: UInt32 = data.readLittleEndian(at: offset + 8)
                    result.isBusy = status != 0
                    result.becameBusy = result.becameBusy || status != 0
                }

            case _ where CanonEventType.objectAdded.contains(eventType) || CanonEventType.requestObjectTransfer.contains(eventType):
                result.picturesAdded += 1

            default:
                print("[PTP] Unknown event 0x\(String(eventType, radix: 16)) size=\(recordSize) at offset \(offset)")
            }

            offset += Int(recordSize)
            if offset % 4 != 0 {
                offset += 4 - (offset % 4)
            }
        }

        if !result.currentValues.isEmpty {
            print("[PTP] Event values: \(result.currentValues.map { "0x\(String($0.key, radix: 16))=0x\(String($0.value, radix: 16))" }.joined(separator: ", "))")
        }
        if !result.availableValues.isEmpty {
            print("[PTP] Available lists: \(result.availableValues.map { "0x\(String($0.key, radix: 16)): \($0.value.count) options" }.joined(separator: ", "))")
        }

        return result
    }

    // MARK: - ISO

    func setISO(_ value: UInt32) async throws {
        try await setProperty(.iso, value: value)
    }

    // MARK: - Shutter Speed

    func setShutterSpeed(_ value: UInt32) async throws {
        try await setProperty(.shutterSpeed, value: value)
    }

    // MARK: - Live View

    func enableLiveView() async throws {
        try await setProperty(.evfMode, value: 1)
        try await setProperty(.evfOutputDevice, value: 0x02)
    }

    func disableLiveView() async throws {
        try await setProperty(.evfOutputDevice, value: 0x00)
        try await setProperty(.evfMode, value: 0)
    }

    func getLiveViewFrame() async throws -> Data {
        try await sendCommand(
            operation: .getViewFinderData,
            parameters: [0x0010_0000]
        )
    }
}
