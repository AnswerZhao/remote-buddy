import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

extension KeyboardInjector {
    private static let sensitiveAccessibilityTerms: [String] = [
        "password", "passcode", "secret", "api key", "apikey", "token", "credit card",
        "密码", "口令", "密钥", "令牌", "银行卡", "借记卡", "信用卡",
    ]

    private static let integratedScanLeafRoles: Set<String> = [
        "AXStaticText", "AXImage", "AXListMarker", "AXButton", "AXPopUpButton",
        "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton", "AXSlider",
        "AXProgressIndicator",
    ]

    private static let applicationWindowAttributeKeys: [String] = [
        kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute,
    ]

    private static let semanticTextAttributeKeys: [String] = [
        kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXHelpAttribute, kAXPlaceholderValueAttribute,
    ]

    static func containsSensitiveAccessibilityTerms(_ value: String) -> Bool {
        let value = value.lowercased()
        return sensitiveAccessibilityTerms.contains(where: value.contains)
    }

    static func applicationWindows(_ applicationElement: AXUIElement) -> [AXUIElement] {
        let attributes = AccessibilityMessaging.attributes(
            applicationElement,
            keys: applicationWindowAttributeKeys
        )
        var candidates: [AXUIElement] = []
        if let focused = axElementValue(attributes[kAXFocusedWindowAttribute]) {
            candidates.append(focused)
        }
        if let main = axElementValue(attributes[kAXMainWindowAttribute]) {
            candidates.append(main)
        }
        if let list = attributes[kAXWindowsAttribute] as? [AXUIElement] {
            candidates.append(contentsOf: list)
        }
        var windows: [AXUIElement] = []
        windows.reserveCapacity(candidates.count)
        for window in candidates {
            if !windows.contains(where: { CFEqual($0, window) }) {
                windows.append(window)
            }
        }
        return windows
    }

    private static func axElementValue(_ raw: Any?) -> AXUIElement? {
        guard let value = raw else { return nil }
        let cfValue = value as CFTypeRef
        guard CFGetTypeID(cfValue) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(cfValue, to: AXUIElement.self)
    }

    /// Roles whose children only decorate a control or render message content.
    /// Integrated composers are editing controls, never descendants of these leaves.
    static func isIntegratedScanLeaf(_ role: String) -> Bool {
        integratedScanLeafRoles.contains(role)
    }

