import CoreBluetooth
import Foundation

extension BluetoothRemoteBridge {
    @discardableResult
    func requestMicrophoneOpen() -> Bool {
        guard !systemSuspension.isSuspended else { return false }
        guard let generation = currentGeneration(),
              ATVVSessionGate.canOpenMicrophone(
                  phase: lifecycle,
                  generation: generation,
                  capabilitiesConfirmed: capabilitiesConfirmed,
                  sampleRate: capabilities.sampleRate,
                  microphoneClosePending: microphoneClosePending
              ),
              !microphoneOpened,
              !streaming,
              !microphoneClosePending
        else {
            AppLogger.shared.write("ATVV MIC_OPEN host_request_rejected")
            return false
        }
        let useCaptureMode = prefersCaptureModeMicrophoneOpen
        let submission = submitControlWrite(ATVVProtocol.microphoneOpen(
            version: capabilities.version,
            codec: capabilities.selectedCodec,
            mode: useCaptureMode ? .capture : .playback
        ))
        guard submission.isAccepted else {
            AppLogger.shared.write("ATVV MIC_OPEN host_request_write_failed submission=\(submission.logDescription)")
            return false
        }
        localMicrophoneCloseRequested = false
        cancelledMicrophoneOpenAt = nil
        microphoneOpened = true
        hostMicrophoneOpenSentAt = nowUptime()
        hostMicrophoneOpenUsedCaptureMode = useCaptureMode
        if useCaptureMode {
            cancelMicrophoneOpenFallback()
        } else {
            scheduleCaptureModeMicrophoneOpenFallback()
        }
        AppLogger.shared.write("ATVV MIC_OPEN host_request mode=\(useCaptureMode ? "capture" : "playback")")
        return true
    }

    /// Resends `MIC_OPEN` in Capture mode when the Playback-mode request got no `AUDIO_START`.
    func scheduleCaptureModeMicrophoneOpenFallback() {
        cancelMicrophoneOpenFallback()
        guard candidateFamily == .googleATVV,
              capabilities.version >= 0x0100,
              let generation = currentGeneration()
        else { return }
        microphoneOpenFallback = scheduleMicrophoneClose(ATVVProtocol.captureModeOpenFallbackDelay) { [weak self] in
            guard let self,
                  self.currentGeneration() == generation,
                  self.microphoneOpened,
                  !self.streaming,
                  !self.microphoneClosePending,
                  !self.systemSuspension.isSuspended
            else { return }
            self.microphoneOpenFallback = nil
            let submission = self.submitControlWrite(ATVVProtocol.microphoneOpen(
                version: self.capabilities.version,
                codec: self.capabilities.selectedCodec,
                mode: .capture
            ))
            guard submission.isAccepted else {
                AppLogger.shared.write(
                    "ATVV MIC_OPEN capture_mode_fallback_write_failed submission=\(submission.logDescription)"
                )
                return
            }
            self.hostMicrophoneOpenSentAt = self.nowUptime()
            self.hostMicrophoneOpenUsedCaptureMode = true
            AppLogger.shared.write("ATVV MIC_OPEN capture_mode_fallback")
        }
    }

    func cancelMicrophoneOpenFallback() {
        microphoneOpenFallback?.cancel()
        microphoneOpenFallback = nil
    }

    /// Whether an incoming `AUDIO_START` answers the latest host `MIC_OPEN`. Playback-mode
    /// answers report reason `0x00`; the `0C 01` fallback is answered with reason `0x03`
    /// on `A3 / 26.5`, so after the fallback only the timing identifies it.
    func isAnswerToHostMicrophoneOpen(interaction: UInt8?) -> Bool {
        guard let sentAt = hostMicrophoneOpenSentAt else { return false }
        if interaction == 0x00 { return true }
        return hostMicrophoneOpenUsedCaptureMode &&
            nowUptime() - sentAt <= ATVVProtocol.hostOpenAnswerWindow
    }

    func clearHostMicrophoneOpenRequest() {
        cancelMicrophoneOpenFallback()
        hostMicrophoneOpenSentAt = nil
        hostMicrophoneOpenUsedCaptureMode = false
    }

    /// Stream id written in `MIC_CLOSE` / `MIC_EXTEND`. `A3 / 26.5` reports a non-zero id for
    /// host-opened streams but only honours `0x00` for them, as the v1.0 spec defines.
    var microphoneCommandSessionID: UInt8 {
        hostOpenedStream ? ATVVProtocol.hostOpenedStreamID : sessionID
    }

    @discardableResult
    func requestMicrophoneExtend() -> Bool {
        guard microphoneOpened,
              streaming,
              !microphoneClosePending,
              let command = ATVVProtocol.microphoneExtend(
                  version: capabilities.version,
                  sessionID: microphoneCommandSessionID
              )
        else {
            AppLogger.shared.write("ATVV MIC_EXTEND rejected session=\(sessionID)")
            return false
        }
        let submission = submitControlWrite(command)
        guard submission.isAccepted else {
            AppLogger.shared.write(
                "ATVV MIC_EXTEND rejected session=\(sessionID) submission=\(submission.logDescription)"
            )
            return false
        }
        AppLogger.shared.write("ATVV MIC_EXTEND request session=\(sessionID)")
        return true
    }

