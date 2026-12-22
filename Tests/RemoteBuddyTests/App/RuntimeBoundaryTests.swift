import AppKit
import CoreAudio
import Foundation
import Testing
@testable import RemoteBuddy

@Suite("Runtime boundaries")
@MainActor
struct RuntimeBoundaryTests {
    private func values() -> UserDefaults {
        EphemeralUserDefaults()
    }

    @Test(arguments: [OnboardingStep.remote, .controls])
    func validationObservesButtonsWithoutExecutingConfiguredActions(step: OnboardingStep) {
        let defaults = values()
        let settings = AppSettings(defaults: defaults)
        settings.setAction(.commandQuit, for: .right)
        let profile = UUID()
        var observed = 0
        var actions = 0
        let monitor = HIDRemoteMonitor(settings: settings, profileID: profile,
            runtimePermissions: { true }, actionPerformer: { _, _, _ in actions += 1; return true },
            diagnosticLogger: { _ in })
        monitor.onButtonPressed = { _, _, _ in
            observed += 1
            return (profile, !OnboardingControlValidationPolicy.suppressConfiguredActions(at: step, source: .xiaomiRemote))
        }
        monitor.connectSimulatedDevice(fingerprint: "test", profileID: profile)
        let usage = RemoteButton.right.hidUsage
        monitor.handleSimulatedReport(reportID: 1, data: Data([UInt8(usage & 255), UInt8(usage >> 8)]))
        monitor.handleSimulatedReport(reportID: 1, data: Data([0, 0]))
        #expect(observed == 1)
        #expect(actions == 0)
        monitor.disconnectSimulatedDevice()
        #expect(!OnboardingControlValidationPolicy.suppressConfiguredActions(at: .voiceTest, source: .xiaomiRemote))
    }

