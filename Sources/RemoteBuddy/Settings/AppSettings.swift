import Combine
import Foundation

/// Safety cap options (in minutes) for continuous or hands-free voice sessions across
/// supported remotes (such as G9N9N and T1), stopping forgotten sessions automatically.
enum VoiceAutoStopDuration: Int, CaseIterable, Codable, Identifiable {
    case threeMinutes = 3
    case fiveMinutes = 5
    case tenMinutes = 10
    case fifteenMinutes = 15
    case thirtyMinutes = 30

    static let keepaliveIntervalSeconds = 10

    var id: Int { rawValue }
    var minutes: Int { rawValue }
    var timeInterval: TimeInterval { TimeInterval(rawValue * 60) }

    var maxKeepaliveExtensions: Int {
        (rawValue * 60) / Self.keepaliveIntervalSeconds
    }

    var titleKey: String {
        switch self {
        case .threeMinutes:
            return "about.preferences.voice_auto_stop_duration.3m"
        case .fiveMinutes:
            return "about.preferences.voice_auto_stop_duration.5m"
        case .tenMinutes:
            return "about.preferences.voice_auto_stop_duration.10m"
        case .fifteenMinutes:
            return "about.preferences.voice_auto_stop_duration.15m"
        case .thirtyMinutes:
            return "about.preferences.voice_auto_stop_duration.30m"
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let currentOnboardingVersion = 1

    enum Keys {
        static let catalogApplicationIntegrations = "catalogApplicationIntegrations"
        static let gainDB = "gainDB"
        static let buttonMappings = "buttonMappings"
        static let customApplicationProfiles = "customApplicationProfiles"
        static let customApplicationIntegrations = "customApplicationIntegrations"
        static let remoteDeviceProfiles = "remoteDeviceProfiles"
        static let selectedRemoteProfileID = "selectedRemoteProfileID"
        static let applicationLanguage = "applicationLanguage"
        static let appearanceMode = "appearanceMode"
        static let showDockIcon = "showDockIcon"
        static let showStatusBarIcon = "showStatusBarIcon"
        static let statusItemIconStyle = "statusItemIconStyle"
        static let openMainWindowAtLaunch = "openMainWindowAtLaunch"
        static let receiveUpdateNotifications = "receiveUpdateNotifications"
        static let diagnosticLoggingEnabled = AppLogger.diagnosticLoggingEnabledKey
        static let g9n9nBluetoothLogRecoveryEnabled = "g9n9nBluetoothLogRecoveryEnabled"
        static let voiceTapModeEnabled = "voiceTapModeEnabled"
        static let voiceKeyMode = "voiceKeyMode"
        static let voiceAutoStopMinutes = "voiceAutoStopMinutes"
        static let hideAllActionFeedback = "hideAllActionFeedback"
        static let hideSuccessActionFeedback = "hideSuccessActionFeedback"
        static let lastLaunchedBuild = "launch.lastLaunchedBuild"
        static let onboardingPurpose = "onboarding.purpose"
        static let onboardingCompletedVersion = "onboarding.completedVersion"
        static let onboardingStep = "onboarding.step"
        static let onboardingControlSource = "onboarding.controlSource"
        static let onboardingDevice = "onboarding.device"
        static let onboardingVoiceTool = "onboarding.voiceTool"
        static let bypassInputSourceSwitching = "voiceTool.bypassInputSourceSwitching"
        static let onboardingPreferredGesture = "onboarding.preferredGesture"
        static let onboardingVerifiedVoiceBinding = "onboarding.verifiedVoiceBinding"
        static let onboardingStagedVoiceBinding = "onboarding.stagedVoiceBinding"
        static let onboardingVoiceTrigger = "onboarding.voiceTrigger"
        static let firstUseEvents = "onboarding.diagnostics.events"
        static let firstUseStepStartedAt = "onboarding.diagnostics.stepStartedAt"
        static let firstUseLastSignature = "onboarding.diagnostics.lastSignature"
        static let persistenceFailureNoticeDismissed = "persistenceFailureNoticeDismissed"
        static let nextGeneralTipIndex = "generalTips.nextIndex"
    }

    let defaults: UserDefaults
    /// Bundle identifier of the frontmost application; injectable for tests.
    var frontmostApplicationBundleIdentifier: () -> String? = {
        ApplicationButtonProfiles.currentFrontmostBundleIdentifier()
    }

    @Published private var storedGainDB: Double
    var gainDB: Double {
        get { storedGainDB }
        set {
            let normalized = Self.normalizedGain(newValue)
            let changed = storedGainDB != normalized
            if changed { storedGainDB = normalized }
            if (defaults.object(forKey: Keys.gainDB) as? NSNumber)?.doubleValue != normalized {
                defaults.set(normalized, forKey: Keys.gainDB)
            }
            if changed { saveSelectedRemoteGain() }
        }
    }

    var selectedAudioDeviceUID: String { BuddyMicrophoneDevicePolicy.deviceUID }

    func setBaseBinding(_ configured: ConfiguredButtonAction, for button: RemoteButton,
                        trigger: ButtonTrigger, profileID: UUID?) {
        AppLogger.shared.write(
            "SETTINGS MAPPING updated button=\(button.rawValue) trigger=\(trigger.rawValue) " +
                "action=\(configured.action.rawValue) profile_scoped=\(profileID != nil)"
        )

        withMappingEdit {
            if let profileID, profileID != selectedRemoteProfileID {
                if let index = remoteDeviceProfiles.firstIndex(where: { $0.id == profileID }) {
                    let mappings = remoteDeviceProfiles[index].mappings
                    var parsedBindings = mappings.parsedButtonBindings
                    var parsedShortcuts = mappings.parsedButtonShortcuts
                    var parsedDeliveryModes = mappings.parsedButtonShortcutDeliveryModes
                    var parsedAppIDs = mappings.parsedButtonApplicationProfileIDs
                    var parsedURLs = mappings.parsedButtonURLs
                    var parsedPhraseTexts = mappings.parsedButtonPhraseTexts
                    var parsedSecondary = mappings.parsedSecondaryButtonBindings
                    if trigger == .singleClick {
                        parsedBindings[button] = configured.action
                        if let shortcut = configured.shortcut {
                            parsedShortcuts[button] = shortcut
                        } else {
                            parsedShortcuts.removeValue(forKey: button)
                        }
                        parsedDeliveryModes[button] = configured.storedShortcutDeliveryMode
                        if let appID = configured.applicationProfileID {
                            parsedAppIDs[button] = appID
                        } else {
                            parsedAppIDs.removeValue(forKey: button)
                        }
                        if let url = CustomActionURLPolicy.normalizedInput(configured.urlString) {
                            parsedURLs[button] = url
                        } else {
                            parsedURLs.removeValue(forKey: button)
                        }
                        if configured.action == .textSnippet,
                           let phrase = DirectPhrasePolicy.normalizedInput(configured.phraseText) {
                            parsedPhraseTexts[button] = phrase
                        } else {
                            parsedPhraseTexts.removeValue(forKey: button)
                        }
                    } else {
                        var secondary = parsedSecondary[button] ?? [:]
                        var stored = configured
                        stored.shortcutDeliveryMode = configured.storedShortcutDeliveryMode
                        stored.phraseText = configured.action == .textSnippet
                            ? DirectPhrasePolicy.normalizedInput(configured.phraseText)
                            : nil
                        secondary[trigger] = stored
                        parsedSecondary[button] = secondary
                    }
                    remoteDeviceProfiles[index].mappings = RemoteDeviceMappings(
                        buttonBindings: parsedBindings,
                        buttonShortcuts: parsedShortcuts,
                        buttonShortcutDeliveryModes: parsedDeliveryModes,
                        buttonApplicationProfileIDs: parsedAppIDs,
                        buttonURLs: parsedURLs,
                        buttonPhraseTexts: parsedPhraseTexts,
                        secondaryButtonBindings: parsedSecondary,
                        applicationButtonProfiles: mappings.parsedApplicationButtonProfiles
                    )
                }
            } else {
                if trigger == .singleClick {
                    buttonBindings[button] = configured.action
                    if let shortcut = configured.shortcut {
                        buttonShortcuts[button] = shortcut
                    } else {
                        buttonShortcuts.removeValue(forKey: button)
                    }
                    buttonShortcutDeliveryModes[button] = configured.storedShortcutDeliveryMode
                    if let appID = configured.applicationProfileID {
                        buttonApplicationProfileIDs[button] = appID
                    } else {
                        buttonApplicationProfileIDs.removeValue(forKey: button)
                    }
                    if let url = CustomActionURLPolicy.normalizedInput(configured.urlString) {
                        buttonURLs[button] = url
                    } else {
                        buttonURLs.removeValue(forKey: button)
                    }
                    if configured.action == .textSnippet,
                       let phrase = DirectPhrasePolicy.normalizedInput(configured.phraseText) {
                        buttonPhraseTexts[button] = phrase
                    } else {
                        buttonPhraseTexts.removeValue(forKey: button)
                    }
                } else {
                    var secondary = secondaryButtonBindings[button] ?? [:]
                    var stored = configured
                    stored.shortcutDeliveryMode = configured.storedShortcutDeliveryMode
                    stored.phraseText = configured.action == .textSnippet
                        ? DirectPhrasePolicy.normalizedInput(configured.phraseText)
                        : nil
                    secondary[trigger] = stored
                    secondaryButtonBindings[button] = secondary
                }
            }
            pruneMatchingApplicationOverrides(for: button, trigger: trigger, profileID: profileID)
        }
    }

    @Published var buttonBindings: [RemoteButton: ButtonAction] {
        didSet { if oldValue != buttonBindings { mappingDidChange() } }
    }

    @Published var buttonShortcuts: [RemoteButton: CustomKeyboardShortcut] {
        didSet { if oldValue != buttonShortcuts { mappingDidChange() } }
    }

    @Published var buttonShortcutDeliveryModes: [RemoteButton: ShortcutDeliveryMode] {
        didSet { if oldValue != buttonShortcutDeliveryModes { mappingDidChange() } }
    }

    @Published var buttonApplicationProfileIDs: [RemoteButton: UUID] {
        didSet { if oldValue != buttonApplicationProfileIDs { mappingDidChange() } }
    }

    @Published var buttonURLs: [RemoteButton: String] {
        didSet { if oldValue != buttonURLs { mappingDidChange() } }
    }

    @Published var buttonPhraseTexts: [RemoteButton: String] {
        didSet { if oldValue != buttonPhraseTexts { mappingDidChange() } }
    }

    @Published var secondaryButtonBindings: [RemoteButton: [ButtonTrigger: ConfiguredButtonAction]] {
        didSet { if oldValue != secondaryButtonBindings { mappingDidChange() } }
    }

    @Published var applicationButtonProfiles: [String: ApplicationButtonProfile] {
        didSet { if oldValue != applicationButtonProfiles { mappingDidChange() } }
    }

    @Published var customApplicationProfiles: [CustomApplicationProfile] {
        didSet { saveCustomApplicationProfiles() }
    }

    @Published var catalogApplicationIntegrations: [String: CatalogApplicationIntegrationConfig] {
        didSet { saveCatalogApplicationIntegrations() }
    }

    @Published var customApplicationIntegrations: [CustomApplicationIntegration] {
        didSet { saveCustomApplicationIntegrations() }
    }

    @Published var remoteDeviceProfiles: [RemoteDeviceProfile] {
        didSet { saveRemoteDeviceProfiles() }
    }

    @Published var selectedRemoteProfileID: UUID? {
        didSet { defaults.set(selectedRemoteProfileID?.uuidString, forKey: Keys.selectedRemoteProfileID) }
    }

    @Published var applicationLanguage: AppLanguage {
        didSet { defaults.set(applicationLanguage.rawValue, forKey: Keys.applicationLanguage) }
    }

    @Published var appearanceMode: AppAppearanceMode {
        didSet { defaults.set(appearanceMode.rawValue, forKey: Keys.appearanceMode) }
    }

    @Published var showDockIcon: Bool {
        didSet { defaults.set(showDockIcon, forKey: Keys.showDockIcon) }
    }

    @Published var showStatusBarIcon: Bool {
        didSet { defaults.set(showStatusBarIcon, forKey: Keys.showStatusBarIcon) }
    }

    @Published var statusItemIconStyle: StatusItemIconStyle {
        didSet { defaults.set(statusItemIconStyle.rawValue, forKey: Keys.statusItemIconStyle) }
    }

    @Published var openMainWindowAtLaunch: Bool {
        didSet { defaults.set(openMainWindowAtLaunch, forKey: Keys.openMainWindowAtLaunch) }
    }

    @Published var receiveUpdateNotifications: Bool {
        didSet {
            defaults.set(receiveUpdateNotifications, forKey: Keys.receiveUpdateNotifications)
        }
    }

    @Published var diagnosticLoggingEnabled: Bool {
        didSet {
            defaults.set(diagnosticLoggingEnabled, forKey: Keys.diagnosticLoggingEnabled)
            if defaults === UserDefaults.standard, !AppLogger.isTestProcess() {
                AppLogger.shared.setEnabled(diagnosticLoggingEnabled)
            }
        }
    }

    @Published var g9n9nBluetoothLogRecoveryEnabled: Bool {
        didSet {
            defaults.set(
                g9n9nBluetoothLogRecoveryEnabled,
                forKey: Keys.g9n9nBluetoothLogRecoveryEnabled
            )
        }
    }

    @Published var voiceTapModeEnabled: Bool {
        didSet {
            defaults.set(
                voiceTapModeEnabled,
                forKey: Keys.voiceTapModeEnabled
            )
        }
    }

    /// 语音键触发语音输入工具时发送的按键，例如 Fn/Globe、Command 或 Option。
    @Published var voiceKeyMode: VoiceKeyMode {
        didSet {
            defaults.set(voiceKeyMode.rawValue, forKey: Keys.voiceKeyMode)
        }
    }

    // Session-only voice trigger state. Starts in `.primary`, switches to `.secondary(mode)`
    // via mapped buttons, and always resets to `.primary` when passing through onboarding.
    @Published var voiceShortcutState: VoiceShortcutState = .primary
    private(set) var voiceShortcutResetGeneration: UInt64 = 0
    /// Synchronously notifies the runtime controller when settings reset to `.primary`
    /// so queued temporary switches are cancelled immediately without relying on Combine.
    var onVoiceShortcutResetToPrimary: ((_ hadSecondaryState: Bool) -> Void)?

    func resetVoiceShortcutToPrimary() {
        let hadSecondaryState = voiceShortcutState.isSecondary
        voiceShortcutState = .primary
        voiceShortcutResetGeneration &+= 1
        onVoiceShortcutResetToPrimary?(hadSecondaryState)
    }

    /// 自动停麦安全上限（分钟），适用于 G9N9N、T1 等点按免提或硬件保活收音模式。
    @Published var voiceAutoStopDuration: VoiceAutoStopDuration {
        didSet {
            defaults.set(voiceAutoStopDuration.rawValue, forKey: Keys.voiceAutoStopMinutes)
        }
    }

    @Published var hideAllActionFeedback: Bool {
        didSet {
            defaults.set(hideAllActionFeedback, forKey: Keys.hideAllActionFeedback)
        }
    }

    @Published var hideSuccessActionFeedback: Bool {
        didSet {
            defaults.set(hideSuccessActionFeedback, forKey: Keys.hideSuccessActionFeedback)
        }
    }

    private(set) var isLoadingRemoteProfile = false
    private var isEditingMappings = false
    private var mappingNeedsPersistence = false
    private var profilesNeedPersistence = false

    func withLoadingRemoteProfile<T>(_ block: () throws -> T) rethrows -> T {
        isLoadingRemoteProfile = true
        defer { isLoadingRemoteProfile = false }
        return try block()
    }

    func withMappingEdit(_ block: () -> Void) {
        guard !isEditingMappings else { block(); return }
        isEditingMappings = true
        block()
        if mappingNeedsPersistence {
            mappingNeedsPersistence = false
            saveButtonMappings()
        }
        isEditingMappings = false
        if profilesNeedPersistence {
            profilesNeedPersistence = false
            saveRemoteDeviceProfiles()
        }
    }

    func mappingDidChange() {
        guard !isLoadingRemoteProfile else { return }
        if isEditingMappings {
            mappingNeedsPersistence = true
        } else {
            saveButtonMappings()
        }
    }

    /// Raw JSON dictionaries for remote profiles saved by a newer app version (for example,
    /// containing an unknown `RemoteModel` raw value). Preserved across saves so running an
    /// older build does not wipe either known remotes or the newer build's profiles.
    private var preservedUnknownRemoteProfileObjects: [[String: Any]] = []

    func saveRemoteDeviceProfiles() {
        if isEditingMappings {
            profilesNeedPersistence = true
        } else if preservedUnknownRemoteProfileObjects.isEmpty {
            encodeAndSave(remoteDeviceProfiles, forKey: Keys.remoteDeviceProfiles)
        } else {
            do {
                let encodedKnown = try JSONEncoder().encode(remoteDeviceProfiles)
                guard var combined = try JSONSerialization.jsonObject(with: encodedKnown) as? [Any] else {
                    throw CocoaError(.coderReadCorrupt)
                }
                let knownIDs = Set(remoteDeviceProfiles.map { $0.id.uuidString.lowercased() })
                for preserved in preservedUnknownRemoteProfileObjects {
                    if let rawID = preserved["id"] as? String, knownIDs.contains(rawID.lowercased()) {
                        continue
                    }
                    combined.append(preserved)
                }
                let combinedData = try JSONSerialization.data(withJSONObject: combined)
                defaults.set(combinedData, forKey: Keys.remoteDeviceProfiles)
                clearPersistenceFailure(forKey: Keys.remoteDeviceProfiles)
            } catch {
                AppLogger.shared.write(
                    "SETTINGS ERROR save failed for \(Keys.remoteDeviceProfiles): \(Self.describeEncodingError(error))"
                )
                recordPersistenceFailure(forKey: Keys.remoteDeviceProfiles)
            }
        }
    }

    // Session-only routing: a fresh launch still opens the General page.
    var completedOnboardingDestination: SettingsSection = .general

    @Published var onboardingPurpose: OnboardingPurpose {
        didSet { defaults.set(onboardingPurpose.rawValue, forKey: Keys.onboardingPurpose) }
    }

    @Published var onboardingCompletedVersion: Int {
        didSet {
            defaults.set(onboardingCompletedVersion, forKey: Keys.onboardingCompletedVersion)
        }
    }

    @Published var onboardingStep: OnboardingStep {
        didSet { defaults.set(onboardingStep.rawValue, forKey: Keys.onboardingStep) }
    }

    @Published var onboardingDevice: RemoteSetupDevice? {
        didSet { defaults.set(onboardingDevice?.rawValue, forKey: Keys.onboardingDevice) }
    }

    @Published var onboardingControlSource: OnboardingControlSource {
        didSet {
            defaults.set(onboardingControlSource.rawValue, forKey: Keys.onboardingControlSource)
        }
    }

    @Published var onboardingVoiceTool: OnboardingVoiceTool {
        didSet { defaults.set(onboardingVoiceTool.rawValue, forKey: Keys.onboardingVoiceTool) }
    }

    @Published var bypassInputSourceSwitching: Bool {
        didSet { defaults.set(bypassInputSourceSwitching, forKey: Keys.bypassInputSourceSwitching) }
    }

    @Published var onboardingPreferredGesture: VoiceGestureMode? {
        didSet {
            defaults.set(onboardingPreferredGesture?.rawValue, forKey: Keys.onboardingPreferredGesture)
        }
    }

    @Published var verifiedVoiceToolBinding: VoiceToolUserBinding? {
        didSet {
            if let verifiedVoiceToolBinding,
               let data = try? JSONEncoder().encode(verifiedVoiceToolBinding) {
                defaults.set(data, forKey: Keys.onboardingVerifiedVoiceBinding)
            } else {
                defaults.removeObject(forKey: Keys.onboardingVerifiedVoiceBinding)
            }
        }
    }

    @Published var onboardingVoiceTrigger: VoiceTriggerConfiguration? {
        didSet {
            if let onboardingVoiceTrigger, let data = try? JSONEncoder().encode(onboardingVoiceTrigger) {
                defaults.set(data, forKey: Keys.onboardingVoiceTrigger)
            } else { defaults.removeObject(forKey: Keys.onboardingVoiceTrigger) }
        }
    }

    var selectedVoiceTrigger: VoiceTriggerConfiguration {
        onboardingVoiceTrigger ?? VoiceTriggerConfiguration(
            voiceKeyMode: voiceKeyMode, voiceTapModeEnabled: voiceTapModeEnabled)
    }

    var isTestingVoiceTrigger: Bool {
        guard !isOnboardingComplete, onboardingStep == .voiceTest,
              let binding = stagedVoiceToolBinding else { return false }
        return binding.tool == onboardingVoiceTool && binding.validationState == .staged
    }

    var effectiveVoiceKeyMode: VoiceKeyMode {
        if isTestingVoiceTrigger { return stagedVoiceToolBinding?.shortcut ?? voiceKeyMode }
        if onboardingVoiceTool == .macosDictation { return voiceKeyMode }
        return voiceShortcutState.secondaryShortcut ?? voiceKeyMode
    }

    var effectiveVoiceTapModeEnabled: Bool {
        guard isTestingVoiceTrigger, let binding = stagedVoiceToolBinding else { return voiceTapModeEnabled }
        return binding.gestureMode == .toggle
    }

    @Published var stagedVoiceToolBinding: VoiceToolUserBinding?

    var isOnboardingComplete: Bool {
        onboardingCompletedVersion >= Self.currentOnboardingVersion
    }

    /// Keys whose stored data existed but could not be decoded on the last load. Unreadable
    /// entries are discarded immediately and only tracked here for runtime diagnostics.
    @Published private(set) var corruptedSettingKeys: [String] = []

    /// Storage keys whose latest JSON encoding attempt failed. Surfaced inline in Settings
    /// and cleared once a subsequent save for that key succeeds.
    @Published private(set) var persistenceFailedSettingKeys: [String] = []

    /// Set when the user closes the inline save-failure notice; persisted so it never reappears.
    @Published private(set) var persistenceFailureNoticeDismissed: Bool

    func dismissPersistenceFailureNotice() {
        persistenceFailureNoticeDismissed = true
        defaults.set(true, forKey: Keys.persistenceFailureNoticeDismissed)
        persistenceFailedSettingKeys.removeAll()
    }

    func recordPersistenceFailure(forKey key: String) {
        if !persistenceFailedSettingKeys.contains(key) {
            persistenceFailedSettingKeys.append(key)
        }
    }

    func clearPersistenceFailure(forKey key: String) {
        persistenceFailedSettingKeys.removeAll { $0 == key }
    }

    /// Discards unreadable stored data and logs the failure category so defaults recover cleanly.
    /// Static because callers run inside `init` before the instance is fully formed.
    private static func decodeSetting<T: Decodable>(
        _ type: T.Type,
        forKey key: String,
        from defaults: UserDefaults,
        corrupted: inout [String]
    ) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            defaults.removeObject(forKey: key)
            corrupted.append(key)
            AppLogger.shared.write(
                "SETTINGS decode_failed category=\(diagnosticSettingCategory(key)) " +
                "bytes=\(data.count) reason=\(diagnosticDecodeReason(error))"
            )
            return nil
        }
    }