    @discardableResult
    func requestMicrophoneClose() -> Bool {
        guard microphoneOpened || streaming || microphoneClosePending else { return true }
        localMicrophoneCloseRequested = true
        microphoneKeepalive?.cancel()
        microphoneKeepalive = nil
        cancelAudioStallWatchdog()
        cancelMicrophoneOpenFallback()
        let currentSession = sessionID
        let cancelledOpenAt = ATVVSessionGate.cancelledOpenUptime(
            microphoneOpened: microphoneOpened,
            streaming: streaming,
            now: nowUptime()
        )
        let submission = submitControlWrite(ATVVProtocol.microphoneClose(
            version: capabilities.version,
            sessionID: microphoneCommandSessionID
        ))
        let didWrite = submission.isAccepted
        if didWrite {
            microphoneOpened = false
            microphoneClosePending = false
            microphoneCloseSessionID = nil
            cancelMicrophoneCloseWatchdog()
            cancelledMicrophoneOpenAt = cancelledOpenAt
            if streaming {
                scheduleStreamStopWatchdog(for: currentSession)
            }
        } else {
            microphoneClosePending = true
            microphoneCloseSessionID = currentSession
            if cancelledMicrophoneOpenAt == nil {
                cancelledMicrophoneOpenAt = cancelledOpenAt
            }
            scheduleMicrophoneCloseWatchdog(for: currentSession)
            AppLogger.shared.write(
                "ATVV MIC_CLOSE write_failed session=\(currentSession) pending=true submission=\(submission.logDescription)"
            )
        }
        AppLogger.shared.write(
            "ATVV MIC_CLOSE request session=\(currentSession) written=\(didWrite) submission=\(submission.logDescription)"
        )
        return didWrite
    }

    func scheduleStreamStopWatchdog(for session: UInt8) {
        guard streamStopWatchdog == nil else { return }
        let generation = currentGeneration()
        let token = UUID()
        streamStopWatchdogToken = token
        streamStopWatchdog = scheduleMicrophoneClose(5) { [weak self] in
            guard let self,
                  self.streaming,
                  self.streamStopWatchdogToken == token,
                  self.currentGeneration() == generation,
                  self.sessionID == session
            else { return }
            AppLogger.shared.write("ATVV STREAM_STOP timeout reason=close_unacknowledged session=\(session)")
            self.handleRemoteStreamStop(reason: .closeUnacknowledged)
        }
    }

    func cancelStreamStopWatchdog() {
        streamStopWatchdogToken = nil
        streamStopWatchdog?.cancel()
        streamStopWatchdog = nil
    }

    func scheduleAudioStallWatchdog() {
        guard let timeout = audioStallTimeout,
              timeout > 0,
              streaming,
              !microphoneClosePending,
              streamStopWatchdog == nil,
              let generation = currentGeneration()
        else {
            cancelAudioStallWatchdog()
            return
        }
        lastAudioPacketAt = nowUptime()
        guard audioStallWatchdog == nil else { return }
        armAudioStallWatchdog(delay: timeout, timeout: timeout, generation: generation, session: sessionID)
    }

    private func armAudioStallWatchdog(
        delay: TimeInterval,
        timeout: TimeInterval,
        generation: UInt64,
        session: UInt8
    ) {
        let token = UUID()
        audioStallWatchdogToken = token
        audioStallWatchdog = scheduleMicrophoneClose(delay) { [weak self] in
            guard let self,
                  self.audioStallWatchdogToken == token,
                  self.currentGeneration() == generation,
                  self.streaming,
                  self.sessionID == session,
                  !self.microphoneClosePending,
                  self.streamStopWatchdog == nil
            else { return }
            let now = self.nowUptime()
            if let lastPacket = self.lastAudioPacketAt {
                let remaining = timeout - (now - lastPacket)
                if remaining > 0.01 {
                    self.armAudioStallWatchdog(
                        delay: remaining,
                        timeout: timeout,
                        generation: generation,
                        session: session
                    )
                    return
                }
            }
            self.cancelAudioStallWatchdog()
            let elapsedMilliseconds: Int
            if let startedAt = self.lastVoiceStartAt {
                elapsedMilliseconds = max(0, Int(((now - startedAt) * 1_000).rounded()))
            } else {
                elapsedMilliseconds = 0
            }
            let audioPackets = self.streamAudioPacketCount
            AppLogger.shared.write(
                "ATVV AUDIO stall_timeout session=\(session) timeout_s=\(Int(timeout.rounded())) " +
                    "elapsed_ms=\(elapsedMilliseconds) audio_packets=\(audioPackets)"
            )
            _ = self.requestMicrophoneClose()
            self.stopStreaming(reason: .audioStallTimeout)
        }
    }

    func cancelAudioStallWatchdog() {
        audioStallWatchdogToken = nil
        audioStallWatchdog?.cancel()
        audioStallWatchdog = nil
        lastAudioPacketAt = nil
    }

