import Darwin
import Foundation
import os

/// Some G9N9N hardware/firmware batches send shortened BLE HID reports whose length
/// is shorter than their HID descriptor expects (for example 0x011B sending 2-byte
/// report 2 instead of 3 bytes, or FW 26.7 sending 1-byte report 1 instead of 2 bytes).
/// macOS BTLEServer logs the received payload before dropping it prior to IOHID.
///
/// When the user explicitly enables this compatibility option and manually installs
/// the `com.apple.bluetooth` logging configuration profile, this source reads those
/// dropped reports from `/usr/bin/log stream` and attributes them strictly to
/// configured Chromecast G9N9N peripherals.
enum BTLEServerReportLog {
    struct Report: Equatable, Sendable {
        let reportID: UInt32
        let data: Data
    }

    struct AttributedReport: Equatable, Sendable {
        let peripheral: UUID
        let reportID: UInt32
        let data: Data
        let isAmbiguousReleaseCancellation: Bool

        init(
            peripheral: UUID,
            reportID: UInt32,
            data: Data,
            isAmbiguousReleaseCancellation: Bool = false
        ) {
            self.peripheral = peripheral
            self.reportID = reportID
            self.data = data
            self.isAmbiguousReleaseCancellation = isAmbiguousReleaseCancellation
        }
    }

    struct RedactedObservation: Equatable, Sendable {
        let peripheral: UUID?
        let reportID: UInt32
    }

    enum Line: Equatable, Sendable {
        case indication(peripheral: UUID, timestamp: TimeInterval)
        case report(Report, timestamp: TimeInterval)
        case redactedReport(reportID: UInt32, timestamp: TimeInterval)
    }

    enum AttributedEvent: Equatable, Sendable {
        case report(AttributedReport)
        case redacted(RedactedObservation)
    }

    static let predicate =
        "subsystem == \"com.apple.bluetooth\" AND (" +
        "(process == \"BTLEServer\" AND eventMessage BEGINSWITH \"Updated input report for ID #\") OR " +
        "(process == \"bluetoothd\" AND " +
        "(eventMessage BEGINSWITH \"Dispatching GATT indication for device\" OR " +
        "eventMessage BEGINSWITH \"Dispatching GATT notification for device\") " +
        "AND eventMessage CONTAINS \"BTLEServer\"))"

    /// Maximum gap between bluetoothd's dispatch line and BTLEServer's report line.
    /// Observed gaps reach ~46 ms; keep a tight 100 ms correlation window to reduce
    /// cross-device overlap risk.
    static let attributionWindow: TimeInterval = 0.1

    /// Returns true only for BLE report shapes and button payloads emitted by Google ATVV
    /// ordinary button reports (standard Report ID 1/2 and ZTKA-IR57 compact Report ID 1/2).
    static func isValidG9N9NShortReport(_ report: Report) -> Bool {
        if ZTKAIR57Protocol.isValidShortReport(report) {
            return true
        }
        switch report.reportID {
        case 1:
            guard (1...2).contains(report.data.count) else { return false }
            if report.data.allSatisfy({ $0 == 0 }) {
                return true
            }
            for byte in report.data where byte != 0 {
                let decoded = [RemoteModel.chromecastVoiceRemote, .googleStreamerVoiceRemote]
                    .compactMap { model in
                        G9N9NProtocol.usages(
                            reportID: 1,
                            data: Data([byte]),
                            descriptor: G9N9NProtocol.indexedConsumerDescriptor,
                            payloadOnly: true,
                            model: model
                        )
                    }
                    .first(where: { $0.count == 1 })
                guard let decoded,
                      let usage = decoded.first,
                      RemoteButton.usageMap[usage] != nil
                else {
                    return false
                }
            }
            return true
        case 2:
            guard report.data.count == 2 else { return false }
            if report.data == Data([0, 0]) {
                return true
            }
            let usage = UInt16(report.data[0]) | (UInt16(report.data[1]) << 8)
            return G9N9NProtocol.consumerButton(for: usage, model: .chromecastVoiceRemote) != nil ||
                G9N9NProtocol.consumerButton(for: usage, model: .googleStreamerVoiceRemote) != nil
        default:
            return false
        }
    }

