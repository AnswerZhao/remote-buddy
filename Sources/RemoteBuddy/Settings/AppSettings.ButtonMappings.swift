import Combine
import Foundation

extension AppSettings {
    @discardableResult
    func removeRemoteProfile(_ profileID: UUID) -> Bool {
        guard remoteDeviceProfiles.contains(where: { $0.id == profileID }) else { return false }
        if selectedRemoteProfileID == profileID {
            if let replacement = remoteDeviceProfiles.first(where: { $0.id != profileID }) {
                selectRemoteProfile(replacement.id)
            } else {
                selectedRemoteProfileID = nil
                withLoadingRemoteProfile {
                    gainDB = 10
                    buttonBindings = Self.defaultBindings
                    buttonShortcuts = [:]
                    buttonShortcutDeliveryModes = [:]
                    buttonApplicationProfileIDs = [:]
                    buttonURLs = [:]
                    buttonPhraseTexts = [:]
                    secondaryButtonBindings = [:]
                    applicationButtonProfiles = [:]
                }
                saveButtonMappings()
            }
        }
        preservedUnknownRemoteProfileObjects.removeAll { $0.id == profileID.uuidString.lowercased() }
        remoteDeviceProfiles.removeAll { $0.id == profileID }
        if isOnboardingComplete {
            synchronizeOnboardingRemoteWithSelectedProfile()
        }
        return true
    }

    func action(for button: RemoteButton) -> ButtonAction {
        configuredAction(for: button, trigger: .singleClick).action
    }

    func action(
        for button: RemoteButton,
        profileID: UUID?,
        applicationScope: ApplicationOverrideScope = .live
    ) -> ButtonAction {
        configuredAction(
            for: button,
            trigger: .singleClick,
            profileID: profileID,
            applicationScope: applicationScope
        ).action
    }

    func setAction(_ action: ButtonAction, for button: RemoteButton) {
        withMappingEdit {
            buttonBindings[button] = action
            if action != .customShortcut {
                buttonShortcutDeliveryModes.removeValue(forKey: button)
            }
            if action != .textSnippet {
                buttonPhraseTexts.removeValue(forKey: button)
            }
        }
    }

    func shortcut(for button: RemoteButton) -> CustomKeyboardShortcut? {
        buttonShortcuts[button]
    }