    static func accessibilityTextCandidates(
        in window: AXUIElement, integration: ApplicationIntegration? = nil,
        didScan: ((Int, Bool) -> Void)? = nil
    ) -> [(element: AXUIElement, snapshot: AccessibilityTextCandidate)] {
        struct PendingElement {
            let element: AXUIElement
            let role: String
            let frame: CGRect?
            let context: String
            let ancestorRoles: [String]
            let selectedContext: Bool
        }
        let contextKeys = [kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                           kAXHelpAttribute, kAXPlaceholderValueAttribute]
        let windowFrame = axFrame(window)
        var stack = [PendingElement(element: window, role: axString(window, attribute: kAXRoleAttribute),
            frame: windowFrame, context: "", ancestorRoles: [], selectedContext: false)]
        var visitedElements: [CFHashCode: [AXUIElement]] = [CFHash(window): [window]]
        var budget = AccessibilityTraversalBudget(maximumNodes: maximumAccessibilityTraversalCount)
        var candidates: [(element: AXUIElement, snapshot: AccessibilityTextCandidate)] = []
        var scannedNodes = 0
        var truncated = false
        defer { didScan?(scannedNodes, truncated || !stack.isEmpty) }
        guard budget.admitNode() else { return [] }
        while !stack.isEmpty, budget.hasTimeRemaining {
            let current = stack.removeLast()
            scannedNodes += 1
            let isEditor = current.role == "AXTextArea" || current.role == "AXTextField"
                || (integration == nil && current.role == "AXComboBox")
            let keys = contextKeys + [kAXSelectedAttribute] + (isEditor
                ? [kAXSubroleAttribute, "AXProtectedContent", kAXEnabledAttribute, kAXFocusedAttribute]
                    + (integration == nil ? [kAXRoleDescriptionAttribute] : [])
                : []) +
                (isEditor ? [] : accessibilityChildAttributes)
            let attributes = accessibilityScanAttributes(current.element, keys: keys, hasTimeRemaining: { budget.hasTimeRemaining })
            let ownContext = contextKeys.compactMap { attributes[$0] as? String }
                .filter { !$0.isEmpty }.joined(separator: " ")
            let combinedContext = [current.context, ownContext].filter { !$0.isEmpty }.joined(separator: " ")
            let selectedContext = current.selectedContext || (attributes[kAXSelectedAttribute] as? Bool ?? false)
            if isEditor {
                candidates.append((current.element,
                    accessibilityTextMetadata(role: current.role, frame: current.frame, context: combinedContext,
                        ancestorRoles: current.ancestorRoles,
                        includeRoleDescription: integration == nil,
                        selectedContext: selectedContext,
                        hasWorkBuddyComposerControls: integration == .workBuddy && current.role == "AXTextArea" &&
                            workBuddyComposerControlsSurround(current.element),
                        read: { attributes[$0] })))
                // Rich editors expose their document contents as children. Other
                // candidate editors remain reachable through their layout parents.
                continue
            }
            let childContext = String(combinedContext.suffix(512))
            let nextAncestorRoles = current.role.isEmpty
                ? current.ancestorRoles
                : Array(([current.role] + current.ancestorRoles).prefix(6))
            var children: [(node: PendingElement, priority: Int)] = []
            for attribute in accessibilityChildAttributes {
                guard budget.hasTimeRemaining else { truncated = true; break }
                for child in attributes[attribute] as? [AXUIElement] ?? [] {
                    let hash = CFHash(child)
                    if visitedElements[hash]?.contains(where: { CFEqual($0, child) }) == true { continue }
                    var role = ""
                    var frame: CGRect?
                    let hasRemainingTime = { budget.hasTimeRemaining }
                    guard let priority = accessibilityChildPriority(role: {
                        let metadata = accessibilityScanAttributes(child,
                            keys: [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute],
                            hasTimeRemaining: hasRemainingTime)
                        role = metadata[kAXRoleAttribute] as? String ?? ""
                        frame = accessibilityFrame(read: { metadata[$0] })
                        return role
                    }, frame: { frame }, windowFrame: windowFrame, budget: &budget)
                    else { truncated = true; break }
                    visitedElements[hash, default: []].append(child)
                    if isIntegratedScanLeaf(role) { continue }
                    children.append((PendingElement(element: child, role: role, frame: frame,
                        context: childContext, ancestorRoles: nextAncestorRoles, selectedContext: selectedContext), priority))
                }
            }
            children.sort { $0.priority < $1.priority }
            stack.append(contentsOf: children.map(\.node))
        }
        return candidates
    }

    static func accessibilityScanAttributes(
        _ element: AXUIElement,
        keys: [String],
        hasTimeRemaining: () -> Bool,
        batchQuery: (AXUIElement, [String]) -> (attributes: [String: Any], error: AXError) = AccessibilityMessaging.attributesWithError,
        singleQuery: (AXUIElement, String) -> CFTypeRef? = { axAttribute($0, attribute: $1) }
    ) -> [String: Any] {
        guard hasTimeRemaining() else { return [:] }
        let batch = batchQuery(element, keys)
        if batch.error == .success {
            return batch.attributes
        }
        guard AccessibilityMessaging.shouldFallbackToSingleAttributeReads(after: batch.error) else {
            return [:]
        }
        // Some native controls do not implement the batch API. Preserve coverage
        // through the same public metadata keys while respecting the traversal deadline.
        var resolved: [String: Any] = [:]
        for key in keys {
            guard hasTimeRemaining() else { break }
            if let value = singleQuery(element, key) {
                resolved[key] = value
            }
        }
        return resolved
    }

    /// Metadata-only reader for application integration scans. There
    /// is deliberately no text value, text selection, or write operation here.
    static func accessibilityTextMetadata(role: String, frame: CGRect?, context: String,
                                          ancestorRoles: [String] = [],
                                          includeRoleDescription: Bool = false,
                                          selectedContext: Bool, hasWorkBuddyComposerControls: Bool = false,
                                          read: (String) -> Any?) -> AccessibilityTextCandidate {
        AccessibilityTextCandidate(role: role,
            subrole: read(kAXSubroleAttribute) as? String ?? "",
            roleDescription: includeRoleDescription ? (read(kAXRoleDescriptionAttribute) as? String ?? "") : "",
            protectedContent: read("AXProtectedContent") as? Bool ?? false,
            identifier: read(kAXIdentifierAttribute) as? String ?? "",
            title: read(kAXTitleAttribute) as? String ?? "",
            description: read(kAXDescriptionAttribute) as? String ?? "",
            help: read(kAXHelpAttribute) as? String ?? "",
            placeholder: read(kAXPlaceholderValueAttribute) as? String ?? "",
            context: context, ancestorRoles: ancestorRoles, frame: frame,
            enabled: read(kAXEnabledAttribute) as? Bool ?? true,
            focused: read(kAXFocusedAttribute) as? Bool ?? false, selectedContext: selectedContext,
            hasWorkBuddyComposerControls: hasWorkBuddyComposerControls)
    }