    private static func decodeRemoteDeviceProfiles(
        from defaults: UserDefaults,
        corrupted: inout [String]
    ) -> (profiles: [RemoteDeviceProfile], preserved: [[String: Any]]) {
        guard let data = defaults.data(forKey: Keys.remoteDeviceProfiles) else {
            return ([], [])
        }
        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode([RemoteDeviceProfile].self, from: data) {
            return (decoded, [])
        }
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            defaults.removeObject(forKey: Keys.remoteDeviceProfiles)
            corrupted.append(Keys.remoteDeviceProfiles)
            AppLogger.shared.write(
                "SETTINGS decode_failed category=\(diagnosticSettingCategory(Keys.remoteDeviceProfiles)) " +
                "bytes=\(data.count) reason=data_corrupted"
            )
            return ([], [])
        }
        var decodedProfiles: [RemoteDeviceProfile] = []
        var preserved: [[String: Any]] = []
        for element in rawArray {
            if JSONSerialization.isValidJSONObject(element),
               let elementData = try? JSONSerialization.data(withJSONObject: element),
               let profile = try? decoder.decode(RemoteDeviceProfile.self, from: elementData) {
                decodedProfiles.append(profile)
            } else if let dict = element as? [String: Any],
                      dict["id"] is String,
                      dict["model"] is String {
                preserved.append(dict)
            }
        }
        if decodedProfiles.isEmpty && preserved.isEmpty && !rawArray.isEmpty {
            defaults.removeObject(forKey: Keys.remoteDeviceProfiles)
            corrupted.append(Keys.remoteDeviceProfiles)
            AppLogger.shared.write(
                "SETTINGS decode_failed category=\(diagnosticSettingCategory(Keys.remoteDeviceProfiles)) " +
                "bytes=\(data.count) reason=data_corrupted"
            )
            return ([], [])
        }
        if !preserved.isEmpty {
            AppLogger.shared.write(
                "SETTINGS preserved_unknown_remote_profiles decoded=\(decodedProfiles.count) preserved=\(preserved.count)"
            )
        }
        return (decodedProfiles, preserved)
    }

    static func diagnosticSettingCategory(_ key: String) -> String {
        switch key {
        case "remoteDeviceProfiles": "remote_profiles"
        case Keys.buttonMappings:
            "button_mapping"
        case "customApplicationProfiles": "custom_apps"
        case Keys.catalogApplicationIntegrations: "catalog_app_integrations"
        case Keys.customApplicationIntegrations: "custom_app_integrations"
        case "onboarding.stagedVoiceBinding": "onboarding"
        default: "other"
        }
    }

    static func diagnosticDecodeReason(_ error: Error) -> String {
        switch error {
        case DecodingError.dataCorrupted: "data_corrupted"
        case DecodingError.keyNotFound: "key_missing"
        case DecodingError.typeMismatch: "type_mismatch"
        case DecodingError.valueNotFound: "value_missing"
        default: "unknown"
        }
    }

    static func normalizedGain(_ value: Double) -> Double {
        value.isFinite ? min(24, max(0, value)) : 10
    }

    init(defaults: UserDefaults = .standard) {
        var corruptedKeys: [String] = []
        self.defaults = defaults
        persistenceFailureNoticeDismissed = defaults.bool(forKey: Keys.persistenceFailureNoticeDismissed)
        Self.discardInterruptedOnboardingTrial(in: defaults)
        remoteDeviceProfiles = []
        selectedRemoteProfileID = nil
        storedGainDB = defaults.object(forKey: Keys.gainDB) == nil
            ? 10.0
            : Self.normalizedGain(defaults.double(forKey: Keys.gainDB))

        let shouldSeedSecondaryBindings = defaults.object(forKey: Keys.buttonMappings) == nil &&
            defaults.object(forKey: Keys.remoteDeviceProfiles) == nil
        let mappings = Self.decodeSetting(RemoteDeviceMappings.self, forKey: Keys.buttonMappings,
            from: defaults, corrupted: &corruptedKeys)
        buttonBindings = Self.defaultBindings.merging(mappings?.parsedButtonBindings ?? [:]) { _, saved in saved }
        buttonShortcuts = mappings?.parsedButtonShortcuts ?? [:]
        buttonShortcutDeliveryModes = mappings?.parsedButtonShortcutDeliveryModes ?? [:]
        buttonApplicationProfileIDs = mappings?.parsedButtonApplicationProfileIDs ?? [:]
        buttonURLs = mappings?.parsedButtonURLs ?? [:]
        buttonPhraseTexts = mappings?.parsedButtonPhraseTexts ?? [:]
        secondaryButtonBindings = mappings?.parsedSecondaryButtonBindings ??
            (shouldSeedSecondaryBindings ? Self.defaultSecondaryBindings : [:])
        applicationButtonProfiles = mappings?.parsedApplicationButtonProfiles ?? [:]

        customApplicationProfiles = Self.decodeSetting(
            [CustomApplicationProfile].self,
            forKey: Keys.customApplicationProfiles,
            from: defaults,
            corrupted: &corruptedKeys
        ) ?? []

        let decodedCatalogIntegrations = Self.decodeSetting(
            [String: CatalogApplicationIntegrationConfig].self,
            forKey: Keys.catalogApplicationIntegrations,
            from: defaults,
            corrupted: &corruptedKeys
        ) ?? [:]
        catalogApplicationIntegrations = Self.sanitizeCatalogApplicationIntegrations(decodedCatalogIntegrations)

        let decodedCustomIntegrations = Self.decodeSetting(
            [CustomApplicationIntegration].self,
            forKey: Keys.customApplicationIntegrations,
            from: defaults,
            corrupted: &corruptedKeys
        ) ?? []
        customApplicationIntegrations = Self.sanitizeCustomApplicationIntegrations(decodedCustomIntegrations)

        applicationLanguage = AppLanguage(
            rawValue: defaults.string(forKey: Keys.applicationLanguage) ?? ""
        ) ?? .system
        appearanceMode = AppAppearanceMode(
            rawValue: defaults.string(forKey: Keys.appearanceMode) ?? ""
        ) ?? .system
        showDockIcon = defaults.bool(forKey: Keys.showDockIcon)
        showStatusBarIcon = defaults.object(forKey: Keys.showStatusBarIcon) == nil
            ? true
            : defaults.bool(forKey: Keys.showStatusBarIcon)
        statusItemIconStyle = defaults.string(forKey: Keys.statusItemIconStyle)
            .flatMap(StatusItemIconStyle.init(rawValue:)) ?? .buddy
        openMainWindowAtLaunch = defaults.object(forKey: Keys.openMainWindowAtLaunch) == nil
            ? true
            : defaults.bool(forKey: Keys.openMainWindowAtLaunch)
        receiveUpdateNotifications = defaults.object(forKey: Keys.receiveUpdateNotifications) == nil
            ? true
            : defaults.bool(forKey: Keys.receiveUpdateNotifications)
        diagnosticLoggingEnabled = defaults.object(forKey: Keys.diagnosticLoggingEnabled) == nil
            ? true
            : defaults.bool(forKey: Keys.diagnosticLoggingEnabled)
        g9n9nBluetoothLogRecoveryEnabled = defaults.bool(forKey: Keys.g9n9nBluetoothLogRecoveryEnabled)
        voiceTapModeEnabled = defaults.bool(forKey: Keys.voiceTapModeEnabled)
        voiceKeyMode = VoiceKeyMode(
            rawValue: defaults.string(forKey: Keys.voiceKeyMode) ?? ""
        ) ?? .suggestedShortcut
        let storedVoiceAutoStopMinutes = (defaults.object(forKey: Keys.voiceAutoStopMinutes) as? NSNumber)?.intValue
        voiceAutoStopDuration = storedVoiceAutoStopMinutes
            .flatMap(VoiceAutoStopDuration.init(rawValue:)) ?? .fiveMinutes
        hideAllActionFeedback = defaults.bool(forKey: Keys.hideAllActionFeedback)
        hideSuccessActionFeedback = defaults.object(forKey: Keys.hideSuccessActionFeedback) == nil
            ? true
            : defaults.bool(forKey: Keys.hideSuccessActionFeedback)
        onboardingPurpose = defaults.string(forKey: Keys.onboardingPurpose)
            .flatMap(OnboardingPurpose.init(rawValue:)) ?? .initialSetup
        onboardingCompletedVersion = defaults.integer(forKey: Keys.onboardingCompletedVersion)
        onboardingStep = defaults.string(forKey: Keys.onboardingStep)
            .flatMap(OnboardingStep.init(rawValue:)) ?? .permissions
        let persistedControlSource = defaults.string(forKey: Keys.onboardingControlSource)
            .flatMap(OnboardingControlSource.init(rawValue:))
            .flatMap { OnboardingBuildCapabilities.availableControlSources.contains($0) ? $0 : nil }
            ?? .unselected
        onboardingControlSource = persistedControlSource
        onboardingDevice = defaults.string(forKey: Keys.onboardingDevice)
            .flatMap(RemoteSetupDevice.init(rawValue:))
            ?? RemoteSetupDevice.device(for: persistedControlSource)
        onboardingVoiceTool = defaults.string(forKey: Keys.onboardingVoiceTool)
            .flatMap(OnboardingVoiceTool.init(rawValue:)) ?? .unselected
        bypassInputSourceSwitching = defaults.bool(forKey: Keys.bypassInputSourceSwitching)
        onboardingPreferredGesture = defaults.string(forKey: Keys.onboardingPreferredGesture)
            .flatMap(VoiceGestureMode.init(rawValue:))
        verifiedVoiceToolBinding = Self.decodeSetting(
            VoiceToolUserBinding.self,
            forKey: Keys.onboardingVerifiedVoiceBinding,
            from: defaults,
            corrupted: &corruptedKeys
        )
        onboardingVoiceTrigger = Self.decodeSetting(
            VoiceTriggerConfiguration.self, forKey: Keys.onboardingVoiceTrigger,
            from: defaults, corrupted: &corruptedKeys)
        stagedVoiceToolBinding = Self.decodeSetting(
            VoiceToolUserBinding.self,
            forKey: Keys.onboardingStagedVoiceBinding,
            from: defaults,
            corrupted: &corruptedKeys
        )
        let loadedProfiles = Self.decodeRemoteDeviceProfiles(from: defaults, corrupted: &corruptedKeys)
        preservedUnknownRemoteProfileObjects = loadedProfiles.preserved
        if !loadedProfiles.profiles.isEmpty {
            var profiles = loadedProfiles.profiles
            for index in profiles.indices {
                _ = Self.seedDefaultApplicationProfilesIfNeeded(in: &profiles[index])
            }
            remoteDeviceProfiles = profiles
            AppLogger.shared.write("SETTINGS loaded category=remote_profiles count=\(profiles.count)")
            let savedID = defaults.string(forKey: Keys.selectedRemoteProfileID).flatMap(UUID.init(uuidString:))
            selectedRemoteProfileID = remoteDeviceProfiles.contains(where: { $0.id == savedID })
                ? savedID
                : remoteDeviceProfiles.first?.id
            if let selectedRemoteProfileID,
               let selected = remoteDeviceProfiles.first(where: { $0.id == selectedRemoteProfileID }) {
                if let storedGain = selected.gainDB, storedGain.isFinite, (0...24).contains(storedGain) { gainDB = storedGain }
                buttonBindings = Self.defaultMappings(for: selected.model).parsedButtonBindings.merging(selected.mappings.parsedButtonBindings) {
                    _, saved in saved
                }
                buttonShortcuts = selected.mappings.parsedButtonShortcuts
                buttonShortcutDeliveryModes = selected.mappings.parsedButtonShortcutDeliveryModes
                buttonApplicationProfileIDs = selected.mappings.parsedButtonApplicationProfileIDs
                buttonURLs = selected.mappings.parsedButtonURLs
                buttonPhraseTexts = selected.mappings.parsedButtonPhraseTexts
                secondaryButtonBindings = selected.mappings.parsedSecondaryButtonBindings
                applicationButtonProfiles = selected.mappings.parsedApplicationButtonProfiles
            }
        }
        corruptedSettingKeys = corruptedKeys
        if shouldSeedSecondaryBindings { saveButtonMappings() }
    }
}