    @Test func resetPreservesReleaseOfNativePassthroughArrow() throws {
        let defaults = values()
        let settings = AppSettings(defaults: defaults)
        let filter = KeyboardEventSuppressor(uptime: { 0 })
        let profile = UUID()
        let monitor = HIDRemoteMonitor(settings: settings, profileID: profile,
            eventSuppressor: filter, ownsEventSuppressor: false,
            runtimePermissions: { true },
            frontmostBundleIdentifier: { "test.editor" },
            diagnosticLogger: { _ in })
        monitor.connectSimulatedDevice(fingerprint: "test", profileID: profile, isSeized: false)
        let usage = RemoteButton.right.hidUsage
        monitor.handleSimulatedReport(reportID: 1, data: Data([UInt8(usage & 255), UInt8(usage >> 8)]))
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 124, keyDown: true))
        #expect(!filter.handle(type: .keyDown, event: down))
        monitor.resetInputState()
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 124, keyDown: false))
        #expect(!filter.handle(type: .keyUp, event: up))
        monitor.disconnectSimulatedDevice()
    }

    @Test(arguments: [ButtonTrigger.singleClick, .doubleClick, .longPress])
    func clearingGesturePersistsWithoutChangingOtherGestures(trigger: ButtonTrigger) {
        let defaults = values()
        let settings = AppSettings(defaults: defaults)
        for gesture in ButtonTrigger.allCases {
            settings.setBaseBinding(.init(action: .commandCopy, shortcut: nil),
                for: .right, trigger: gesture, profileID: nil)
        }
        settings.setBaseBinding(.disabled, for: .right, trigger: trigger, profileID: nil)
        let reloaded = AppSettings(defaults: defaults)
        for gesture in ButtonTrigger.allCases {
            #expect(reloaded.configuredBaseAction(for: .right, trigger: gesture, profileID: nil).action
                == (gesture == trigger ? .disabled : .commandCopy))
        }
        settings.setBaseBinding(.init(action: .commandPaste, shortcut: nil),
            for: .right, trigger: trigger, profileID: nil)
        #expect(settings.configuredBaseAction(for: .right, trigger: trigger, profileID: nil).action == .commandPaste)
    }

    @Test func corruptedMappingsAreDiscardedWhileDefaultsRecover() {
        let defaults = values()
        let corrupt = Data("not json".utf8)
        defaults.set(corrupt, forKey: "buttonMappings")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.corruptedSettingKeys.contains("buttonMappings"))
        #expect(defaults.data(forKey: "buttonMappings.corrupt") == nil)
        #expect(settings.action(for: .right) == .arrowRight)
        #expect(defaults.data(forKey: "buttonMappings") == nil)
        let coldStart = AppSettings(defaults: defaults)
        #expect(!coldStart.corruptedSettingKeys.contains("buttonMappings"))
        #expect(coldStart.action(for: .right) == .arrowRight)
        #expect(defaults.data(forKey: "buttonMappings.corrupt") == nil)
        settings.setAction(.commandCopy, for: .right)
        let recovered = AppSettings(defaults: defaults)
        #expect(!recovered.corruptedSettingKeys.contains("buttonMappings"))
        #expect(recovered.action(for: .right) == .commandCopy)
        #expect(defaults.data(forKey: "buttonMappings.corrupt") == nil)
    }

    @Test func encodingPersistenceFailureSurfacesNoticeAndClearsOnSuccessfulSave() {
        struct UnencodableValue: Encodable {
            struct MarkerError: Error {}
            func encode(to encoder: Encoder) throws {
                throw MarkerError()
            }
        }

        let defaults = values()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.persistenceFailedSettingKeys.isEmpty)

        let english = LocalizationSnapshot(language: .english)
        settings.encodeAndSave(UnencodableValue(), forKey: AppSettings.Keys.buttonMappings)
        #expect(settings.persistenceFailedSettingKeys == [AppSettings.Keys.buttonMappings])
        let notice = PersistenceFailureNotice.visibleSummary(
            for: settings.persistenceFailedSettingKeys,
            dismissed: settings.persistenceFailureNoticeDismissed,
            localize: { english.text($0) }
        )
        #expect(notice?.contains("remote button mappings") == true)

        settings.setAction(.commandCopy, for: .right)
        #expect(settings.persistenceFailedSettingKeys.isEmpty)
        #expect(
            PersistenceFailureNotice.visibleSummary(
                for: settings.persistenceFailedSettingKeys,
                dismissed: settings.persistenceFailureNoticeDismissed,
                localize: { english.text($0) }
            ) == nil
        )
    }

    @Test func dismissedPersistenceFailureNoticeNeverReappears() {
        struct UnencodableValue: Encodable {
            struct MarkerError: Error {}
            func encode(to encoder: Encoder) throws {
                throw MarkerError()
            }
        }

        let defaults = values()
        let settings = AppSettings(defaults: defaults)
        let english = LocalizationSnapshot(language: .english)

        settings.encodeAndSave(UnencodableValue(), forKey: AppSettings.Keys.buttonMappings)
        #expect(
            PersistenceFailureNotice.visibleSummary(
                for: settings.persistenceFailedSettingKeys,
                dismissed: settings.persistenceFailureNoticeDismissed,
                localize: { english.text($0) }
            ) != nil
        )

        settings.dismissPersistenceFailureNotice()
        #expect(settings.persistenceFailureNoticeDismissed)
        #expect(settings.persistenceFailedSettingKeys.isEmpty)
        #expect(
            PersistenceFailureNotice.visibleSummary(
                for: settings.persistenceFailedSettingKeys,
                dismissed: settings.persistenceFailureNoticeDismissed,
                localize: { english.text($0) }
            ) == nil
        )

        settings.encodeAndSave(UnencodableValue(), forKey: AppSettings.Keys.buttonMappings)
        #expect(
            PersistenceFailureNotice.visibleSummary(
                for: settings.persistenceFailedSettingKeys,
                dismissed: settings.persistenceFailureNoticeDismissed,
                localize: { english.text($0) }
            ) == nil
        )

        let relaunched = AppSettings(defaults: defaults)
        #expect(relaunched.persistenceFailureNoticeDismissed)
        relaunched.encodeAndSave(UnencodableValue(), forKey: AppSettings.Keys.buttonMappings)
        #expect(
            PersistenceFailureNotice.visibleSummary(
                for: relaunched.persistenceFailedSettingKeys,
                dismissed: relaunched.persistenceFailureNoticeDismissed,
                localize: { english.text($0) }
            ) == nil
        )
    }

    @Test func modelDestructionRemovesHALListenersWithoutExplicitStopAndNeverRemovesTwice() {
        for explicitlyStopped in [false, true] {
            let defaults = values()
            var model: BridgeAppModel? = BridgeAppModel(settings: AppSettings(defaults: defaults), initialAudioDevices: [])
            weak var released = model
            let selectors: [AudioObjectPropertySelector] = [kAudioHardwarePropertyDevices,
                kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
                kAudioHardwarePropertyDefaultSystemOutputDevice]
            model?.audio.retainHardwareListener { _, _ in }
            model?.audio.observedHardwareAddresses = selectors.map {
                AudioObjectPropertyAddress(mSelector: $0, mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
            }
            var removed: [AudioObjectPropertySelector] = []
            model?.audio.hardwareListenerRemover = { address, _, _ in
                removed.append(address.mSelector)
                return noErr
            }
            if explicitlyStopped { model?.stopObservingAudioHardware() }
            model = nil
            #expect(released == nil)
            #expect(removed == selectors)
        }
    }

    @Test func oversizedFileIsRejectedBeforeReading() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data(repeating: 32, count: CommonPhraseFileReader.maximumBytes + 1)
        try data.write(to: file)
        #expect(throws: CommonPhraseFileReader.ReadError.self) { try CommonPhraseFileReader.read(from: file) }
        try Data("small".utf8).write(to: file)
        #expect(try CommonPhraseFileReader.read(from: file) == Data("small".utf8))
    }

    @Test func mergedHALChangesIgnoreOnlyPureDefaultInputChanges() {
        #expect(AudioHardwareChangeProperties(details: "properties=default_input,default_input").affectsOnlyDefaultInput)
        #expect(!AudioHardwareChangeProperties(details: "properties=devices,default_input").affectsOnlyDefaultInput)
        #expect(!AudioHardwareChangeProperties(details: "engine_change").affectsOnlyDefaultInput)
        #expect(VirtualAudioRecoveryPolicy.shouldIgnoreDefaultSystemOutputChange(details: "properties=default_system_output,default_system_output", configurationHealthy: true))
        #expect(!VirtualAudioRecoveryPolicy.shouldIgnoreDefaultSystemOutputChange(details: "properties=devices,default_system_output", configurationHealthy: true))
    }

    @Test func unpairedDiscoveryDoesNotOwnVoiceSession() {
        let device = UUID()
        #expect(!BluetoothVoiceDeviceOwnershipPolicy.matches(nil, active: nil))
        #expect(!BluetoothVoiceDeviceOwnershipPolicy.matches(nil, active: device))
        #expect(!BluetoothVoiceDeviceOwnershipPolicy.matches(UUID(), active: device))
        #expect(BluetoothVoiceDeviceOwnershipPolicy.matches(device, active: device))
    }

    @Test func outputStopAnswersDrainAndRejectsLaterReservations() async {
        let output = VirtualAudioOutput(logger: { _ in })
        output.registerPendingVoiceBuffer()
        let outcome = await withCheckedContinuation { continuation in
            output.endSessionAfterDraining { (outcome: VirtualAudioDrainOutcome) in continuation.resume(returning: outcome) }
            output.stop()
        }
        #expect(outcome == .forced)
        #expect(output.diagnosticSnapshot(deliveryGeneration: 0).pendingBuffers == 0)
        #expect(!output.enqueue(samples: [1, 2, 3]))
        #expect(output.diagnosticSnapshot(deliveryGeneration: 0).pendingBuffers == 0)
    }

    @Test func failedAudioConfigurationReleasesReservationsAndReadiness() async {
        let output = VirtualAudioOutput(logger: { _ in })
        output.registerPendingVoiceBuffer()
        let configured = await withCheckedContinuation { continuation in
            output.configureAsync(deviceUID: "nonexistent-test-device-" + UUID().uuidString) {
                continuation.resume(returning: $0)
            }
        }
        #expect(!configured)
        #expect(!output.isReadyForVoicePlayback)
        #expect(output.diagnosticSnapshot(deliveryGeneration: 0).pendingBuffers == 0)
    }

    @Test func onboardingSuppressionRespectsSourceModelAndWindowActivity() {
        #expect(
            OnboardingControlValidationPolicy.suppressConfiguredActions(
                at: .controls,
                source: .t1Remote,
                reportingModel: .rc003,
                onboardingWindowIsActive: true
            ) == false
        )
        #expect(
            OnboardingControlValidationPolicy.suppressConfiguredActions(
                at: .controls,
                source: .t1Remote,
                reportingModel: .t1Remote,
                onboardingWindowIsActive: false
            ) == false
        )
        #expect(
            OnboardingControlValidationPolicy.suppressConfiguredActions(
                at: .controls,
                source: .t1Remote,
                reportingModel: .t1Remote,
                onboardingWindowIsActive: true
            ) == true
        )

        let defaults = values()
        let settings = AppSettings(defaults: defaults)
        let emptyMappings = RemoteDeviceMappings(
            buttonBindings: [:],
            buttonShortcuts: [:],
            secondaryButtonBindings: [:]
        )
        let xiaomiProfile = RemoteDeviceProfile(
            model: .rc003,
            customName: "Xiaomi RC003",
            hidFingerprint: "xiaomi-fp",
            mappings: emptyMappings
        )
        let t1Profile = RemoteDeviceProfile(
            model: .t1Remote,
            customName: "T1-Remote",
            hidFingerprint: "t1-fp",
            mappings: emptyMappings
        )
        settings.remoteDeviceProfiles = [xiaomiProfile, t1Profile]
        settings.onboardingControlSource = .t1Remote
        settings.onboardingStep = .controls

        var windowActive = false
        let model = BridgeAppModel(
            settings: settings,
            initialAudioDevices: [],
            onboardingWindowIsActive: { windowActive }
        )

        let xiaomiMonitor = model.makeHIDMonitor(
            profileID: xiaomiProfile.id,
            targetFingerprint: "xiaomi-fp",
            runtimePermissions: { true }
        )
        let t1Monitor = model.makeHIDMonitor(
            profileID: t1Profile.id,
            targetFingerprint: "t1-fp",
            runtimePermissions: { true }
        )

        // When Settings/Onboarding window is backgrounded (e.g. user focused another app), neither remote suppresses actions.
        #expect(xiaomiMonitor.onButtonPressed?(xiaomiProfile.id, "xiaomi-fp", .ok)?.shouldPerformAction == true)
        #expect(t1Monitor.onButtonPressed?(t1Profile.id, "t1-fp", .back)?.shouldPerformAction == true)

        // Even when the T1 onboarding controls window is active in foreground, Xiaomi actions keep working normally.
        windowActive = true
        #expect(xiaomiMonitor.onButtonPressed?(xiaomiProfile.id, "xiaomi-fp", .ok)?.shouldPerformAction == true)
        #expect(t1Monitor.onButtonPressed?(t1Profile.id, "t1-fp", .back)?.shouldPerformAction == false)
    }

    @Test func unknownButtonActionDropsOnlyAffectedBindingAndPreservesRemotes() throws {
        let defaults = values()
        let firstRemoteID = UUID()
        let secondRemoteID = UUID()

        let remoteProfilesJSON = """
        [
          {
            "id": "\(firstRemoteID.uuidString)",
            "model": "rc003",
            "customName": "Remote One",
            "mappings": {
              "buttonBindings": {
                "home": "focusInput",
                "right": "commandCopy"
              },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {
                "home": {
                  "doubleClick": { "action": "focusInput" },
                  "longPress": { "action": "commandPaste" }
                }
              },
              "applicationButtonProfiles": {
                "com.example.chat": {
                  "name": "Chat",
                  "buttons": {
                    "ok": {
                      "singleClick": { "action": "focusInput" },
                      "doubleClick": { "action": "escape" }
                    }
                  }
                }
              }
            }
          },
          {
            "id": "\(secondRemoteID.uuidString)",
            "model": "chromecast_voice_remote",
            "customName": "Remote Two",
            "mappings": {
              "buttonBindings": {
                "right": "commandSave"
              },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          }
        ]
        """
        let standaloneMappingsJSON = """
        {
          "buttonBindings": {
            "home": "focusInput",
            "right": "commandCopy"
          },
          "buttonShortcuts": {},
          "secondaryButtonBindings": {
            "home": {
              "doubleClick": { "action": "focusInput" },
              "longPress": { "action": "commandPaste" }
            }
          }
        }
        """

        let rawDecodedProfiles = try JSONDecoder().decode(
            [RemoteDeviceProfile].self,
            from: Data(remoteProfilesJSON.utf8)
        )
        #expect(rawDecodedProfiles.count == 2)
        #expect(rawDecodedProfiles[0].mappings.parsedButtonBindings[.home] == nil)
        #expect(rawDecodedProfiles[0].mappings.parsedButtonBindings[.right] == .commandCopy)

        defaults.set(Data(remoteProfilesJSON.utf8), forKey: AppSettings.Keys.remoteDeviceProfiles)
        defaults.set(firstRemoteID.uuidString, forKey: AppSettings.Keys.selectedRemoteProfileID)
        defaults.set(Data(standaloneMappingsJSON.utf8), forKey: AppSettings.Keys.buttonMappings)

        let settings = AppSettings(defaults: defaults)
        #expect(settings.corruptedSettingKeys.isEmpty)
        #expect(settings.remoteDeviceProfiles.count == 2)

        let reloadedFirst = try #require(settings.remoteDeviceProfiles.first(where: { $0.id == firstRemoteID }))
        #expect(reloadedFirst.mappings.parsedButtonBindings[.home] == AppSettings.defaultMappings(for: .rc003).parsedButtonBindings[.home])
        #expect(reloadedFirst.mappings.parsedButtonBindings[.right] == .commandCopy)
        #expect(reloadedFirst.mappings.parsedSecondaryButtonBindings[.home]?[.doubleClick] == nil)
        #expect(reloadedFirst.mappings.parsedSecondaryButtonBindings[.home]?[.longPress]?.action == .commandPaste)

        let appOverride = reloadedFirst.mappings.parsedApplicationButtonProfiles["com.example.chat"]
        #expect(appOverride?.action(for: .ok, trigger: .singleClick) == nil)
        #expect(appOverride?.action(for: .ok, trigger: .doubleClick)?.action == .escape)

        let reloadedSecond = try #require(settings.remoteDeviceProfiles.first(where: { $0.id == secondRemoteID }))
        #expect(reloadedSecond.mappings.parsedButtonBindings[.right] == .commandSave)

        #expect(settings.configuredBaseAction(for: .right, trigger: .singleClick, profileID: firstRemoteID).action == .commandCopy)
        #expect(settings.configuredBaseAction(for: .home, trigger: .doubleClick, profileID: firstRemoteID).action == .disabled)
        #expect(settings.configuredBaseAction(for: .home, trigger: .longPress, profileID: firstRemoteID).action == .commandPaste)
    }

    @Test func unknownRemoteModelProfilePreservesKnownAndFutureProfilesAcrossSaves() throws {
        let defaults = values()
        let chromecastID = UUID()
        let futureID = UUID()
        // Future entry intentionally placed before known entry to verify order and selection preservation.
        let profilesJSON = """
        [
          {
            "id": "\(futureID.uuidString)",
            "model": "future_remote_v9",
            "customName": "Future Remote",
            "mappings": {
              "buttonBindings": { "ok": "returnKey" },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          },
          {
            "id": "\(chromecastID.uuidString)",
            "model": "chromecast_voice_remote",
            "customName": "Living Room",
            "mappings": {
              "buttonBindings": { "right": "commandCopy" },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          }
        ]
        """
        defaults.set(Data(profilesJSON.utf8), forKey: AppSettings.Keys.remoteDeviceProfiles)
        defaults.set(futureID.uuidString, forKey: AppSettings.Keys.selectedRemoteProfileID)

        let settings = AppSettings(defaults: defaults)
        #expect(settings.corruptedSettingKeys.isEmpty)
        #expect(settings.remoteDeviceProfiles.count == 1)
        #expect(settings.remoteDeviceProfiles[0].id == chromecastID)
        #expect(settings.selectedRemoteProfileID == chromecastID)
        #expect(defaults.string(forKey: AppSettings.Keys.selectedRemoteProfileID) == futureID.uuidString)
        #expect(settings.configuredBaseAction(for: .right, trigger: .singleClick, profileID: chromecastID).action == .commandCopy)

        // Deferred save via withMappingEdit must preserve both entries in their original order.
        settings.withMappingEdit {
            settings.setAction(.commandPaste, for: .right)
        }
        let savedData = try #require(defaults.data(forKey: AppSettings.Keys.remoteDeviceProfiles))
        let savedArray = try #require(try JSONSerialization.jsonObject(with: savedData) as? [[String: Any]])
        #expect(savedArray.count == 2)
        #expect(savedArray[0]["id"] as? String == futureID.uuidString)
        #expect(savedArray[0]["model"] as? String == "future_remote_v9")
        #expect(savedArray[0]["customName"] as? String == "Future Remote")
        #expect(savedArray[1]["id"] as? String == chromecastID.uuidString)
        let savedChromecastMappings = try #require(savedArray[1]["mappings"] as? [String: Any])
        let savedChromecastBindings = try #require(savedChromecastMappings["buttonBindings"] as? [String: String])
        #expect(savedChromecastBindings["right"] == ButtonAction.commandPaste.rawValue)

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.corruptedSettingKeys.isEmpty)
        #expect(reloaded.remoteDeviceProfiles.count == 1)
        #expect(reloaded.configuredBaseAction(for: .right, trigger: .singleClick, profileID: chromecastID).action == .commandPaste)

        // An array containing only an unknown-model profile must not wipe data or selection on load.
        let futureOnlyDefaults = values()
        let futureOnlyJSON = """
        [
          {
            "id": "\(futureID.uuidString)",
            "model": "future_remote_v9",
            "customName": "Future Remote",
            "mappings": {
              "buttonBindings": { "ok": "returnKey" },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          }
        ]
        """
        futureOnlyDefaults.set(Data(futureOnlyJSON.utf8), forKey: AppSettings.Keys.remoteDeviceProfiles)
        futureOnlyDefaults.set(futureID.uuidString, forKey: AppSettings.Keys.selectedRemoteProfileID)
        let futureOnlySettings = AppSettings(defaults: futureOnlyDefaults)
        #expect(futureOnlySettings.corruptedSettingKeys.isEmpty)
        #expect(futureOnlySettings.remoteDeviceProfiles.isEmpty)
        #expect(futureOnlyDefaults.data(forKey: AppSettings.Keys.remoteDeviceProfiles) != nil)
        #expect(futureOnlyDefaults.string(forKey: AppSettings.Keys.selectedRemoteProfileID) == futureID.uuidString)

        let addedID = futureOnlySettings.registerBluetoothRemote(identifier: UUID(), model: .chromecastVoiceRemote)
        let futureOnlySavedData = try #require(futureOnlyDefaults.data(forKey: AppSettings.Keys.remoteDeviceProfiles))
        let futureOnlySavedArray = try #require(try JSONSerialization.jsonObject(with: futureOnlySavedData) as? [[String: Any]])
        #expect(futureOnlySavedArray.count == 2)
        #expect(futureOnlySavedArray.contains { ($0["id"] as? String) == addedID.uuidString })
        #expect(futureOnlySavedArray.contains { ($0["id"] as? String) == futureID.uuidString && ($0["model"] as? String) == "future_remote_v9" })

        // Same-ID different-model entries (differing only in UUID case) must not resurrect on delete.
        let sharedID = UUID()
        let conflictDefaults = values()
        let conflictJSON = """
        [
          {
            "id": "\(sharedID.uuidString.uppercased())",
            "model": "chromecast_voice_remote",
            "customName": "Known",
            "mappings": {
              "buttonBindings": { "ok": "returnKey" },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          },
          {
            "id": "\(sharedID.uuidString.lowercased())",
            "model": "future_remote_v9",
            "customName": "Newer Model Same ID",
            "mappings": {
              "buttonBindings": { "ok": "returnKey" },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          }
        ]
        """
        conflictDefaults.set(Data(conflictJSON.utf8), forKey: AppSettings.Keys.remoteDeviceProfiles)
        let conflictSettings = AppSettings(defaults: conflictDefaults)
        #expect(conflictSettings.corruptedSettingKeys.isEmpty)
        #expect(conflictSettings.remoteDeviceProfiles.count == 1)
        #expect(conflictSettings.preservedUnknownRemoteProfileObjects.isEmpty)
        conflictSettings.setAction(.commandCopy, for: .right)
        let conflictSavedData = try #require(conflictDefaults.data(forKey: AppSettings.Keys.remoteDeviceProfiles))
        let conflictSavedArray = try #require(try JSONSerialization.jsonObject(with: conflictSavedData) as? [[String: Any]])
        #expect(conflictSavedArray.count == 1)
        #expect(conflictSettings.removeRemoteProfile(sharedID))
        let afterDeleteData = try #require(conflictDefaults.data(forKey: AppSettings.Keys.remoteDeviceProfiles))
        let afterDeleteArray = try #require(try JSONSerialization.jsonObject(with: afterDeleteData) as? [[String: Any]])
        #expect(afterDeleteArray.isEmpty)

        // Replacing a preserved future entry by inserting a known profile with the same ID also prevents resurrection.
        let replaceDefaults = values()
        replaceDefaults.set(Data(futureOnlyJSON.utf8), forKey: AppSettings.Keys.remoteDeviceProfiles)
        let replaceSettings = AppSettings(defaults: replaceDefaults)
        #expect(replaceSettings.preservedUnknownRemoteProfileObjects.count == 1)
        let replacementProfile = RemoteDeviceProfile(
            id: futureID,
            model: .chromecastVoiceRemote,
            customName: "Replaced",
            mappings: AppSettings.defaultMappings(for: .chromecastVoiceRemote)
        )
        replaceSettings.remoteDeviceProfiles = [replacementProfile]
        #expect(replaceSettings.preservedUnknownRemoteProfileObjects.isEmpty)
        #expect(replaceSettings.removeRemoteProfile(futureID))
        let afterReplaceDeleteData = try #require(replaceDefaults.data(forKey: AppSettings.Keys.remoteDeviceProfiles))
        let afterReplaceDeleteArray = try #require(try JSONSerialization.jsonObject(with: afterReplaceDeleteData) as? [[String: Any]])
        #expect(afterReplaceDeleteArray.isEmpty)

        // Mixed array with corrupt elements keeps valid known + future profiles and drops garbage entries.
        let partialCorruptDefaults = values()
        let partialCorruptJSON = """
        [
          {
            "id": "\(futureID.uuidString)",
            "model": "future_remote_v9",
            "customName": "Future Remote",
            "mappings": {
              "buttonBindings": { "ok": "returnKey" },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          },
          123,
          { "bad": true },
          {
            "id": "\(chromecastID.uuidString)",
            "model": "chromecast_voice_remote",
            "customName": "Living Room",
            "mappings": {
              "buttonBindings": { "right": "commandCopy" },
              "buttonShortcuts": {},
              "secondaryButtonBindings": {}
            }
          }
        ]
        """
        partialCorruptDefaults.set(Data(partialCorruptJSON.utf8), forKey: AppSettings.Keys.remoteDeviceProfiles)
        let partialCorruptSettings = AppSettings(defaults: partialCorruptDefaults)
        #expect(partialCorruptSettings.corruptedSettingKeys.isEmpty)
        #expect(partialCorruptSettings.remoteDeviceProfiles.count == 1)
        #expect(partialCorruptSettings.preservedUnknownRemoteProfileObjects.count == 1)

        // Truly corrupt non-JSON data, garbage arrays, and missing-key arrays still clear and report corruption.
        for badPayload in ["not json", "[123, \"bad\"]", "[{\"customName\": \"No ID\"}]"] {
            let corruptDefaults = values()
            corruptDefaults.set(Data(badPayload.utf8), forKey: AppSettings.Keys.remoteDeviceProfiles)
            let corruptSettings = AppSettings(defaults: corruptDefaults)
            #expect(corruptSettings.corruptedSettingKeys.contains(AppSettings.Keys.remoteDeviceProfiles))
            #expect(corruptDefaults.data(forKey: AppSettings.Keys.remoteDeviceProfiles) == nil)
            #expect(corruptSettings.remoteDeviceProfiles.isEmpty)
        }
    }

}