    static func accessibilityChildPriority(role: () -> String, frame: () -> CGRect?,
                                           windowFrame: CGRect?, budget: inout AccessibilityTraversalBudget) -> Int? {
        guard budget.admitNode() else { return nil }
        let roleValue = role()
        guard budget.hasTimeRemaining else { return nil }
        return accessibilityTraversalPriority(role: roleValue, frame: frame(), windowFrame: windowFrame)
    }

    static func accessibilityTraversalPriority(
        role: String,
        frame: CGRect?,
        windowFrame: CGRect?
    ) -> Int {
        var priority = role == "AXTextArea" || role == "AXTextField" ? 1_000_000 : 0
        guard let frame, let windowFrame, windowFrame.width > 0, windowFrame.height > 0 else {
            return priority
        }
        if frame.intersects(windowFrame) {
            priority += 100_000
        }
        let verticalPosition = (frame.midY - windowFrame.minY) / windowFrame.height
        priority += Int(max(0, min(1, verticalPosition)) * 10_000)
        return priority
    }

    static func focusAccessibilityElement(
        _ element: AXUIElement,
        applicationElement: AXUIElement,
        requiresApplicationFocusedElement: Bool = false,
        allowPress: Bool = true,
        canWriteFocus: () -> Bool = { true },
        isFocused: (() -> Bool)? = nil,
        setAttribute: (AXUIElement, CFString, CFTypeRef) -> AXError = AXUIElementSetAttributeValue,
        performAction: (AXUIElement, CFString) -> AXError = AXUIElementPerformAction
    ) -> Bool {
        let focused = isFocused ?? {
            accessibilityElementIsFocused(element, applicationElement: applicationElement,
                requiresApplicationFocusedElement: requiresApplicationFocusedElement)
        }
        if focused() { return true }
        guard canWriteFocus() else { return false }
        _ = setAttribute(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if focused() { return true }
        guard canWriteFocus() else { return false }
        _ = setAttribute(
            applicationElement,
            kAXFocusedUIElementAttribute as CFString,
            element
        )
        if focused() { return true }
        guard allowPress, canWriteFocus() else { return false }
        _ = performAction(element, kAXPressAction as CFString)
        return focused()
    }

    static func accessibilityElementIsFocused(
        _ element: AXUIElement,
        applicationElement: AXUIElement,
        requiresApplicationFocusedElement: Bool
    ) -> Bool {
        let applicationFocusedElementMatches = axElement(
            applicationElement,
            attribute: kAXFocusedUIElementAttribute
        ).map { CFEqual($0, element) }
        return accessibilityFocusIsConfirmed(
            elementFocused: axBool(element, attribute: kAXFocusedAttribute) == true,
            applicationFocusedElementMatches: applicationFocusedElementMatches,
            requiresApplicationFocusedElement: requiresApplicationFocusedElement
        )
    }

    static func accessibilityFocusIsConfirmed(
        elementFocused: Bool,
        applicationFocusedElementMatches: Bool?,
        requiresApplicationFocusedElement: Bool
    ) -> Bool {
        if requiresApplicationFocusedElement {
            return applicationFocusedElementMatches == true
        }
        return elementFocused || applicationFocusedElementMatches == true
    }

    static func axAttribute(_ element: AXUIElement, attribute: String) -> CFTypeRef? {
        AccessibilityMessaging.prepareQueries()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    static func axString(_ element: AXUIElement, attribute: String) -> String {
        axAttribute(element, attribute: attribute) as? String ?? ""
    }

    static func axBool(_ element: AXUIElement, attribute: String) -> Bool? {
        axAttribute(element, attribute: attribute) as? Bool
    }

    static func axNumberOfCharacters(_ element: AXUIElement) -> Int? {
        (axAttribute(element, attribute: kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
    }

    static func axSelectedTextRange(_ element: AXUIElement) -> CFRange? {
        guard let value = axAttribute(element, attribute: kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    static func axSelectedTextRangeIsSettable(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &settable
        ) == .success && settable.boolValue
    }

    static func axWriteSelectedTextRange(_ range: CFRange, to element: AXUIElement) -> Bool {
        var mutableRange = range
        guard let axRange = AXValueCreate(.cfRange, &mutableRange) else { return false }
        return AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            axRange
        ) == .success
    }

    static func permitsCaretMoveToEndShortcut(flags: CGEventFlags) -> Bool {
        flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]).isEmpty
    }

    @discardableResult
    static func sendMoveCaretToEndShortcut(
        hardwareFlags: @escaping () -> CGEventFlags = KeyboardHardwareModifierPolicy.current,
        eventPoster: @escaping (CGEvent) -> Bool = ShortcutEventSequence.post,
        logger: @escaping (String) -> Void = { AppLogger.shared.write($0) }
    ) -> Bool {
        let physical = hardwareFlags()
        guard permitsCaretMoveToEndShortcut(flags: physical) else {
            logger("COMPOSER CARET_MOVE skipped reason=modifiers_held flags=\(physical.rawValue)")
            return false
        }
        return ShortcutEventSequence.send(
            keyCode: 125,
            modifiers: .maskCommand,
            hardwareFlags: hardwareFlags,
            eventPoster: eventPoster,
            logger: logger
        )
    }

    /// Moves the caret to the end of a newly auto-focused composer without reading
    /// any text contents: prefers writing `kAXSelectedTextRangeAttribute` to the
    /// character count, falling back to Command+Down when the host editor ignores AX writes.
    @discardableResult
    static func moveAccessibilityCaretToEnd(
        of element: AXUIElement,
        canContinue: () -> Bool,
        postMoveToEndKey: () -> Bool = { sendMoveCaretToEndShortcut() },
        pause: () -> Void = { usleep(20_000) }
    ) -> Bool {
        moveIntegratedComposerCaretToEnd(
            readNumberOfCharacters: { axNumberOfCharacters(element) },
            readSelectedRange: { axSelectedTextRange(element) },
            isSelectedRangeSettable: { axSelectedTextRangeIsSettable(element) },
            writeSelectedRange: { axWriteSelectedTextRange($0, to: element) },
            canContinue: canContinue,
            postMoveToEndKey: postMoveToEndKey,
            pause: pause
        )
    }

    @discardableResult
    static func moveIntegratedComposerCaretToEnd(
        readNumberOfCharacters: () -> Int?,
        readSelectedRange: () -> CFRange?,
        isSelectedRangeSettable: () -> Bool,
        writeSelectedRange: (CFRange) -> Bool,
        canContinue: () -> Bool,
        postMoveToEndKey: () -> Bool,
        pause: () -> Void = { usleep(20_000) }
    ) -> Bool {
        guard canContinue() else { return false }
        if let characterCount = readNumberOfCharacters() {
            guard canContinue() else { return false }
            if characterCount <= 0 {
                return true
            }
            let current = readSelectedRange()
            guard canContinue() else { return false }
            if let current,
               current.location == characterCount,
               current.length == 0 {
                return true
            }
            let settable = isSelectedRangeSettable()
            guard canContinue() else { return false }
            if settable,
               writeSelectedRange(CFRange(location: characterCount, length: 0)) {
                guard canContinue() else { return false }
                if let updated = readSelectedRange() {
                    guard canContinue() else { return false }
                    if let verifiedCount = readNumberOfCharacters() {
                        guard canContinue() else { return false }
                        if updated.location == verifiedCount, updated.length == 0 {
                            return true
                        }
                    }
                }
            }
        }
        guard canContinue() else { return false }
        let sent = postMoveToEndKey()
        if sent { pause() }
        return sent
    }

    static func axElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        guard let value = axAttribute(element, attribute: attribute),
              CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        // Core Foundation downcasts require as!; the type ID is checked above.
        return (value as! AXUIElement)
    }

    static func axElements(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        guard let values = axAttribute(element, attribute: attribute) as? [CFTypeRef] else { return [] }
        return values.compactMap { value in
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
    }

    static func axFrame(_ element: AXUIElement) -> CGRect? {
        accessibilityFrame(read: { axAttribute(element, attribute: $0) })
    }

    static func accessibilityFrame(read: (String) -> Any?) -> CGRect? {
        guard let positionValue = read(kAXPositionAttribute),
              let sizeValue = read(kAXSizeAttribute),
              CFGetTypeID(positionValue as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue as CFTypeRef) == AXValueGetTypeID()
        else { return nil }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    static func axValueIsSettable(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    static func axSemanticText(_ element: AXUIElement) -> String {
        let attributes = AccessibilityMessaging.attributes(
            element,
            keys: semanticTextAttributeKeys
        )
        return semanticTextAttributeKeys
            .compactMap { attributes[$0] as? String }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
