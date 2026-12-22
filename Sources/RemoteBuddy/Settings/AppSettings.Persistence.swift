import Combine
import Foundation

struct PreservedUnknownRemoteProfile {
    let id: String
    let model: String
    let originalIndex: Int
    let rawObject: [String: Any]
}

extension AppSettings {
    static func describeEncodingError(_ error: Error) -> String {
        if let encodingError = error as? EncodingError {
            switch encodingError {
            case .invalidValue: return "EncodingError.invalidValue"
            @unknown default: return "EncodingError"
            }
        }
        return String(describing: type(of: error))
    }

    private func persistEncodedJSON(forKey key: String, encode: () throws -> Data) {
        do {
            let data = try encode()
            defaults.set(data, forKey: key)
            clearPersistenceFailure(forKey: key)
        } catch {
            AppLogger.shared.write("SETTINGS ERROR save failed for \(key): \(Self.describeEncodingError(error))")
            recordPersistenceFailure(forKey: key)
        }
    }

    func encodeAndSave<T: Encodable>(_ value: T, forKey key: String) {
        persistEncodedJSON(forKey: key) {
            try JSONEncoder().encode(value)
        }
    }

    static func decodeRemoteDeviceProfiles(
        from defaults: UserDefaults,
        corrupted: inout [String]
    ) -> (profiles: [RemoteDeviceProfile], preserved: [PreservedUnknownRemoteProfile]) {
        guard let data = defaults.data(forKey: Keys.remoteDeviceProfiles) else {
            return ([], [])
        }
        let decoder = JSONDecoder()
        let initialError: Error
        do {
            return (try decoder.decode([RemoteDeviceProfile].self, from: data), [])
        } catch {
            initialError = error
        }
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            defaults.removeObject(forKey: Keys.remoteDeviceProfiles)
            corrupted.append(Keys.remoteDeviceProfiles)
            AppLogger.shared.write(
                "SETTINGS decode_failed category=\(diagnosticSettingCategory(Keys.remoteDeviceProfiles)) " +
                "bytes=\(data.count) reason=\(diagnosticDecodeReason(initialError))"
            )
            return ([], [])
        }
        var decodedProfiles: [RemoteDeviceProfile] = []
        var candidatePreserved: [PreservedUnknownRemoteProfile] = []
        var droppedCount = 0
        for (index, element) in rawArray.enumerated() {
            if JSONSerialization.isValidJSONObject(element),
               let elementData = try? JSONSerialization.data(withJSONObject: element),
               let profile = try? decoder.decode(RemoteDeviceProfile.self, from: elementData) {
                decodedProfiles.append(profile)
            } else if let dict = element as? [String: Any],
                      let rawID = dict["id"] as? String, !rawID.isEmpty,
                      let rawModel = dict["model"] as? String, !rawModel.isEmpty {
                candidatePreserved.append(
                    PreservedUnknownRemoteProfile(
                        id: rawID.lowercased(),
                        model: rawModel,
                        originalIndex: index,
                        rawObject: dict
                    )
                )
            } else {
                droppedCount += 1
            }
        }
        let knownIDs = Set(decodedProfiles.map { $0.id.uuidString.lowercased() })
        var seenPreservedIDs = Set<String>()
        var preserved: [PreservedUnknownRemoteProfile] = []
        for entry in candidatePreserved {
            if knownIDs.contains(entry.id) || !seenPreservedIDs.insert(entry.id).inserted {
                droppedCount += 1
                continue
            }
            preserved.append(entry)
        }
        if decodedProfiles.isEmpty && preserved.isEmpty && !rawArray.isEmpty {
            defaults.removeObject(forKey: Keys.remoteDeviceProfiles)
            corrupted.append(Keys.remoteDeviceProfiles)
            AppLogger.shared.write(
                "SETTINGS decode_failed category=\(diagnosticSettingCategory(Keys.remoteDeviceProfiles)) " +
                "bytes=\(data.count) reason=\(diagnosticDecodeReason(initialError))"
            )
            return ([], [])
        }
        if !preserved.isEmpty || droppedCount > 0 {
            let models = Set(preserved.map(\.model)).sorted()
            let modelsField = models.isEmpty ? "none" : models.joined(separator: ",")
            AppLogger.shared.write(
                "SETTINGS preserved_unknown_remote_profiles decoded=\(decodedProfiles.count) " +
                "preserved=\(preserved.count) dropped=\(droppedCount) " +
                "reason=\(diagnosticDecodeReason(initialError)) models=\(modelsField)"
            )
        }
        return (decodedProfiles, preserved)
    }

    func saveRemoteDeviceProfiles() {
        if isEditingMappings {
            profilesNeedPersistence = true
            return
        }
        if !preservedUnknownRemoteProfileObjects.isEmpty {
            let knownIDs = Set(remoteDeviceProfiles.map { $0.id.uuidString.lowercased() })
            preservedUnknownRemoteProfileObjects.removeAll { knownIDs.contains($0.id) }
        }
        if preservedUnknownRemoteProfileObjects.isEmpty {
            encodeAndSave(remoteDeviceProfiles, forKey: Keys.remoteDeviceProfiles)
            return
        }
        persistEncodedJSON(forKey: Keys.remoteDeviceProfiles) {
            let encodedKnown = try JSONEncoder().encode(remoteDeviceProfiles)
            guard var combined = try JSONSerialization.jsonObject(with: encodedKnown) as? [Any] else {
                throw CocoaError(.coderReadCorrupt)
            }
            for entry in preservedUnknownRemoteProfileObjects.sorted(by: { $0.originalIndex < $1.originalIndex }) {
                combined.insert(entry.rawObject, at: min(entry.originalIndex, combined.count))
            }
            return try JSONSerialization.data(withJSONObject: combined)
        }
    }

    func saveButtonMappings() {
        let mappings = RemoteDeviceMappings(
            buttonBindings: buttonBindings,
            buttonShortcuts: buttonShortcuts,
            buttonShortcutDeliveryModes: buttonShortcutDeliveryModes,
            buttonApplicationProfileIDs: buttonApplicationProfileIDs,
            buttonURLs: buttonURLs,
            buttonPhraseTexts: buttonPhraseTexts,
            secondaryButtonBindings: secondaryButtonBindings,
            applicationButtonProfiles: applicationButtonProfiles
        )
        if let selectedRemoteProfileID,
           let index = remoteDeviceProfiles.firstIndex(where: { $0.id == selectedRemoteProfileID }) {
            if remoteDeviceProfiles[index].mappings != mappings {
                remoteDeviceProfiles[index].mappings = mappings
            }
        } else {
            encodeAndSave(mappings, forKey: Keys.buttonMappings)
        }
    }

    func saveCustomApplicationProfiles() {
        encodeAndSave(customApplicationProfiles, forKey: Keys.customApplicationProfiles)
    }

    func saveCatalogApplicationIntegrations() {
        encodeAndSave(catalogApplicationIntegrations, forKey: Keys.catalogApplicationIntegrations)
    }

    func saveCustomApplicationIntegrations() {
        encodeAndSave(customApplicationIntegrations, forKey: Keys.customApplicationIntegrations)
    }
}