    func shortcut(for button: RemoteButton, profileID: UUID?) -> CustomKeyboardShortcut? {
        guard let profileID, profileID != selectedRemoteProfileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID })
        else { return shortcut(for: button) }
        return profile.mappings.parsedButtonShortcuts[button]
    }

    func setShortcut(_ shortcut: CustomKeyboardShortcut?, for button: RemoteButton) {
        withMappingEdit {
            buttonShortcuts[button] = shortcut
            if shortcut?.supportsHIDCompatibleDelivery != true {
                buttonShortcutDeliveryModes.removeValue(forKey: button)
            }
        }
    }

    func shortcutDeliveryMode(for button: RemoteButton) -> ShortcutDeliveryMode {
        buttonShortcutDeliveryModes[button] ?? .standard
    }

    func shortcutDeliveryMode(for button: RemoteButton, profileID: UUID?) -> ShortcutDeliveryMode {
        guard let profileID, profileID != selectedRemoteProfileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID })
        else { return shortcutDeliveryMode(for: button) }
        return profile.mappings.parsedButtonShortcutDeliveryModes[button] ?? .standard
    }

    func applicationProfileID(for button: RemoteButton) -> UUID? {
        buttonApplicationProfileIDs[button]
    }

    func applicationProfileID(for button: RemoteButton, profileID: UUID?) -> UUID? {
        guard let profileID, profileID != selectedRemoteProfileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID })
        else { return applicationProfileID(for: button) }
        return profile.mappings.parsedButtonApplicationProfileIDs[button]
    }

    func urlString(for button: RemoteButton) -> String? {
        buttonURLs[button]
    }

    func urlString(for button: RemoteButton, profileID: UUID?) -> String? {
        guard let profileID, profileID != selectedRemoteProfileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID })
        else { return urlString(for: button) }
        return profile.mappings.parsedButtonURLs[button]
    }

    func phraseText(for button: RemoteButton) -> String? {
        buttonPhraseTexts[button]
    }

    func phraseText(for button: RemoteButton, profileID: UUID?) -> String? {
        guard let profileID, profileID != selectedRemoteProfileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID })
        else { return phraseText(for: button) }
        return profile.mappings.parsedButtonPhraseTexts[button]
    }

    func allowsHoldRepeat(
        for button: RemoteButton,
        profileID: UUID? = nil,
        applicationScope: ApplicationOverrideScope = .live
    ) -> Bool {
        configuredBaseAction(
            for: button,
            trigger: .longPress,
            profileID: profileID ?? selectedRemoteProfileID,
            applicationScope: applicationScope
        ).action == .repeatSingleClick
    }

    func defaultAction(for button: RemoteButton, trigger: ButtonTrigger) -> ConfiguredButtonAction {
        let modelDefaults = selectedRemoteProfile.map { Self.defaultMappings(for: $0.model) }
        let bindings = modelDefaults?.parsedButtonBindings ?? Self.defaultBindings
        let secondary = modelDefaults?.parsedSecondaryButtonBindings ?? Self.defaultSecondaryBindings
        switch trigger {
        case .singleClick:
            return ConfiguredButtonAction(
                action: bindings[button] ?? .disabled,
                shortcut: nil
            )
        case .doubleClick:
            return secondary[button]?[.doubleClick] ?? .disabled
        case .longPress:
            return secondary[button]?[.longPress] ??
                defaultSecondaryAction(for: button, trigger: .longPress, singleClick: buttonBindings[button])
        }
    }

    private func defaultSecondaryAction(
        for button: RemoteButton, trigger: ButtonTrigger, singleClick: ButtonAction?
    ) -> ConfiguredButtonAction {
        guard trigger == .longPress, singleClick != .openURL, singleClick != .textSnippet,
              [.up, .down, .left, .right, .power, .volumeUp, .volumeDown, .delete, .pageUp, .pageDown].contains(button)
        else { return .disabled }
        return ConfiguredButtonAction(action: .repeatSingleClick, shortcut: nil)
    }

    func customApplicationProfile(id: UUID?) -> CustomApplicationProfile? {
        guard let id else { return nil }
        return customApplicationProfiles.first(where: { $0.id == id })
    }

    @discardableResult
    func addCustomApplicationProfile(_ profile: CustomApplicationProfile) -> UUID {
        customApplicationProfiles.append(profile)
        return profile.id
    }

    func updateCustomApplicationProfile(_ profile: CustomApplicationProfile) {
        guard let index = customApplicationProfiles.firstIndex(where: { $0.id == profile.id }) else {
            return
        }
        customApplicationProfiles[index] = profile
    }

    private static func clearingCustomApplicationProfileID(
        _ id: UUID,
        in secondary: [RemoteButton: [ButtonTrigger: ConfiguredButtonAction]]
    ) -> (updated: [RemoteButton: [ButtonTrigger: ConfiguredButtonAction]], changed: Bool) {
        var updated = secondary
        var changed = false
        for (button, var triggers) in updated {
            var buttonChanged = false
            for (trigger, var binding) in triggers where binding.applicationProfileID == id {
                binding.applicationProfileID = nil
                triggers[trigger] = binding
                buttonChanged = true
            }
            if buttonChanged {
                updated[button] = triggers
                changed = true
            }
        }
        return (updated, changed)
    }

    private static func clearingCustomApplicationProfileID(
        _ id: UUID,
        in profiles: [String: ApplicationButtonProfile]
    ) -> (updated: [String: ApplicationButtonProfile], changed: Bool) {
        var updated = profiles
        var changed = false
        for (bundleID, var appProfile) in updated {
            var profileChanged = false
            for (buttonKey, var triggers) in appProfile.buttons {
                var buttonChanged = false
                for (triggerKey, var binding) in triggers where binding.applicationProfileID == id {
                    binding.applicationProfileID = nil
                    triggers[triggerKey] = binding
                    buttonChanged = true
                }
                if buttonChanged {
                    appProfile.buttons[buttonKey] = triggers
                    profileChanged = true
                }
            }
            if profileChanged {
                updated[bundleID] = appProfile
                changed = true
            }
        }
        return (updated, changed)
    }

    private static func countCustomApplicationProfileReferences(
        id: UUID,
        singleClickBindings: [RemoteButton: ButtonAction],
        singleClickAppIDs: [RemoteButton: UUID],
        secondary: [RemoteButton: [ButtonTrigger: ConfiguredButtonAction]],
        appProfiles: [String: ApplicationButtonProfile]
    ) -> Int {
        var count = 0
        for (button, appID) in singleClickAppIDs
            where appID == id && singleClickBindings[button] == .openCustomApplication {
            count += 1
        }
        for triggers in secondary.values {
            for binding in triggers.values
                where binding.action == .openCustomApplication && binding.applicationProfileID == id {
                count += 1
            }
        }
        for appProfile in appProfiles.values {
            for triggers in appProfile.buttons.values {
                for binding in triggers.values
                    where binding.action == .openCustomApplication && binding.applicationProfileID == id {
                    count += 1
                }
            }
        }
        return count
    }

    /// Counts active button mappings (across all triggers, per-app overrides, and remotes)
    /// that currently reference `id` via `.openCustomApplication`.
    func customApplicationProfileReferenceCount(id: UUID) -> Int {
        var total = Self.countCustomApplicationProfileReferences(
            id: id,
            singleClickBindings: buttonBindings,
            singleClickAppIDs: buttonApplicationProfileIDs,
            secondary: secondaryButtonBindings,
            appProfiles: applicationButtonProfiles
        )
        for profile in remoteDeviceProfiles where profile.id != selectedRemoteProfileID {
            let mappings = profile.mappings
            total += Self.countCustomApplicationProfileReferences(
                id: id,
                singleClickBindings: Self.defaultMappings(for: profile.model)
                    .parsedButtonBindings
                    .merging(mappings.parsedButtonBindings) { _, saved in saved },
                singleClickAppIDs: mappings.parsedButtonApplicationProfileIDs,
                secondary: mappings.parsedSecondaryButtonBindings,
                appProfiles: mappings.parsedApplicationButtonProfiles
            )
        }
        return total
    }

    @discardableResult
    func removeCustomApplicationProfile(id: UUID) -> Bool {
        guard customApplicationProfiles.contains(where: { $0.id == id }) else {
            return false
        }
        customApplicationProfiles.removeAll { $0.id == id }

        withMappingEdit {
            var selectedChanged = false

            let clearedSingleClick = buttonApplicationProfileIDs.filter { $0.value != id }
            if clearedSingleClick.count != buttonApplicationProfileIDs.count {
                buttonApplicationProfileIDs = clearedSingleClick
                selectedChanged = true
            }

            let secondaryResult = Self.clearingCustomApplicationProfileID(id, in: secondaryButtonBindings)
            if secondaryResult.changed {
                secondaryButtonBindings = secondaryResult.updated
                selectedChanged = true
            }

            let appProfilesResult = Self.clearingCustomApplicationProfileID(id, in: applicationButtonProfiles)
            if appProfilesResult.changed {
                applicationButtonProfiles = appProfilesResult.updated
                selectedChanged = true
            }

            if selectedChanged {
                pruneAllMatchingApplicationOverrides(for: selectedRemoteProfileID)
            }

            var changedNonSelectedProfileIDs: [UUID] = []
            for index in remoteDeviceProfiles.indices {
                if remoteDeviceProfiles[index].id == selectedRemoteProfileID {
                    continue
                }
                let mappings = remoteDeviceProfiles[index].mappings
                var parsedAppIDs = mappings.parsedButtonApplicationProfileIDs
                var remoteChanged = false

                let filteredAppIDs = parsedAppIDs.filter { $0.value != id }
                if filteredAppIDs.count != parsedAppIDs.count {
                    parsedAppIDs = filteredAppIDs
                    remoteChanged = true
                }

                let remoteSecondary = Self.clearingCustomApplicationProfileID(
                    id,
                    in: mappings.parsedSecondaryButtonBindings
                )
                if remoteSecondary.changed {
                    remoteChanged = true
                }

                let remoteAppProfiles = Self.clearingCustomApplicationProfileID(
                    id,
                    in: mappings.parsedApplicationButtonProfiles
                )
                if remoteAppProfiles.changed {
                    remoteChanged = true
                }

                if remoteChanged {
                    remoteDeviceProfiles[index].mappings = RemoteDeviceMappings(
                        buttonBindings: mappings.parsedButtonBindings,
                        buttonShortcuts: mappings.parsedButtonShortcuts,
                        buttonShortcutDeliveryModes: mappings.parsedButtonShortcutDeliveryModes,
                        buttonApplicationProfileIDs: parsedAppIDs,
                        buttonURLs: mappings.parsedButtonURLs,
                        buttonPhraseTexts: mappings.parsedButtonPhraseTexts,
                        secondaryButtonBindings: remoteSecondary.updated,
                        applicationButtonProfiles: remoteAppProfiles.updated
                    )
                    changedNonSelectedProfileIDs.append(remoteDeviceProfiles[index].id)
                }
            }

            for profileID in changedNonSelectedProfileIDs {
                pruneAllMatchingApplicationOverrides(for: profileID)
            }
        }

        AppLogger.shared.write("SETTINGS CUSTOM_APP removed id=\(id.uuidString)")
        return true
    }

    /// The remote's own base mapping, as edited on the mapping page without application overrides.
    func configuredBaseAction(
        for button: RemoteButton,
        trigger: ButtonTrigger
    ) -> ConfiguredButtonAction {
        configuredBaseAction(
            for: button,
            trigger: trigger,
            profileID: selectedRemoteProfileID,
            applicationScope: .disabled
        )
    }

    /// Resolves a button action, preferring the active application scope's override when enabled.
    func configuredBaseAction(
        for button: RemoteButton,
        trigger: ButtonTrigger,
        profileID: UUID?,
        applicationScope: ApplicationOverrideScope = .live
    ) -> ConfiguredButtonAction {
        if let override = applicationButtonOverride(
            for: button,
            trigger: trigger,
            profileID: profileID,
            applicationScope: applicationScope
        ) {
            return override
        }
        return inheritedBaseAction(
            for: button,
            trigger: trigger,
            profileID: profileID,
            applicationScope: applicationScope
        )
    }

    /// Base mapping inherited when `(button, trigger)` has no per-application override.
    /// Secondary triggers inherit any per-application `.singleClick` override on the same button
    /// (for example `.openURL` disabling default long-press hold-repeat).
    func inheritedBaseAction(
        for button: RemoteButton,
        trigger: ButtonTrigger,
        profileID: UUID?,
        applicationScope: ApplicationOverrideScope = .live
    ) -> ConfiguredButtonAction {
        let singleClickOverride = trigger == .singleClick
            ? nil
            : applicationButtonOverride(
                for: button,
                trigger: .singleClick,
                profileID: profileID,
                applicationScope: applicationScope
            )?.action
        if let profileID,
           profileID != selectedRemoteProfileID,
           let profile = remoteDeviceProfiles.first(where: { $0.id == profileID }) {
            let bindings = Self.defaultMappings(for: profile.model).parsedButtonBindings.merging(
                profile.mappings.parsedButtonBindings
            ) { _, saved in saved }
            let shortcuts = profile.mappings.parsedButtonShortcuts
            if trigger == .singleClick {
                return ConfiguredButtonAction(
                    action: bindings[button] ?? .disabled,
                    shortcut: shortcuts[button],
                    shortcutDeliveryMode: profile.mappings.parsedButtonShortcutDeliveryModes[button],
                    applicationProfileID: profile.mappings.parsedButtonApplicationProfileIDs[button],
                    urlString: profile.mappings.parsedButtonURLs[button],
                    phraseText: profile.mappings.parsedButtonPhraseTexts[button]
                )
            }
            return profile.mappings.parsedSecondaryButtonBindings[button]?[trigger] ??
                defaultSecondaryAction(
                    for: button,
                    trigger: trigger,
                    singleClick: singleClickOverride ?? bindings[button]
                )
        }

        if trigger == .singleClick {
            return ConfiguredButtonAction(
                action: buttonBindings[button] ?? .disabled,
                shortcut: buttonShortcuts[button],
                shortcutDeliveryMode: buttonShortcutDeliveryModes[button],
                applicationProfileID: applicationProfileID(for: button),
                urlString: urlString(for: button),
                phraseText: phraseText(for: button)
            )
        }
        return secondaryButtonBindings[button]?[trigger] ??
            defaultSecondaryAction(
                for: button,
                trigger: trigger,
                singleClick: singleClickOverride ?? buttonBindings[button]
            )
    }

    func configuredAction(for button: RemoteButton, trigger: ButtonTrigger) -> ConfiguredButtonAction {
        configuredAction(
            for: button,
            trigger: trigger,
            profileID: selectedRemoteProfileID,
            applicationScope: .disabled
        )
    }

    func configuredAction(
        for button: RemoteButton,
        trigger: ButtonTrigger,
        profileID: UUID?,
        applicationScope: ApplicationOverrideScope = .live
    ) -> ConfiguredButtonAction {
        let targetModel = (profileID.flatMap { id in remoteDeviceProfiles.first(where: { $0.id == id }) }
            ?? selectedRemoteProfile)?.model
        if trigger != .singleClick,
           let targetModel,
           !RemoteCatalog.descriptor(for: targetModel).supportedTriggers(for: button).contains(trigger) {
            return .disabled
        }
        if trigger != .singleClick,
           configuredBaseAction(
               for: button,
               trigger: .singleClick,
               profileID: profileID,
               applicationScope: applicationScope
           ).action == .directPassthrough {
            return .disabled
        }
        let configured = configuredBaseAction(
            for: button,
            trigger: trigger,
            profileID: profileID,
            applicationScope: applicationScope
        )
        if configured.action == .directPassthrough, !button.supportsDirectPassthrough || trigger != .singleClick {
            return .disabled
        }
        guard configured.action != .repeatSingleClick || trigger == .longPress else { return .disabled }
        return configured
    }

    var selectedRemoteProfile: RemoteDeviceProfile? {
        guard let selectedRemoteProfileID else { return nil }
        return remoteDeviceProfiles.first(where: { $0.id == selectedRemoteProfileID })
    }

    func selectRemoteProfile(_ profileID: UUID) {
        guard profileID != selectedRemoteProfileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID })
        else { return }
        let nextGain = profile.gainDB ?? (selectedRemoteProfileID == nil ? gainDB : 10)
        saveSelectedRemoteGain()
        withLoadingRemoteProfile {
            selectedRemoteProfileID = profileID
            gainDB = Self.normalizedGain(nextGain)
            buttonBindings = Self.defaultMappings(for: profile.model).parsedButtonBindings.merging(profile.mappings.parsedButtonBindings) {
                _, saved in saved
            }
            buttonShortcuts = profile.mappings.parsedButtonShortcuts
            buttonShortcutDeliveryModes = profile.mappings.parsedButtonShortcutDeliveryModes
            buttonApplicationProfileIDs = profile.mappings.parsedButtonApplicationProfileIDs
            buttonURLs = profile.mappings.parsedButtonURLs
            buttonPhraseTexts = profile.mappings.parsedButtonPhraseTexts
            secondaryButtonBindings = profile.mappings.parsedSecondaryButtonBindings
            applicationButtonProfiles = profile.mappings.parsedApplicationButtonProfiles
        }
    }

    func gainDB(for profileID: UUID) -> Double {
        guard let profile = remoteDeviceProfiles.first(where: { $0.id == profileID }) else { return 10 }
        let value = profile.gainDB ?? (profileID == selectedRemoteProfileID ? gainDB : 10)
        return value.isFinite ? min(24, max(0, value)) : 10
    }

    func gainDB(forBluetoothIdentifier identifier: UUID?) -> Double {
        guard let identifier, let profileID = profileID(forBluetoothIdentifier: identifier) else { return gainDB }
        return gainDB(for: profileID)
    }

    func setGainDB(_ value: Double, for profileID: UUID) {
        guard value.isFinite, (0...24).contains(value),
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }) else { return }
        if remoteDeviceProfiles[index].gainDB != value {
            remoteDeviceProfiles[index].gainDB = value
        }
        if selectedRemoteProfileID == profileID, gainDB != value { gainDB = value }
    }

    func saveSelectedRemoteGain() {
        guard !isLoadingRemoteProfile, gainDB.isFinite, (0...24).contains(gainDB),
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == selectedRemoteProfileID }) else { return }
        guard remoteDeviceProfiles[index].gainDB != gainDB else { return }
        remoteDeviceProfiles[index].gainDB = gainDB
    }

    func hidInputMode(for profileID: UUID?) -> RemoteHIDInputMode {
        guard let profileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID }) else {
            return .full
        }
        return profile.effectiveHIDInputMode
    }

    func setHIDInputMode(_ mode: RemoteHIDInputMode, for profileID: UUID?) {
        // Hardware compatibility mode can only be determined during initial or add-device setup.
        guard !isOnboardingComplete, onboardingPurpose != .integration,
              let profileID,
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }),
              RemoteCatalog.descriptor(for: remoteDeviceProfiles[index].model).supportsBluetoothLogKeyRecovery
        else { return }
        let stored: RemoteHIDInputMode? = mode == .full ? nil : mode
        guard remoteDeviceProfiles[index].hidInputMode != stored else { return }
        remoteDeviceProfiles[index].hidInputMode = stored
    }

    @discardableResult
    func recordBluetoothLogRecoveryIntegration(for profileID: UUID?) -> Bool {
        guard g9n9nBluetoothLogRecoveryEnabled,
              let profileID,
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }),
              RemoteCatalog.descriptor(for: remoteDeviceProfiles[index].model).supportsBluetoothLogKeyRecovery,
              remoteDeviceProfiles[index].effectiveHIDInputMode != .bluetoothLogRecovery
        else { return false }
        remoteDeviceProfiles[index].hidInputMode = .bluetoothLogRecovery
        return true
    }

    @discardableResult
    func recordNativeIOHIDIntegration(for profileID: UUID?) -> Bool {
        guard let profileID,
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }),
              RemoteCatalog.descriptor(for: remoteDeviceProfiles[index].model).supportsBluetoothLogKeyRecovery,
              remoteDeviceProfiles[index].effectiveHIDInputMode == .bluetoothLogRecovery
        else { return false }
        remoteDeviceProfiles[index].hidInputMode = nil
        return true
    }

    func voiceButtonMode(for profileID: UUID?) -> RemoteVoiceButtonMode {
        guard let profileID,
              let profile = remoteDeviceProfiles.first(where: { $0.id == profileID }) else {
            return .holdToTalk
        }
        return profile.effectiveVoiceButtonMode
    }

    func setVoiceButtonMode(_ mode: RemoteVoiceButtonMode, for profileID: UUID?) {
        guard let profileID,
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }),
              RemoteCatalog.descriptor(for: remoteDeviceProfiles[index].model).supportsSmartToggleVoiceButton
        else { return }
        let stored: RemoteVoiceButtonMode? = mode == .smartToggle ? nil : mode
        guard remoteDeviceProfiles[index].voiceButtonMode != stored else { return }
        remoteDeviceProfiles[index].voiceButtonMode = stored
        AppLogger.shared.write(
            "SETTINGS VOICE_BUTTON_MODE mode=\(mode.rawValue) profile=\(profileID.uuidString)"
        )
    }

    var compatibleHIDBindings: [RemoteHIDBinding] {
        remoteDeviceProfiles.compactMap { profile in
            guard !profile.model.isAppleSiriRemote,
                  profile.model != .unknown,
                  let binding = profile.compatibleHIDBinding,
                  !binding.identity.isStandard,
                  binding.identity.vendorID != 0,
                  binding.fingerprint == profile.hidFingerprint else { return nil }
            return binding
        }
    }

    func compatibleHIDIdentities(
        for families: Set<RemoteProtocolFamily>
    ) -> [RemoteHIDIdentity] {
        let valid = compatibleHIDBindings
        return remoteDeviceProfiles.compactMap { profile in
            guard let binding = profile.compatibleHIDBinding, valid.contains(binding),
                  let family = RemoteCatalog.descriptor(for: profile.model).protocolFamily,
                  families.contains(family) else { return nil }
            return binding.identity
        }
    }

    func canBindCompatibleHID(_ binding: RemoteHIDBinding, to profileID: UUID, manually: Bool) -> Bool {
        guard let target = remoteDeviceProfiles.first(where: { $0.id == profileID }) else { return false }
        let descriptor = RemoteCatalog.descriptor(for: target.model)
        guard descriptor.protocolFamily != nil,
              !binding.identity.isStandard || descriptor.standardHIDIdentity == binding.identity,
              binding.identity.vendorID != 0, !binding.fingerprint.isEmpty else { return false }

        let owners = remoteDeviceProfiles.filter { $0.id != profileID && $0.hidFingerprint == binding.fingerprint }
        if owners.isEmpty { return true }
        // Only the picker may consume an untouched HID-only discovery record.
        guard manually, binding.identity == .xiaomi, target.bluetoothIdentifier != nil,
              target.hidFingerprint == nil, owners.count == 1, let owner = owners.first else { return false }
        return owner.bluetoothIdentifier == nil && (owner.model == .unknown || owner.model == target.model) &&
            owner.customName.isEmpty && owner.compatibleHIDBinding == nil &&
            owner.hidInputMode == nil && owner.voiceButtonMode == nil && gainDB(for: owner.id) == 10 &&
            owner.mappings == Self.defaultMappings(for: owner.model)
    }

    @discardableResult
    func bindCompatibleHID(_ binding: RemoteHIDBinding, to profileID: UUID, manually: Bool = false) -> Bool {
        guard canBindCompatibleHID(binding, to: profileID, manually: manually),
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }) else { return false }
        var profiles = remoteDeviceProfiles
        var profile = profiles[index]
        profile.hidFingerprint = binding.fingerprint
        // Standard identities already belong to the built-in list.
        profile.compatibleHIDBinding = binding.identity.isStandard ? nil : binding
        guard profile != profiles[index] else { return false }
        profiles[index] = profile
        if let pendingIndex = profiles.firstIndex(where: { $0.id != profileID && $0.hidFingerprint == binding.fingerprint }) {
            let pending = profiles[pendingIndex]
            profiles[index].hardwareShortID = profile.hardwareShortID ?? pending.hardwareShortID
            if selectedRemoteProfileID == pending.id { selectRemoteProfile(profileID) }
            profiles.remove(at: pendingIndex)
        }
        remoteDeviceProfiles = profiles
        return true
    }

    @discardableResult
    func registerBluetoothRemote(identifier: UUID, model: RemoteModel = .unknown) -> UUID {
        if let existing = remoteDeviceProfiles.first(where: { $0.bluetoothIdentifier == identifier }) {
            return existing.id
        }
        // Xiaomi HID discovery reports an unknown model until BLE identifies it.
        // Count those fingerprints alongside exact matches, regardless of discovery order.
        let isXiaomi = RemoteCatalog.descriptor(for: model).protocolFamily == .xiaomi
        let candidates = remoteDeviceProfiles.indices.filter {
            let profile = remoteDeviceProfiles[$0]
            return profile.bluetoothIdentifier == nil && profile.hidFingerprint != nil &&
                (profile.model == model || (isXiaomi && profile.model == .unknown))
        }
        let emptyIndex = remoteDeviceProfiles.firstIndex {
            $0.bluetoothIdentifier == nil && $0.hidFingerprint == nil && ($0.model == model || $0.model == .unknown)
        }
        if let index = candidates.count == 1 ? candidates.first : emptyIndex {
            remoteDeviceProfiles[index].bluetoothIdentifier = identifier
            if model != .unknown { remoteDeviceProfiles[index].model = model }
            seedDefaultApplicationProfilesIfNeeded(at: index)
            return remoteDeviceProfiles[index].id
        }
        let profile = RemoteDeviceProfile(
            model: model,
            bluetoothIdentifier: identifier,
            seededDefaultApplicationProfiles: Self.defaultSeededApplicationBundleIDs(for: model),
            mappings: Self.defaultMappings(for: model)
        )
        remoteDeviceProfiles.append(profile)
        return profile.id
    }

    @discardableResult
    func registerHIDRemote(fingerprint: String, model: RemoteModel = .unknown) -> UUID? {
        if let existing = remoteDeviceProfiles.first(where: { $0.hidFingerprint == fingerprint }) {
            return existing.id
        }
        if model.isATVVRemote {
            let candidates = remoteDeviceProfiles.indices.filter {
                remoteDeviceProfiles[$0].model == model && remoteDeviceProfiles[$0].hidFingerprint == nil
            }
            if candidates.count == 1, let index = candidates.first {
                remoteDeviceProfiles[index].hidFingerprint = fingerprint
                seedDefaultApplicationProfilesIfNeeded(at: index)
                return remoteDeviceProfiles[index].id
            }
            // Multiple independent BLE identities cannot be joined by a product label alone.
            let profile = RemoteDeviceProfile(
                model: model,
                hidFingerprint: fingerprint,
                seededDefaultApplicationProfiles: Self.defaultSeededApplicationBundleIDs(for: model),
                mappings: Self.defaultMappings(for: model)
            )
            remoteDeviceProfiles.append(profile)
            return profile.id
        }
        let candidates = remoteDeviceProfiles.indices.filter {
            let profile = remoteDeviceProfiles[$0]
            return profile.hidFingerprint == nil &&
                (profile.model == model || model == .unknown &&
                    [RemoteModel.rc001, .rc003, .unknown].contains(profile.model))
        }
        guard candidates.count <= 1 else {
            AppLogger.shared.write("REMOTE HID binding_deferred reason=ambiguous_bluetooth_profiles")
            return nil
        }
        if let index = candidates.first {
            remoteDeviceProfiles[index].hidFingerprint = fingerprint
            seedDefaultApplicationProfilesIfNeeded(at: index)
            return remoteDeviceProfiles[index].id
        }
        let profile = RemoteDeviceProfile(
            model: model,
            hidFingerprint: fingerprint,
            seededDefaultApplicationProfiles: Self.defaultSeededApplicationBundleIDs(for: model),
            mappings: Self.defaultMappings(for: model)
        )
        remoteDeviceProfiles.append(profile)
        return profile.id
    }

    func profileID(forBluetoothIdentifier identifier: UUID) -> UUID? {
        remoteDeviceProfiles.first(where: { $0.bluetoothIdentifier == identifier })?.id
    }

    func profileID(forHIDFingerprint fingerprint: String) -> UUID? {
        remoteDeviceProfiles.first(where: { $0.hidFingerprint == fingerprint })?.id
    }

    func bindHIDFingerprint(_ fingerprint: String, to profileID: UUID) {
        guard let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }) else { return }
        for candidate in remoteDeviceProfiles.indices where remoteDeviceProfiles[candidate].hidFingerprint == fingerprint {
            remoteDeviceProfiles[candidate].hidFingerprint = nil
        }
        remoteDeviceProfiles[index].hidFingerprint = fingerprint
    }

    /// The system name is a display cache, never a device identity or a stored numbered label.
    @discardableResult
    func updateRemoteProfileSystemName(
        _ profileID: UUID,
        name: String?
    ) -> Bool {
        guard let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }),
              let observed = RemoteDeviceNamePolicy.observedSystemName(from: name),
              remoteDeviceProfiles[index].lastObservedSystemName != observed
        else { return false }
        remoteDeviceProfiles[index].lastObservedSystemName = observed
        return true
    }

    @discardableResult
    func updateRemoteProfileCustomName(
        _ profileID: UUID,
        name: String?
    ) -> Bool {
        guard let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }) else {
            return false
        }
        let normalized = RemoteDeviceNamePolicy.normalizedAlias(name) ?? ""
        guard remoteDeviceProfiles[index].customName != normalized else { return false }
        remoteDeviceProfiles[index].customName = normalized
        AppLogger.shared.write(
            "SETTINGS REMOTE_ALIAS updated profile=\(profileID) has_alias=\(!normalized.isEmpty)"
        )
        return true
    }

    @discardableResult
    func updateRemoteProfileHardwareShortID(
        _ profileID: UUID,
        shortID: String?
    ) -> Bool {
        guard let normalized = RemoteDeviceNamePolicy.normalizedShortIdentifier(shortID),
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }),
              remoteDeviceProfiles[index].hardwareShortID != normalized
        else { return false }
        remoteDeviceProfiles[index].hardwareShortID = normalized
        return true
    }

    func updateRemoteProfileModel(_ profileID: UUID, model: RemoteModel) {
        guard model != .unknown,
              let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }),
              remoteDeviceProfiles[index].model != model
        else { return }
        var profile = remoteDeviceProfiles[index]
        let resolvesUnknownModel = profile.model == .unknown
        if resolvesUnknownModel {
            let defaults = Self.defaultMappings(for: model)
            profile.mappings.buttonBindings = defaults.buttonBindings.merging(profile.mappings.buttonBindings) {
                _, saved in saved
            }
            profile.mappings.secondaryButtonBindings = defaults.secondaryButtonBindings.merging(
                profile.mappings.secondaryButtonBindings
            ) { presets, saved in presets.merging(saved) { _, customized in customized } }
        }
        profile.model = model
        remoteDeviceProfiles[index] = profile
        if resolvesUnknownModel, selectedRemoteProfileID == profileID {
            withLoadingRemoteProfile {
                buttonBindings = profile.mappings.parsedButtonBindings
                secondaryButtonBindings = profile.mappings.parsedSecondaryButtonBindings
            }
        }
        seedDefaultApplicationProfilesIfNeeded(at: index)
    }

    func setAction(_ action: ButtonAction, for button: RemoteButton, trigger: ButtonTrigger) {
        guard trigger != .singleClick else {
            setAction(action, for: button)
            return
        }

        var bindings = secondaryButtonBindings[button] ?? [:]
        let shortcut = bindings[trigger]?.shortcut
        let shortcutDeliveryMode = action == .customShortcut ? bindings[trigger]?.shortcutDeliveryMode : nil
        let applicationProfileID = bindings[trigger]?.applicationProfileID
        let urlString = bindings[trigger]?.urlString
        let phraseText = action == .textSnippet ? bindings[trigger]?.phraseText : nil
        bindings[trigger] = ConfiguredButtonAction(
            action: action,
            shortcut: shortcut,
            shortcutDeliveryMode: shortcutDeliveryMode,
            applicationProfileID: applicationProfileID,
            urlString: urlString,
            phraseText: phraseText
        )
        secondaryButtonBindings[button] = bindings.isEmpty ? nil : bindings
    }

    func setURLString(
        _ urlString: String?,
        for button: RemoteButton,
        trigger: ButtonTrigger
    ) {
        let normalized = CustomActionURLPolicy.normalizedInput(urlString)
        guard trigger != .singleClick else {
            buttonURLs[button] = normalized
            return
        }
        guard var bindings = secondaryButtonBindings[button], var binding = bindings[trigger] else {
            return
        }
        binding.urlString = normalized
        bindings[trigger] = binding
        secondaryButtonBindings[button] = bindings
    }

    func setShortcut(
        _ shortcut: CustomKeyboardShortcut?,
        for button: RemoteButton,
        trigger: ButtonTrigger
    ) {
        guard trigger != .singleClick else {
            setShortcut(shortcut, for: button)
            return
        }
        guard var bindings = secondaryButtonBindings[button], var binding = bindings[trigger] else {
            return
        }
        binding.shortcut = shortcut
        binding.shortcutDeliveryMode = binding.storedShortcutDeliveryMode
        bindings[trigger] = binding
        secondaryButtonBindings[button] = bindings
    }

    func resetBindings() {
        withMappingEdit {
            let mappings = Self.defaultMappings(for: selectedRemoteProfile?.model ?? .unknown)
            buttonBindings = mappings.parsedButtonBindings
            buttonShortcuts = [:]
            buttonShortcutDeliveryModes = [:]
            buttonApplicationProfileIDs = [:]
            buttonURLs = [:]
            buttonPhraseTexts = [:]
            secondaryButtonBindings = mappings.parsedSecondaryButtonBindings
            pruneAllMatchingApplicationOverrides(for: selectedRemoteProfileID)
        }
        AppLogger.shared.write("SETTINGS MAPPING reset profile_scoped=\(selectedRemoteProfileID != nil)")
    }
}