    private static let indicationPattern = try! NSRegularExpression(
        pattern: #"^Dispatching GATT (?:indication|notification) for device "([0-9A-Fa-f-]{36})" to session "#
    )
    private static let reportPattern = try! NSRegularExpression(
        pattern: #"^Updated input report for ID #(\d+): \{length = (\d+), bytes = 0x([0-9a-fA-F]+)\}$"#
    )
    private static let redactedPattern = try! NSRegularExpression(
        pattern: #"^Updated input report for ID #(\d+): <private>$"#
    )

    private static let timestampFormatterLock = OSAllocatedUnfairLock<DateFormatter>(initialState: {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        return formatter
    }())

    static func parseTimestamp(_ text: String) -> TimeInterval? {
        timestampFormatterLock.withLock { formatter in
            formatter.date(from: text)?.timeIntervalSince1970
        }
    }

    /// Parses one `log stream --style ndjson` line from `com.apple.bluetooth`.
    static func parse(ndjsonLine: String) -> Line? {
        guard let raw = ndjsonLine.data(using: .utf8) else { return nil }
        return parse(ndjsonData: raw)
    }

    static func parse(ndjsonData raw: Data) -> Line? {
        guard let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              (object["subsystem"] as? String) == "com.apple.bluetooth",
              let message = object["eventMessage"] as? String,
              let timestampText = object["timestamp"] as? String,
              let timestamp = parseTimestamp(timestampText)
        else { return nil }
        return parse(message: message, timestamp: timestamp)
    }

    static func parse(message: String, timestamp: TimeInterval) -> Line? {
        let range = NSRange(message.startIndex..., in: message)
        if let match = indicationPattern.firstMatch(in: message, range: range),
           let idRange = Range(match.range(at: 1), in: message),
           let peripheral = UUID(uuidString: String(message[idRange])) {
            return .indication(peripheral: peripheral, timestamp: timestamp)
        }
        if let match = redactedPattern.firstMatch(in: message, range: range),
           let idRange = Range(match.range(at: 1), in: message),
           let reportID = UInt32(message[idRange]) {
            return .redactedReport(reportID: reportID, timestamp: timestamp)
        }
        guard let match = reportPattern.firstMatch(in: message, range: range),
              let idRange = Range(match.range(at: 1), in: message),
              let lengthRange = Range(match.range(at: 2), in: message),
              let bytesRange = Range(match.range(at: 3), in: message),
              let reportID = UInt32(message[idRange]),
              let length = Int(message[lengthRange])
        else { return nil }

        let hex = message[bytesRange]
        // Long payloads are abbreviated by Foundation; only exact short payloads are usable.
        guard length > 0, length <= 16, hex.count == length * 2 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(length)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return .report(Report(reportID: reportID, data: Data(bytes)), timestamp: timestamp)
    }

    /// Pairs indication/notification and report lines, keeping only reports whose
    /// peripheral identity is verifiably attributed and part of `peripherals`.
    ///
    /// - Interleaved dispatch lines from multiple BLE peripherals within
    ///   `attributionWindow` make the following report ambiguous and are dropped.
    /// - Dispatch-less all-zero release reports are only accepted when strictly
    ///   one target remote is held, no other BLE peripheral has emitted any
    ///   indication since that press, and the release arrives within
    ///   `maxMissingDispatchReleaseWindow`.
    struct Attributor: Sendable {
        static let maxMissingDispatchReleaseWindow: TimeInterval = 10.0

        private struct HeldState: Sendable {
            var reportID: UInt32
            var maxLength: Int
            var pressedAt: TimeInterval
            var taintedByOtherPeripheral: Bool
        }

        private var pendingIndications: [(peripheral: UUID, timestamp: TimeInterval)] = []
        private var heldByPeripheral: [UUID: HeldState] = [:]
        private var lastActivityByPeripheral: [UUID: TimeInterval] = [:]
        private var lastUnattributedReportAt: TimeInterval?