    func scheduleMicrophoneCloseWatchdog(for session: UInt8) {
        guard microphoneCloseWatchdog == nil else { return }
        let generation = currentGeneration()
        let token = UUID()
        microphoneCloseWatchdogToken = token
        microphoneCloseWatchdog = scheduleMicrophoneClose(5) { [weak self] in
            guard let self,
                  self.microphoneClosePending,
                  self.microphoneCloseWatchdogToken == token,
                  self.currentGeneration() == generation,
                  self.microphoneCloseSessionID == session
            else { return }
            AppLogger.shared.write("ATVV MIC_CLOSE timeout reason=close_retry_exhausted session=\(session)")
            self.microphoneOpened = false
            self.microphoneClosePending = false
            self.microphoneCloseSessionID = nil
            self.cancelMicrophoneCloseWatchdog()
            self.stopStreaming(reason: .closeRetryExhausted)
            self.scheduleReconnect()
        }
    }

    func cancelMicrophoneCloseWatchdog() {
        microphoneCloseWatchdogToken = nil
        microphoneCloseWatchdog?.cancel()
        microphoneCloseWatchdog = nil
    }

    func suspendVoiceTransferState() {
        recordStreamStop(reason: .systemSuspended)
        let needsReconnect = microphoneClosePending ||
            microphoneOpened ||
            acknowledgedWrites.hasPendingWork ||
            unacknowledgedWrites.hasPendingWork
        let wasStreaming = streaming
        let hadVoiceStartNotified = voiceStartNotified
        activeStreamSessionID = nil
        streamAudioPacketCount = 0
        microphoneOpened = false
        clearHostMicrophoneOpenRequest()
        hostOpenedStream = false
        audioDecoder.reset()
        if hadVoiceStartNotified {
            voiceStartNotified = false
            delegate?.bluetoothBridgeDidStopVoice(self, stop: BluetoothVoiceStop(self))
        }
        if wasStreaming {
            lastStopAt = nowUptime()
        }
        cancelAudioStallWatchdog()
        cancelMicrophoneCloseWatchdog()
        cancelStreamStopWatchdog()
        microphoneKeepalive?.cancel()
        microphoneKeepalive = nil
        microphoneKeepaliveCount = 0
        microphoneClosePending = false
        microphoneCloseSessionID = nil
        acknowledgedWrites.reset()
        unacknowledgedWrites.reset()
        if needsReconnect, shouldRun {
            AppLogger.shared.write("ATVV MIC_CLOSE suspended_incomplete result=reconnect_needed")
            scheduleReconnect()
        }
    }

    func resetSession(reason: BluetoothVoiceStopReason) {
        recordStreamStop(reason: reason)
        cancelAudioStallWatchdog()
        cancelMicrophoneCloseWatchdog()
        cancelStreamStopWatchdog()
        microphoneClosePending = false
        microphoneCloseSessionID = nil
        microphoneKeepalive?.cancel()
        microphoneKeepalive = nil
        microphoneKeepaliveCount = 0
        audioDecoder.reset()
        if voiceStartNotified {
            voiceStartNotified = false
            delegate?.bluetoothBridgeDidStopVoice(self, stop: BluetoothVoiceStop(self))
        }
        microphoneOpened = false
        localMicrophoneCloseRequested = false
        cancelledMicrophoneOpenAt = nil
        clearHostMicrophoneOpenRequest()
        hostOpenedStream = false
        sessionID = 0
        activeStreamSessionID = nil
        streamAudioPacketCount = 0
        lastVoiceStartAt = nil
        lastVoiceStopAt = nil
        lastVoiceStartIsPhysicalPress = false
    }

    static func controlWriteType(for properties: CBCharacteristicProperties) -> CBCharacteristicWriteType? {
        if properties.contains(.write) { return .withResponse }
        if properties.contains(.writeWithoutResponse) { return .withoutResponse }
        return nil
    }

    func submitControlWrite(_ data: Data) -> ATVVCommandSubmission {
#if DEBUG
        if let testingControlWriteHandler {
            return testingControlWriteHandler(data) ? .accepted : .rejected(.queueRejected)
        }
#endif
        guard peripheral != nil else { return .rejected(.missingPeripheral) }
        guard let transmitCharacteristic else { return .rejected(.missingCharacteristic) }
        guard let type = Self.controlWriteType(for: transmitCharacteristic.properties) else {
            return .rejected(.unsupportedProperties)
        }
        let accepted = type == .withResponse
            ? acknowledgedWrites.enqueue(data)
            : unacknowledgedWrites.enqueue(data)
        return accepted ? .accepted : .rejected(.queueRejected)
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        submitControlWrite(data).isAccepted
    }

    func handleWriteReady(peripheral: CBPeripheral, generation: UInt64) {
        guard shouldRun, isCurrent(peripheral), currentGeneration() == generation else { return }
        unacknowledgedWrites.pump()
        if microphoneClosePending, microphoneCloseSessionID == sessionID {
            _ = requestMicrophoneClose()
        }
    }

    func handleWriteResponse(peripheral: CBPeripheral, generation: UInt64,
                             characteristic: CBCharacteristic, error: Error?) {
        guard shouldRun, isCurrent(peripheral), currentGeneration() == generation,
              characteristic === transmitCharacteristic else { return }
        acknowledgedWrites.acknowledge(success: error == nil)
        if microphoneClosePending, microphoneCloseSessionID == sessionID {
            _ = requestMicrophoneClose()
        }
    }

    func closeMicrophoneIfNeeded() {
        _ = requestMicrophoneClose()
    }