extension AppSettings {
    static func defaultMappings(for model: RemoteModel) -> RemoteDeviceMappings {
        RemoteCatalog.defaultMappings(for: model)
    }

    static func defaultApplicationButtonProfiles(for model: RemoteModel) -> [String: ApplicationButtonProfile] {
        RemoteCatalog.descriptor(for: model).defaultApplicationProfiles
    }

    static func defaultSeededApplicationBundleIDs(for model: RemoteModel) -> [String] {
        Array(defaultApplicationButtonProfiles(for: model).keys).sorted()
    }

    @discardableResult
    static func seedDefaultApplicationProfilesIfNeeded(in profile: inout RemoteDeviceProfile) -> Bool {
        let defaults = defaultApplicationButtonProfiles(for: profile.model)
        guard !defaults.isEmpty else { return false }

        var seeded = Set(profile.seededDefaultApplicationProfiles ?? [])
        var appProfiles = profile.mappings.parsedApplicationButtonProfiles
        var changed = false

        for (bundleID, defaultProfile) in defaults where !seeded.contains(bundleID) {
            seeded.insert(bundleID)
            if appProfiles[bundleID] == nil {
                appProfiles[bundleID] = defaultProfile
            }
            changed = true
        }

        guard changed else { return false }
        profile.seededDefaultApplicationProfiles = seeded.sorted()
        let mappings = profile.mappings
        profile.mappings = RemoteDeviceMappings(
            buttonBindings: mappings.parsedButtonBindings,
            buttonShortcuts: mappings.parsedButtonShortcuts,
            buttonShortcutDeliveryModes: mappings.parsedButtonShortcutDeliveryModes,
            buttonApplicationProfileIDs: mappings.parsedButtonApplicationProfileIDs,
            buttonURLs: mappings.parsedButtonURLs,
            buttonPhraseTexts: mappings.parsedButtonPhraseTexts,
            secondaryButtonBindings: mappings.parsedSecondaryButtonBindings,
            applicationButtonProfiles: appProfiles
        )
        return true
    }