        private mutating func pruneExpired(before timestamp: TimeInterval, peripherals: Set<UUID>) {
            if !pendingIndications.isEmpty {
                pendingIndications.removeAll { timestamp - $0.timestamp > BTLEServerReportLog.attributionWindow }
            }
            if !lastActivityByPeripheral.isEmpty,
               lastActivityByPeripheral.contains(where: { abs(timestamp - $0.value) > BTLEServerReportLog.attributionWindow }) {
                lastActivityByPeripheral = lastActivityByPeripheral.filter {
                    abs(timestamp - $0.value) <= BTLEServerReportLog.attributionWindow
                }
            }
            if let lastUnattributedReportAt,
               abs(timestamp - lastUnattributedReportAt) > BTLEServerReportLog.attributionWindow {
                self.lastUnattributedReportAt = nil
            }
            if !heldByPeripheral.isEmpty,
               heldByPeripheral.contains(where: { peripheral, held in
                   !peripherals.contains(peripheral) ||
                       timestamp < held.pressedAt ||
                       timestamp - held.pressedAt > Self.maxMissingDispatchReleaseWindow
               }) {
                heldByPeripheral = heldByPeripheral.filter { peripheral, held in
                    peripherals.contains(peripheral) &&
                        timestamp >= held.pressedAt &&
                        timestamp - held.pressedAt <= Self.maxMissingDispatchReleaseWindow
                }
            }
        }

        private mutating func recordUnattributedReportTaint(at timestamp: TimeInterval) {
            lastUnattributedReportAt = timestamp
            for heldPeripheral in heldByPeripheral.keys {
                heldByPeripheral[heldPeripheral]?.taintedByOtherPeripheral = true
            }
            pendingIndications.removeAll()
        }

        mutating func prunePeripherals(keeping peripherals: Set<UUID>) {
            heldByPeripheral = heldByPeripheral.filter { peripherals.contains($0.key) }
            pendingIndications.removeAll { !peripherals.contains($0.peripheral) }
        }

        private func hasConcurrentActivity(fromOtherThan peripheral: UUID, around timestamp: TimeInterval) -> Bool {
            lastActivityByPeripheral.contains { otherPeripheral, otherTime in
                otherPeripheral != peripheral && abs(timestamp - otherTime) <= BTLEServerReportLog.attributionWindow
            }
        }

        private func hasNonTargetActivity(among peripherals: Set<UUID>, around timestamp: TimeInterval) -> Bool {
            lastActivityByPeripheral.contains { peripheral, time in
                !peripherals.contains(peripheral) && abs(timestamp - time) <= BTLEServerReportLog.attributionWindow
            }
        }