    func closeMicrophoneForManualReset() {
        if microphoneOpened || streaming || microphoneClosePending {
            _ = requestMicrophoneClose()
            return
        }
        if hostMicrophoneOpenSentAt != nil {
            cancelMicrophoneOpenFallback()
            cancelledMicrophoneOpenAt = nowUptime()
            AppLogger.shared.write(
                "ATVV MIC_CLOSE manual_reset_deferred_open session=\(sessionID)"
            )
        }
    }

    func requestCapabilitiesIfPossible() {
        guard let generation = currentGeneration(),
              lifecycle.acceptsInitializationCallback(generation: generation)
        else { return }
        guard transmitCharacteristic != nil,
              let audioCharacteristic,
              let controlCharacteristic,
              subscribedUUIDs.contains(audioCharacteristic.uuid),
              subscribedUUIDs.contains(controlCharacteristic.uuid),
              let peripheral
        else { return }
        guard !capabilitiesRequested else { return }
        let capsSubmission = submitControlWrite(ATVVProtocol.getCapabilitiesV10)
        if !capsSubmission.isAccepted {
            AppLogger.shared.write("ATVV CAPABILITIES write_failed submission=\(capsSubmission.logDescription)")
            if candidateFamily == .googleATVV {
                failInitialization(LocalizedMessage("google.remote.unconfirmed_identity"))
            } else {
                scheduleReconnect(bypassCachedTarget: currentAttemptUsesCachedTarget)
            }
            return
        }
        capabilitiesRequested = true
        lifecycle = .awaitingCapabilities(generation)
        state = .discovering
        AppLogger.shared.write("ATVV CAPABILITIES requested name=\(AppLogger.deviceName(peripheral.name ?? "MI RC"))")
        scheduleCapabilitiesRetry(generation: generation)
    }

    func scheduleCapabilitiesRetry(generation: UInt64, after explicitDelay: TimeInterval? = nil) {
        capabilitiesRetryWorkItem?.cancel()
        capabilitiesRetryWorkItem = nil
        guard let delay = explicitDelay ?? BluetoothCapabilitiesRetryPolicy.nextDelay(afterAttempt: capabilitiesRetryAttempt) else {
            capabilitiesRetryToken = nil
            return
        }
        let token = UUID()
        capabilitiesRetryToken = token
        capabilitiesRetryWorkItem = scheduleCapabilitiesRetryOp(delay) { [weak self] in
            self?.performCapabilitiesRetry(generation: generation, token: token)
        }
    }

    func performCapabilitiesRetry(generation: UInt64, token: UUID) {
        guard capabilitiesRetryToken == token else { return }
        capabilitiesRetryToken = nil
        capabilitiesRetryWorkItem = nil
        guard shouldRun,
              !systemSuspension.isSuspended,
              currentGeneration() == generation,
              lifecycle == .awaitingCapabilities(generation),
              !capabilitiesConfirmed
        else { return }
        if acknowledgedWrites.hasPendingWork || unacknowledgedWrites.hasPendingWork {
            let deferral = capabilitiesRetryDeferralCount + 1
            capabilitiesRetryDeferralCount = deferral
            guard deferral <= BluetoothCapabilitiesRetryPolicy.maximumDeferrals else {
                AppLogger.shared.write(
                    "ATVV CAPABILITIES retry_deferred_exhausted deferrals=\(deferral - 1) reason=write_in_flight"
                )
                return
            }
            AppLogger.shared.write(
                "ATVV CAPABILITIES retry_deferred count=\(deferral) reason=write_in_flight"
            )
            scheduleCapabilitiesRetry(
                generation: generation,
                after: BluetoothCapabilitiesRetryPolicy.deferredRetryDelay
            )
            return
        }
        capabilitiesRetryDeferralCount = 0
        let attempt = capabilitiesRetryAttempt + 1
        capabilitiesRetryAttempt = attempt
        let submission = submitControlWrite(ATVVProtocol.getCapabilitiesV10)
        if submission.isAccepted {
            AppLogger.shared.write(
                "ATVV CAPABILITIES retry attempt=\(attempt) name=\(AppLogger.deviceName(peripheral?.name ?? "MI RC"))"
            )
        } else {
            AppLogger.shared.write(
                "ATVV CAPABILITIES retry_write_failed attempt=\(attempt) submission=\(submission.logDescription)"
            )
        }
        scheduleCapabilitiesRetry(generation: generation)
    }

    func cancelCapabilitiesRetry() {
        capabilitiesRetryToken = nil
        capabilitiesRetryWorkItem?.cancel()
        capabilitiesRetryWorkItem = nil
        capabilitiesRetryAttempt = 0
        capabilitiesRetryDeferralCount = 0
    }