    @discardableResult
    func seedDefaultApplicationProfilesIfNeeded(at index: Int) -> Bool {
        guard remoteDeviceProfiles.indices.contains(index) else { return false }
        var profile = remoteDeviceProfiles[index]
        guard Self.seedDefaultApplicationProfilesIfNeeded(in: &profile) else { return false }
        remoteDeviceProfiles[index] = profile
        if profile.id == selectedRemoteProfileID {
            withLoadingRemoteProfile {
                applicationButtonProfiles = profile.mappings.parsedApplicationButtonProfiles
            }
        }
        return true
    }

    static let defaultSecondaryBindings: [RemoteButton: [ButtonTrigger: ConfiguredButtonAction]] = [
        .ok: [.longPress: ConfiguredButtonAction(action: .commandReturn, shortcut: nil)],
        .back: [.longPress: ConfiguredButtonAction(action: .commandDelete, shortcut: nil)],
    ]

    static let defaultBindings: [RemoteButton: ButtonAction] = [
        .power: .deleteBackward,
        .up: .arrowUp,
        .left: .arrowLeft,
        .ok: .returnKey,
        .right: .arrowRight,
        .down: .arrowDown,
        .back: .escape,
        .volumeUp: .volumeUp,
        .home: .appSwitcher,
        .volumeDown: .volumeDown,
        .menu: .contextMenu,
        .tv: .playPause,
        .playPause: .playPause,
        .mute: .volumeMute,
        .pageUp: .scrollUp,
        .pageDown: .scrollDown,
        .delete: .deleteBackward,
    ]
}