        mutating func accept(
            _ line: Line,
            peripherals: Set<UUID>,
            onDrop: ((_ reason: String, _ report: Report) -> Void)? = nil
        ) -> AttributedEvent? {
            switch line {
            case let .indication(peripheral, timestamp):
                pruneExpired(before: timestamp, peripherals: peripherals)
                for heldPeripheral in heldByPeripheral.keys where heldPeripheral != peripheral {
                    heldByPeripheral[heldPeripheral]?.taintedByOtherPeripheral = true
                }
                lastActivityByPeripheral[peripheral] = timestamp
                pendingIndications.append((peripheral, timestamp))
                return nil

            case let .redactedReport(reportID, timestamp):
                pruneExpired(before: timestamp, peripherals: peripherals)
                let valid = pendingIndications.filter {
                    let delta = timestamp - $0.timestamp
                    return delta >= -0.005 && delta <= BTLEServerReportLog.attributionWindow
                }
                if !valid.isEmpty {
                    let distinct = Set(valid.map(\.peripheral))
                    if distinct.count > 1 {
                        pendingIndications.removeAll()
                        return nil
                    }
                    let matched = valid[0]
                    if let removeIndex = pendingIndications.firstIndex(where: {
                        $0.peripheral == matched.peripheral && $0.timestamp == matched.timestamp
                    }) {
                        pendingIndications.remove(at: removeIndex)
                    }
                    guard peripherals.contains(matched.peripheral),
                          !hasConcurrentActivity(fromOtherThan: matched.peripheral, around: timestamp)
                    else { return nil }
                    return .redacted(RedactedObservation(peripheral: matched.peripheral, reportID: reportID))
                }
                // Without the logging profile, bluetoothd also logs `<private>` for the
                // peripheral UUID so no indication line is matched.
                guard !peripherals.isEmpty,
                      reportID == 1 || reportID == 2,
                      !hasNonTargetActivity(among: peripherals, around: timestamp)
                else { return nil }
                return .redacted(RedactedObservation(peripheral: nil, reportID: reportID))

            case let .report(report, timestamp):
                pruneExpired(before: timestamp, peripherals: peripherals)
                let valid = pendingIndications.filter {
                    let delta = timestamp - $0.timestamp
                    return delta >= -0.005 && delta <= BTLEServerReportLog.attributionWindow
                }
                let isRelease = report.data.allSatisfy { $0 == 0 }
                guard BTLEServerReportLog.isValidG9N9NShortReport(report) else {
                    if valid.count == 1, !peripherals.contains(valid[0].peripheral) {
                        if let removeIndex = pendingIndications.firstIndex(where: {
                            $0.peripheral == valid[0].peripheral && $0.timestamp == valid[0].timestamp
                        }) {
                            pendingIndications.remove(at: removeIndex)
                        }
                    } else {
                        recordUnattributedReportTaint(at: timestamp)
                    }
                    return nil
                }
                if !valid.isEmpty {
                    let distinct = Set(valid.map(\.peripheral))
                    if distinct.count > 1 {
                        pendingIndications.removeAll()
                        // An all-zero release cannot trigger a button action. If exactly one
                        // held target peripheral is among the concurrent indications and matches
                        // the release shape, clear its held state rather than risking a stuck repeat.
                        if isRelease {
                            let matchingHeldTargets = distinct.filter { peripheral in
                                guard peripherals.contains(peripheral),
                                      let held = heldByPeripheral[peripheral]
                                else { return false }
                                return held.reportID == report.reportID &&
                                    (1...held.maxLength).contains(report.data.count)
                            }
                            if matchingHeldTargets.count == 1, let target = matchingHeldTargets.first {
                                heldByPeripheral.removeValue(forKey: target)
                                return .report(AttributedReport(
                                    peripheral: target,
                                    reportID: report.reportID,
                                    data: report.data,
                                    isAmbiguousReleaseCancellation: true
                                ))
                            }
                        }
                        if !heldByPeripheral.isEmpty || distinct.contains(where: { peripherals.contains($0) }) {
                            onDrop?("ambiguous_indications", report)
                        }
                        return nil
                    }
                    let matched = valid[0]
                    if let removeIndex = pendingIndications.firstIndex(where: {
                        $0.peripheral == matched.peripheral && $0.timestamp == matched.timestamp
                    }) {
                        pendingIndications.remove(at: removeIndex)
                    }
                    guard peripherals.contains(matched.peripheral) else {
                        return nil
                    }
                    let hasOtherActivity = hasConcurrentActivity(fromOtherThan: matched.peripheral, around: timestamp)
                    let hasUnattributedTaint = lastUnattributedReportAt.map {
                        abs(timestamp - $0) <= BTLEServerReportLog.attributionWindow
                    } ?? false
                    if hasOtherActivity || hasUnattributedTaint {
                        if isRelease,
                           let held = heldByPeripheral[matched.peripheral],
                           held.reportID == report.reportID,
                           (1...held.maxLength).contains(report.data.count) {
                            heldByPeripheral.removeValue(forKey: matched.peripheral)
                            return .report(AttributedReport(
                                peripheral: matched.peripheral,
                                reportID: report.reportID,
                                data: report.data,
                                isAmbiguousReleaseCancellation: true
                            ))
                        }
                        onDrop?(hasOtherActivity ? "concurrent_peripheral_activity" : "unattributed_report_taint", report)
                        return nil
                    }
                    track(report, for: matched.peripheral, at: timestamp)
                    return .report(AttributedReport(
                        peripheral: matched.peripheral,
                        reportID: report.reportID,
                        data: report.data
                    ))
                }
                guard isRelease else {
                    recordUnattributedReportTaint(at: timestamp)
                    if !heldByPeripheral.isEmpty {
                        onDrop?("missing_indication", report)
                    }
                    return nil
                }
                guard heldByPeripheral.count == 1,
                      let (candidate, held) = heldByPeripheral.first,
                      peripherals.contains(candidate)
                else {
                    if heldByPeripheral.count > 1 {
                        onDrop?("multiple_held_targets", report)
                    }
                    return nil
                }
                guard !held.taintedByOtherPeripheral else {
                    onDrop?("tainted_by_other_peripheral", report)
                    return nil
                }
                guard held.reportID == report.reportID,
                      (1...held.maxLength).contains(report.data.count),
                      timestamp >= held.pressedAt,
                      timestamp - held.pressedAt <= Self.maxMissingDispatchReleaseWindow
                else {
                    onDrop?("held_state_mismatch", report)
                    return nil
                }
                heldByPeripheral.removeValue(forKey: candidate)
                return .report(AttributedReport(
                    peripheral: candidate,
                    reportID: report.reportID,
                    data: report.data
                ))
            }
        }