    func handleControl(_ data: Data) {
        let bytes = Array(data)
        guard let opcode = bytes.first,
              let generation = currentGeneration()
        else { return }

        if let diagnostic = ATVVProtocol.inboundControlDiagnostic(bytes) {
            AppLogger.shared.write(
                "ATVV CONTROL in peripheral=\(peripheral?.identifier.uuidString ?? "unknown") " +
                    "generation=\(generation) session=\(sessionID) \(diagnostic)"
            )
        }
        switch opcode {
        case 0x0B:
            guard lifecycle.acceptsCapabilities(generation: generation) else {
                AppLogger.shared.write("ATVV CAPS ignored_stale_phase")
                return
            }
            guard let parsed = ATVVCapabilities.parse(data, allowingLegacyLayout: candidateFamily != .googleATVV) else {
                failInitialization(LocalizedMessage("connection.error.invalid_voice_response"))
                return
            }
            if candidateFamily == .googleATVV && !googleReadiness.acceptCapabilities(parsed) {
                rejectUnsupportedAudio(LocalizedMessage("google.remote.unsupported_protocol"))
                return
            }
            if candidateFamily == .t1Remote && !t1Readiness.acceptCapabilities(parsed) {
                rejectUnsupportedAudio(LocalizedMessage("connection.error.unsupported_16khz_codec"))
                return
            }
            deviceInformation.capabilities = parsed
            capabilities = parsed
            AppLogger.shared.write(
                "ATVV CAPS version=\(parsed.version) codec=\(parsed.selectedCodec) frame=\(parsed.frameSize) " +
                    "rate=\(Int(parsed.sampleRate)) format=\(parsed.frameFormat.rawValue)"
            )
            if !ATVVProtocol.supportsAudio(sampleRate: parsed.sampleRate) ||
                !ATVVProtocol.supportsFrameSize(parsed.frameSize) {
                rejectUnsupportedAudio(LocalizedMessage("connection.error.unsupported_codec"))
                return
            }
            capabilitiesConfirmed = true
            cancelCapabilitiesRetry()
            finishInitializationIfReady(generation: generation)
        case 0x08:
            guard lifecycle.acceptsProtocolData(generation: generation) else { return }
            let toggleStopRequested = delegate?.bluetoothBridgeShouldCloseStreamingOnRemoteOpenRequest(self) ?? false
            if ATVVSessionGate.shouldCloseStreamingOnRemoteOpenRequest(
                isT1Candidate: candidateFamily == .t1Remote,
                isStreaming: streaming,
                allowsToggleStop: toggleStopRequested
            ) {
                if toggleStopRequested {
                    if delegate?.bluetoothBridgeIsClosingToggleVoice(self) == true,
                       streamStopWatchdog != nil || microphoneClosePending || !microphoneOpened {
                        AppLogger.shared.write("ATVV MIC_OPEN toggle_close_already_pending")
                        return
                    }
                    delegate?.bluetoothBridgeDidRequestStopToggleVoice(self)
                }
                if requestMicrophoneClose() {
                    let reason = candidateFamily == .t1Remote ? "t1_second_press" : "toggle_second_press"
                    AppLogger.shared.write("ATVV MIC_CLOSE requested reason=\(reason)")
                } else {
                    AppLogger.shared.write("ATVV MIC_OPEN toggle_close_already_pending")
                }
                return
            }
            guard requestMicrophoneOpen() else {
                AppLogger.shared.write("ATVV MIC_OPEN remote_request_ignored")
                return
            }
            AppLogger.shared.write("ATVV MIC_OPEN remote_request")
        case 0x04:
            if candidateFamily == .googleATVV && (bytes.count < 4 || (bytes[2] != 0x01 && bytes[2] != 0x02)) {
                _ = requestMicrophoneClose()
                stopStreaming(reason: .unsupportedCodec)
                return
            }
            guard ATVVSessionGate.canOpenMicrophone(
                phase: lifecycle,
                generation: generation,
                capabilitiesConfirmed: capabilitiesConfirmed,
                sampleRate: capabilities.sampleRate,
                microphoneClosePending: microphoneClosePending
            ) else {
                AppLogger.shared.write("ATVV STREAM_START ignored_not_ready")
                return
            }
            var candidate = capabilities
            if bytes.count >= 3 {
                let codec = bytes[2]
                guard codec == 0x01 || codec == 0x02 else {
                    rejectUnsupportedAudio(LocalizedMessage("connection.error.unsupported_codec"))
                    return
                }
                candidate = ATVVCapabilities(
                    version: capabilities.version,
                    codecs: capabilities.codecs,
                    // AUDIO_START describes this press, not the negotiated button capability.
                    interaction: capabilities.interaction,
                    frameSize: capabilities.frameSize,
                    selectedCodec: codec,
                    sampleRate: codec == 0x02 ? 16_000 : 8_000
                )
            }
            guard ATVVProtocol.supportsAudio(sampleRate: candidate.sampleRate) else {
                rejectUnsupportedAudio(LocalizedMessage("connection.error.unsupported_codec"))
                return
            }
            let incomingInteraction: UInt8? = bytes.count >= 2 ? bytes[1] : nil
            let explicitSessionID: UInt8? = bytes.count >= 4 ? bytes[3] : nil
            let receivedSessionID = explicitSessionID ?? sessionID
            let answersHostOpen = isAnswerToHostMicrophoneOpen(interaction: incomingInteraction)
            if answersHostOpen {
                if hostMicrophoneOpenUsedCaptureMode, !prefersCaptureModeMicrophoneOpen {
                    prefersCaptureModeMicrophoneOpen = true
                    AppLogger.shared.write("ATVV MIC_OPEN capture_mode_preferred")
                }
                clearHostMicrophoneOpenRequest()
            }
            if (answersHostOpen && cancelledMicrophoneOpenAt != nil) ||
                ATVVSessionGate.shouldIgnoreStreamAfterCancelledOpen(
                    cancelledAt: cancelledMicrophoneOpenAt,
                    now: nowUptime()
                ) {
                if answersHostOpen {
                    cancelledMicrophoneOpenAt = nil
                }
                write(ATVVProtocol.microphoneClose(
                    version: capabilities.version,
                    sessionID: answersHostOpen ? ATVVProtocol.hostOpenedStreamID : receivedSessionID
                ))
                AppLogger.shared.write(
                    "ATVV STREAM_START ignored_cancelled session=\(receivedSessionID)"
                )
                return
            }
            cancelledMicrophoneOpenAt = nil
            if delegate?.bluetoothBridgeShouldStopToggleVoiceOnRemoteAudioStart(
                self,
                interaction: answersHostOpen ? 0x00 : incomingInteraction,
                incomingSessionID: explicitSessionID
            ) == true {
                let alreadyClosing = delegate?.bluetoothBridgeIsClosingToggleVoice(self) == true
                if alreadyClosing,
                   explicitSessionID == nil || explicitSessionID == sessionID,
                   streamStopWatchdog != nil || microphoneClosePending || !microphoneOpened {
                    AppLogger.shared.write(
                        "ATVV STREAM_START ignored_closing session=\(receivedSessionID)"
                    )
                    return
                }
                if alreadyClosing, explicitSessionID != nil, explicitSessionID != sessionID {
                    // Re-arm the close watchdog when the remote bumps sessionID mid-close.
                    cancelStreamStopWatchdog()
                }
                sessionID = receivedSessionID
                hostOpenedStream = answersHostOpen
                if let explicitSessionID { activeStreamSessionID = explicitSessionID }
                delegate?.bluetoothBridgeDidRequestStopToggleVoice(self)
                if !streaming && hostMicrophoneOpenSentAt != nil {
                    // MIC_OPEN is still in flight; writing MIC_CLOSE now triggers a 0x0C refusal
                    // on G9N9N firmware. Keep hostMicrophoneOpenSentAt intact so the delayed
                    // reply is recognized and closed via shouldIgnoreStreamAfterCancelledOpen.
                    microphoneOpened = false
                    cancelMicrophoneOpenFallback()
                    cancelledMicrophoneOpenAt = nowUptime()
                    AppLogger.shared.write(
                        "ATVV MIC_CLOSE deferred reason=toggle_second_press_audio_start_open_in_flight " +
                            "session=\(receivedSessionID)"
                    )
                    return
                }
                let didClose = requestMicrophoneClose()
                if !streaming {
                    cancelledMicrophoneOpenAt = nowUptime()
                }
                AppLogger.shared.write(
                    "ATVV MIC_CLOSE requested reason=toggle_second_press_audio_start " +
                        "session=\(receivedSessionID) written=\(didClose)"
                )
                return
            }
            if ATVVStreamStartPolicy.shouldReplaceStream(
                isStreaming: streaming,
                activeSessionID: activeStreamSessionID,
                incomingSessionID: explicitSessionID
            ) {
                stopStreaming(reason: .sessionReplaced)
            }
            capabilities = candidate
            deviceInformation.capabilities = candidate
            let initiatedByPhysicalPress = microphoneOpened || incomingInteraction == 0x03
            sessionID = receivedSessionID
            hostOpenedStream = answersHostOpen
            if let explicitSessionID { activeStreamSessionID = explicitSessionID }
            startStreaming(initiatedByPhysicalPress: initiatedByPhysicalPress)
            if answersHostOpen {
                AppLogger.shared.write(
                    "ATVV MIC_OPEN answered session=\(receivedSessionID) " +
                        "interaction=\(incomingInteraction.map { String(format: "0x%02X", $0) } ?? "none")"
                )
            }
        case 0x00:
            guard lifecycle.acceptsProtocolData(generation: generation) else { return }
            let stopReason: BluetoothVoiceStopReason = (bytes.count > 1 && bytes[1] == 0x00)
                ? .localStop
                : .remoteNotification
            handleRemoteStreamStop(reason: stopReason)
        case 0x0C:
            guard candidateFamily != .xiaomi, lifecycle.acceptsProtocolData(generation: generation) else { return }
            let isBenignCloseRace = localMicrophoneCloseRequested ||
                ATVVSessionGate.shouldIgnoreStreamAfterCancelledOpen(
                    cancelledAt: cancelledMicrophoneOpenAt,
                    now: nowUptime()
                )
            if isBenignCloseRace {
                let preservedHostOpenSentAt = hostMicrophoneOpenSentAt
                let preservedHostOpenCaptureMode = hostMicrophoneOpenUsedCaptureMode
                let preservedCancelledOpenAt = cancelledMicrophoneOpenAt
                AppLogger.shared.write(
                    "ATVV MIC_REFUSED ignored_during_close session=\(sessionID) " +
                        "local_close=\(localMicrophoneCloseRequested) " +
                        "cancelled_open=\(preservedCancelledOpenAt != nil)"
                )
                handleRemoteStreamStop(reason: .remoteMicrophoneRefused)
                if let preservedHostOpenSentAt, let preservedCancelledOpenAt {
                    hostMicrophoneOpenSentAt = preservedHostOpenSentAt
                    hostMicrophoneOpenUsedCaptureMode = preservedHostOpenCaptureMode
                    cancelledMicrophoneOpenAt = preservedCancelledOpenAt
                }
                return
            }
            handleRemoteStreamStop(reason: .remoteMicrophoneRefused)
            state = .failed(
                candidateFamily == .t1Remote
                    ? LocalizedMessage("t1.remote.microphone_refused")
                    : LocalizedMessage("google.remote.microphone_refused")
            )
            scheduleReconnect(bypassCachedTarget: true)
        case 0x0A:
            guard lifecycle.acceptsProtocolData(generation: generation) else { return }
            guard bytes.count >= 7 else { return }
            let predictorBits = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
            let predictor = Int(Int16(bitPattern: predictorBits))
            audioDecoder.synchronize(predictor: predictor, stepIndex: Int(bytes[6]))
        default:
            break
        }
    }

    func finishInitializationIfReady(generation: UInt64) {
        guard ATVVSessionGate.canTransitionToReady(
            capabilitiesConfirmed: capabilitiesConfirmed,
            isGoogleCandidate: candidateFamily == .googleATVV,
            googleReady: googleReadiness.isReady,
            isT1Candidate: candidateFamily == .t1Remote,
            t1Ready: t1Readiness.isReady,
            modelFormatResolved: modelFormatResolved
        ),
        lifecycle == .awaitingCapabilities(generation), let peripheral else { return }
        if candidateFamily == .t1Remote && t1Readiness.isReady && identifiedModel == nil {
            identifiedModel = .t1Remote
            delegate?.bluetoothBridge(self, didIdentifyRemoteModel: .t1Remote)
        }
        initializationTimeoutWorkItem?.cancel()
        initializationTimeoutWorkItem = nil
        cancelCapabilitiesRetry()
        reconnectPolicy.reset()
        systemConnectedWakeGate.reset()
        currentAttemptUsesCachedTarget = false
        lifecycle = .ready(generation)
        finishRemoteWakeRecovery(result: "ready")
        let fallbackName = switch candidateFamily {
        case .googleATVV: identifiedModel == .googleStreamerVoiceRemote ? "GY3LE" : "G9N9N"
        case .t1Remote: "T1-Remote"
        case .xiaomi: "MI RC"
        }
        state = .ready(peripheral.name ?? fallbackName)
    }