        private mutating func track(_ report: Report, for peripheral: UUID, at timestamp: TimeInterval) {
            if report.data.allSatisfy({ $0 == 0 }) {
                heldByPeripheral.removeValue(forKey: peripheral)
            } else {
                let existing = heldByPeripheral[peripheral]
                let previousMax = existing?.reportID == report.reportID ? (existing?.maxLength ?? 0) : 0
                heldByPeripheral[peripheral] = HeldState(
                    reportID: report.reportID,
                    maxLength: max(previousMax, report.data.count),
                    pressedAt: timestamp,
                    taintedByOtherPeripheral: false
                )
            }
        }
    }

    struct LineBuffer {
        static let maxLineBytes = 256 * 1_024
        private var buffer = Data()
        private var discardingOversizedLine = false

        mutating func reset() {
            buffer.removeAll(keepingCapacity: false)
            discardingOversizedLine = false
        }

        mutating func append(
            _ chunk: Data,
            shouldContinue: () -> Bool = { true },
            onTruncated: () -> Void,
            onLine: (Data) -> Void
        ) {
            var remaining = chunk[...]
            if discardingOversizedLine {
                guard let newline = remaining.firstIndex(of: 0x0A) else { return }
                remaining = remaining[remaining.index(after: newline)...]
                discardingOversizedLine = false
            }
            if !remaining.isEmpty {
                buffer.append(contentsOf: remaining)
            }
            var cursor = buffer.startIndex
            while shouldContinue(),
                  cursor < buffer.endIndex,
                  let newline = buffer[cursor...].firstIndex(of: 0x0A) {
                let lineLength = buffer.distance(from: cursor, to: newline)
                let slice = buffer[cursor..<newline]
                cursor = buffer.index(after: newline)
                guard lineLength <= Self.maxLineBytes else {
                    onTruncated()
                    continue
                }
                onLine(Data(slice))
            }
            if cursor == buffer.endIndex {
                buffer.removeAll(keepingCapacity: true)
            } else if cursor > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<cursor)
            }
            if buffer.count > Self.maxLineBytes {
                buffer.removeAll(keepingCapacity: false)
                discardingOversizedLine = true
                onTruncated()
            }
        }
    }
}

/// Streams attributed reports from `/usr/bin/log stream`. Callbacks arrive on the main queue.
final class BTLEServerReportLogSource: @unchecked Sendable {
    private let targetPeripherals: OSAllocatedUnfairLock<Set<UUID>>
    private struct StreamState {
        var requested = false
        var id: UUID?
    }