    func scheduleMicrophoneKeepalive() {
        microphoneKeepalive?.cancel()
        microphoneKeepalive = nil
        guard candidateFamily != .xiaomi, streaming, !microphoneClosePending,
              streamStopWatchdog == nil,
              let generation = currentGeneration() else { return }
        microphoneKeepalive = scheduleMicrophoneClose(TimeInterval(VoiceAutoStopDuration.keepaliveIntervalSeconds)) { [weak self] in
            guard let self, self.streaming, !self.microphoneClosePending,
                  self.streamStopWatchdog == nil,
                  self.currentGeneration() == generation else { return }
            if self.microphoneKeepaliveCount >= self.maxMicrophoneKeepaliveExtensions {
                AppLogger.shared.write(
                    "ATVV MIC_EXTEND limit_reached session=\(self.sessionID) max_minutes=\(self.settings.voiceAutoStopDuration.minutes)"
                )
                _ = self.requestMicrophoneClose()
                return
            }
            self.microphoneKeepaliveCount += 1
            _ = self.requestMicrophoneExtend()
            self.scheduleMicrophoneKeepalive()
        }
    }

    func startStreaming(initiatedByPhysicalPress: Bool = true) {
        guard !systemSuspension.isSuspended || streaming else {
            _ = requestMicrophoneClose()
            return
        }
        guard !streaming else { return }
        clearHostMicrophoneOpenRequest()
        lastVoiceStopReason = nil
        streamStopRecorded = false
        localMicrophoneCloseRequested = false
        cancelStreamStopWatchdog()
        microphoneKeepaliveCount = 0
        let partialFrameBytes = audioDecoder.pendingByteCount
        if partialFrameBytes > 0 {
            AppLogger.shared.write(
                "ATVV FRAME discarded session=\(sessionID) reason=stream_start " +
                    "streaming_before=\(streaming) partial_frame_bytes=\(partialFrameBytes)"
            )
        }
        let capturedStartAt = nowUptime()
        guard audioDecoder.beginStream(onStart: { [weak self] in
            guard let self else { return }
            self.voiceStartNotified = true
            self.delegate?.bluetoothBridgeDidStartVoice(self)
        }) else { return }
        streamAudioPacketCount = 0
        lastVoiceStartAt = capturedStartAt
        lastVoiceStopAt = nil
        lastVoiceStartIsPhysicalPress = initiatedByPhysicalPress
        lastStopAt = nil
        microphoneOpened = true
        scheduleMicrophoneKeepalive()
        scheduleAudioStallWatchdog()
        AppLogger.shared.write("ATVV STREAM START session=\(sessionID)")
    }

    func recordStreamStop(reason: BluetoothVoiceStopReason) {
        guard streaming || voiceStartNotified, !streamStopRecorded else { return }
        streamStopRecorded = true
        if lastVoiceStopAt == nil {
            lastVoiceStopAt = nowUptime()
        }
        lastVoiceStopReason = reason
        voiceDiagnosticLogger(
            "ATVV STREAM STOP session=\(sessionID) reason=\(reason.rawValue) " +
                "close_requested=\(localMicrophoneCloseRequested) " +
                "partial_frame_bytes=\(audioDecoder.pendingByteCount)"
        )
    }

    func stopStreaming(reason: BluetoothVoiceStopReason) {
        recordStreamStop(reason: reason)
        let stop = BluetoothVoiceStop(self)
        activeStreamSessionID = nil
        streamAudioPacketCount = 0
        microphoneKeepalive?.cancel()
        microphoneKeepalive = nil
        microphoneKeepaliveCount = 0
        cancelAudioStallWatchdog()
        cancelStreamStopWatchdog()
        guard streaming else { return }
        let gain = settings.gainDB(forBluetoothIdentifier: deviceIdentifier)
        audioDecoder.endStream(
            frameSize: capabilities.frameSize,
            sampleRate: capabilities.sampleRate,
            frameFormat: capabilities.frameFormat,
            gainDB: gain,
            onDecoded: { [weak self] samples in
                guard let self else { return }
                self.delegate?.bluetoothBridge(self, didDecode: samples)
            },
            onStop: { [weak self] in
                guard let self else { return }
                self.voiceStartNotified = false
                self.delegate?.bluetoothBridgeDidStopVoice(self, stop: stop)
            }
        )
        lastStopAt = nowUptime()
    }

    func handleRemoteStreamStop(reason: BluetoothVoiceStopReason) {
        recordStreamStop(reason: reason)
        clearHostMicrophoneOpenRequest()
        hostOpenedStream = false
        microphoneOpened = false
        microphoneClosePending = false
        microphoneCloseSessionID = nil
        cancelMicrophoneCloseWatchdog()
        cancelStreamStopWatchdog()
        stopStreaming(reason: reason)
        localMicrophoneCloseRequested = false
    }

    func handleAudio(_ data: Data) {
        guard let generation = currentGeneration(),
              ATVVSessionGate.canOpenMicrophone(
                phase: lifecycle,
                generation: generation,
                capabilitiesConfirmed: capabilitiesConfirmed,
                sampleRate: capabilities.sampleRate,
                microphoneClosePending: microphoneClosePending
              )
        else {
            AppLogger.shared.write("ATVV AUDIO ignored_not_ready")
            return
        }
        if ATVVSessionGate.shouldIgnoreStreamAfterCancelledOpen(
            cancelledAt: cancelledMicrophoneOpenAt,
            now: nowUptime()
        ) {
            AppLogger.shared.write("ATVV AUDIO ignored_cancelled_open")
            return
        }
        cancelledMicrophoneOpenAt = nil
        if !streaming {
            let receivedAt = nowUptime()
            let cooldown = ATVVSessionGate.audioAfterStopCooldown(isT1Candidate: candidateFamily == .t1Remote)
            if let lastStopAt, ATVVSessionGate.shouldIgnoreAudioAfterStop(
                stoppedAt: lastStopAt,
                now: receivedAt,
                cooldown: cooldown
            ) {
                let delayMilliseconds = max(
                    0,
                    Int(((receivedAt - lastStopAt) * 1_000).rounded())
                )
                AppLogger.shared.write(
                    "ATVV AUDIO ignored_after_stop session=\(sessionID) " +
                        "delay_ms=\(delayMilliseconds) bytes=\(data.count)"
                )
                return
            }
            startStreaming(initiatedByPhysicalPress: microphoneOpened || capabilities.interaction == 0x03)
            AppLogger.shared.write("ATVV STREAM implicit_audio_race")
        }
        streamAudioPacketCount += 1
        scheduleAudioStallWatchdog()

        let accepted = audioDecoder.append(
            data,
            frameSize: capabilities.frameSize,
            sampleRate: capabilities.sampleRate,
            frameFormat: capabilities.frameFormat,
            gainDB: settings.gainDB(forBluetoothIdentifier: deviceIdentifier)
        ) { [weak self] samples in
            guard let self else { return }
            self.delegate?.bluetoothBridge(self, didDecode: samples)
        }
        if !accepted {
            AppLogger.shared.write("ATVV AUDIO rejected reason=decode_backlog")
            _ = requestMicrophoneClose()
            stopStreaming(reason: .decodeBacklog)
        }
    }

    func rejectUnsupportedAudio(_ message: LocalizedMessage) {
        state = .failed(message)
        closeMicrophoneIfNeeded()
        resetSession(reason: .unsupportedAudio)
        scheduleReconnect(bypassCachedTarget: true)
    }

    func failInitialization(_ message: LocalizedMessage) {
        let generationText = currentGeneration().map(String.init) ?? "none"
        let peripheralState = peripheral.map { String($0.state.rawValue) } ?? "none"
        AppLogger.shared.write(
            "BLE INITIALIZATION failed reason=\(message.key) phase=\(lifecycle) " +
                "generation=\(generationText) peripheral_state=\(peripheralState)"
        )
        state = .failed(message)
        resetSession(reason: .initializationFailed)
        scheduleReconnect(bypassCachedTarget: true)
    }
}