    private let state = OSAllocatedUnfairLock(initialState: StreamState())
    private let onReport: @Sendable (BTLEServerReportLog.AttributedReport) -> Void
    private let onRedactedReport: @Sendable (BTLEServerReportLog.RedactedObservation) -> Void
    private let diagnosticLogger: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "RemoteBuddy.BTLEServerReportLog")
    private let makeProcess: @Sendable () -> Process
    private let maxConsecutiveQuickFailures: Int
    private let quickFailureWindow: TimeInterval
    private let restartDelay: @Sendable (Int) -> TimeInterval
    private let uptime: @Sendable () -> TimeInterval
    private var process: Process?
    private var output: FileHandle?
    private var readSource: DispatchSourceRead?
    private var stopped = true
    private var attributor = BTLEServerReportLog.Attributor()
    private var lineBuffer = BTLEServerReportLog.LineBuffer()
    private var restartCount = 0
    private var consecutiveQuickFailures = 0
    private var lastLaunchUptime: TimeInterval?
    private var circuitOpen = false

    init(
        peripherals: Set<UUID>,
        diagnosticLogger: @escaping @Sendable (String) -> Void,
        onReport: @escaping @Sendable (BTLEServerReportLog.AttributedReport) -> Void,
        onRedactedReport: @escaping @Sendable (BTLEServerReportLog.RedactedObservation) -> Void = { _ in },
        makeProcess: @escaping @Sendable () -> Process = BTLEServerReportLogSource.makeLogProcess,
        maxConsecutiveQuickFailures: Int = 5,
        quickFailureWindow: TimeInterval = 10.0,
        restartDelay: @escaping @Sendable (Int) -> TimeInterval = { min(30.0, Double($0)) },
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.targetPeripherals = OSAllocatedUnfairLock(initialState: peripherals)
        self.diagnosticLogger = diagnosticLogger
        self.onReport = onReport
        self.onRedactedReport = onRedactedReport
        self.makeProcess = makeProcess
        self.maxConsecutiveQuickFailures = max(1, maxConsecutiveQuickFailures)
        self.quickFailureWindow = max(0, quickFailureWindow)
        self.restartDelay = restartDelay
        self.uptime = uptime
    }

    deinit {
        Self.release(process: process, output: output, readSource: readSource, queue: queue)
    }

    func updatePeripherals(_ peripherals: Set<UUID>) {
        let previous = targetPeripherals.withLock { current in
            let old = current
            current = peripherals
            return old
        }
        let hasAddedPeripheral = !peripherals.subtracting(previous).isEmpty
        queue.async { [weak self] in
            guard let self else { return }
            self.attributor.prunePeripherals(keeping: peripherals)
            if hasAddedPeripheral {
                self.resetCircuitAndRelaunchIfOpen()
            }
        }
    }

    func notifyPeripheralReconnected(_ identifier: UUID) {
        guard targetPeripherals.withLock({ $0.contains(identifier) }) else { return }
        queue.async { [weak self] in
            self?.resetCircuitAndRelaunchIfOpen()
        }
    }

    private func resetCircuitAndRelaunchIfOpen() {
        guard circuitOpen,
              !stopped,
              process == nil,
              state.withLock({ $0.requested })
        else { return }
        circuitOpen = false
        consecutiveQuickFailures = 0
        restartCount = 0
        launch()
    }

    func start() {
        state.withLock { $0.requested = true }
        queue.async { [weak self] in
            guard let self, self.state.withLock({ $0.requested }), self.stopped else { return }
            self.stopped = false
            self.restartCount = 0
            self.consecutiveQuickFailures = 0
            self.lastLaunchUptime = nil
            self.circuitOpen = false
            self.launch()
        }
    }

    func stop() {
        state.withLock { $0 = StreamState() }
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            Self.release(process: self.process, output: self.output, readSource: self.readSource, queue: self.queue)
            self.process = nil
            self.output = nil
            self.readSource = nil
            self.attributor = BTLEServerReportLog.Attributor()
            self.lineBuffer.reset()
            self.consecutiveQuickFailures = 0
            self.lastLaunchUptime = nil
            self.circuitOpen = false
        }
    }

    @Sendable
    private static func makeLogProcess() -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = [
            "stream", "--style", "ndjson", "--level", "debug",
            "--predicate", BTLEServerReportLog.predicate,
        ]
        return process
    }

    private static func release(
        process: Process?,
        output: FileHandle?,
        readSource: DispatchSourceRead?,
        queue: DispatchQueue
    ) {
        output?.readabilityHandler = nil
        if let readSource {
            readSource.cancel()
        } else {
            try? output?.close()
        }
        guard let process else { return }
        guard process.isRunning else {
            process.terminationHandler = nil
            return
        }
        let pid = process.processIdentifier
        let exited = OSAllocatedUnfairLock(initialState: false)
        process.terminationHandler = { _ in
            exited.withLock { $0 = true }
        }
        process.terminate()
        if !process.isRunning {
            exited.withLock { $0 = true }
        }
        guard pid > 0, !exited.withLock({ $0 }) else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(150)) {
            if !exited.withLock({ $0 }) {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    private func launch() {
        guard !stopped, process == nil else { return }
        let id = UUID()
        guard state.withLock({ state in
            guard state.requested else { return false }
            state.id = id
            return true
        }) else { return }

        let process = makeProcess()
        let pipe = Pipe()
        let output = pipe.fileHandleForReading
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        lineBuffer.reset()
        attributor = BTLEServerReportLog.Attributor()
        lastLaunchUptime = uptime()
        do {
            try process.run()
            try? pipe.fileHandleForWriting.close()
            let fd = output.fileDescriptor
            let currentFlags = fcntl(fd, F_GETFL)
            if currentFlags >= 0 {
                _ = fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK)
            }
            let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            readSource.setEventHandler { [weak self] in
                self?.drainAvailableOutput(from: fd, streamID: id)
            }
            readSource.setCancelHandler {
                try? output.close()
            }
            process.terminationHandler = { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.processDidExit(streamID: id) }
            }
            self.process = process
            self.output = output
            self.readSource = readSource
            readSource.resume()
            diagnosticLogger("HID BTLE_LOG started")
        } catch {
            Self.release(process: process, output: output, readSource: nil, queue: queue)
            try? pipe.fileHandleForWriting.close()
            diagnosticLogger("HID BTLE_LOG launch_failed " + AppLogger.errorFields(error))
            handleStreamFailure(streamID: id, quickFailure: true)
        }
    }

    private func processDidExit(streamID: UUID) {
        guard state.withLock({ $0.id == streamID }) else { return }
        Self.release(process: process, output: output, readSource: readSource, queue: queue)
        process = nil
        output = nil
        readSource = nil
        let elapsed = lastLaunchUptime.map { uptime() - $0 } ?? 0
        handleStreamFailure(streamID: streamID, quickFailure: elapsed < quickFailureWindow)
    }

    private func drainAvailableOutput(from fd: Int32, streamID: UUID) {
        guard state.withLock({ $0.id == streamID }), process != nil, readSource != nil else { return }
        var chunk = Data(count: 16 * 1_024)
        let bytesRead = chunk.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return Darwin.read(fd, baseAddress, rawBuffer.count)
        }
        if bytesRead > 0 {
            chunk.count = bytesRead
            consume(chunk, streamID: streamID)
        } else if bytesRead == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
            readSource?.cancel()
            readSource = nil
            output = nil
        }
    }

    private func handleStreamFailure(streamID: UUID, quickFailure: Bool) {
        if quickFailure {
            consecutiveQuickFailures += 1
        } else {
            consecutiveQuickFailures = 0
        }
        if consecutiveQuickFailures >= maxConsecutiveQuickFailures {
            circuitOpen = true
            diagnosticLogger("HID BTLE_LOG circuit_open failures=\(consecutiveQuickFailures)")
            return
        }
        restartCount += 1
        let delay = max(0, restartDelay(restartCount))
        diagnosticLogger("HID BTLE_LOG exited restart_in=\(Int(delay))s")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.state.withLock({ $0.id == streamID }), !self.circuitOpen else { return }
            self.launch()
        }
    }

    private func consume(_ chunk: Data, streamID: UUID) {
        guard state.withLock({ $0.id == streamID }), process != nil else { return }
        lineBuffer.append(
            chunk,
            shouldContinue: { state.withLock { $0.id == streamID } },
            onTruncated: { diagnosticLogger("HID BTLE_LOG line_truncated") },
            onLine: { lineData in
                guard let parsed = BTLEServerReportLog.parse(ndjsonData: lineData)
                else { return }
                let targets = targetPeripherals.withLock { $0 }
                guard let event = attributor.accept(parsed, peripherals: targets, onDrop: { reason, report in
                    let isRelease = report.data.allSatisfy { $0 == 0 }
                    self.diagnosticLogger(
                        "HID BTLE_LOG report_dropped reason=\(reason) id=\(report.reportID) " +
                            "bytes=\(report.data.count) release=\(isRelease)"
                    )
                }) else { return }
                guard state.withLock({ $0.id == streamID }) else { return }
                switch event {
                case let .report(attributed):
                    restartCount = 0
                    consecutiveQuickFailures = 0
                    DispatchQueue.main.async { [weak self, onReport] in
                        guard let self, self.state.withLock({ $0.id == streamID }) else { return }
                        onReport(attributed)
                    }
                case let .redacted(observation):
                    DispatchQueue.main.async { [weak self, onRedactedReport] in
                        guard let self, self.state.withLock({ $0.id == streamID }) else { return }
                        onRedactedReport(observation)
                    }
                }
            }
        )
    }
}
