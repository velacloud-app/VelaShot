import Foundation

/// Named paste-pin group allowing batch visibility toggling and workspace organization.
public struct PinGroup: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var isHidden: Bool

    public init(id: UUID = UUID(), name: String, isHidden: Bool = false) {
        self.id = id
        self.name = name
        self.isHidden = isHidden
    }
}

/// Manages floating pin groups, active group routing, Solo focus mode, and Mouse-Through escape state.
public final class PinGroupStore {
    public static let defaultGroupName = "Default"

    public private(set) var groups: [PinGroup]
    public private(set) var activeGroupId: UUID
    public private(set) var items: [PinItemMetadata]
    public private(set) var soloItemId: UUID?

    /// The guaranteed fallback group ID (always the first group in `groups`).
    public var defaultGroupId: UUID {
        groups[0].id
    }

    public init(groups: [PinGroup] = [], items: [PinItemMetadata] = []) {
        let initialGroups = groups.isEmpty ? [PinGroup(name: Self.defaultGroupName)] : groups
        self.groups = initialGroups
        self.activeGroupId = initialGroups[0].id

        let validGroupIDs = Set(initialGroups.map(\.id))
        let fallbackID = initialGroups[0].id
        self.items = items.map { item in
            var normalized = item
            if !validGroupIDs.contains(normalized.groupId) {
                normalized.groupId = fallbackID
            }
            return normalized
        }
        self.soloItemId = nil
    }

    public func group(id: UUID) -> PinGroup? {
        groups.first(where: { $0.id == id })
    }

    public func pin(id: UUID) -> PinItemMetadata? {
        items.first(where: { $0.id == id })
    }

    @discardableResult
    public func createGroup(name: String) -> PinGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Group \(groups.count + 1)" : trimmed
        let group = PinGroup(name: finalName)
        groups.append(group)
        return group
    }

    @discardableResult
    public func renameGroup(id: UUID, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = groups.firstIndex(where: { $0.id == id }) else {
            return false
        }
        groups[idx].name = trimmed
        return true
    }

    /// Deletes a group and moves any remaining pins in it to the default group. Never deletes the last remaining group.
    @discardableResult
    public func deleteGroup(id: UUID) -> Bool {
        guard groups.count > 1,
              let idx = groups.firstIndex(where: { $0.id == id }) else {
            return false
        }
        groups.remove(at: idx)
        let fallbackID = groups[0].id
        for i in items.indices where items[i].groupId == id {
            items[i].groupId = fallbackID
        }
        if activeGroupId == id {
            activeGroupId = fallbackID
        }
        return true
    }

    @discardableResult
    public func switchActiveGroup(id: UUID) -> Bool {
        guard groups.contains(where: { $0.id == id }) else { return false }
        activeGroupId = id
        return true
    }

    public func addPin(_ item: PinItemMetadata) {
        var normalized = item
        if !groups.contains(where: { $0.id == normalized.groupId }) {
            normalized.groupId = activeGroupId
        }
        if let existingIdx = items.firstIndex(where: { $0.id == normalized.id }) {
            items[existingIdx] = normalized
        } else {
            items.append(normalized)
        }
    }

    @discardableResult
    public func removePin(id: UUID) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: idx)
        if soloItemId == id {
            soloItemId = nil
        }
        return true
    }

    @discardableResult
    public func updatePin(_ item: PinItemMetadata) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return false }
        var normalized = item
        if !groups.contains(where: { $0.id == normalized.groupId }) {
            normalized.groupId = items[idx].groupId
        }
        items[idx] = normalized
        return true
    }

    /// Toggles `isHidden` on the specified group.
    @discardableResult
    public func toggleGroupVisibility(id: UUID) -> Bool {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return false }
        groups[idx].isHidden.toggle()
        return true
    }

    /// Toggles Solo focus mode for `itemId`. Calling again with the same `itemId` exits Solo mode.
    @discardableResult
    public func toggleSolo(itemId: UUID) -> Bool {
        if soloItemId == itemId {
            soloItemId = nil
            return true
        }
        guard items.contains(where: { $0.id == itemId }) else { return false }
        soloItemId = itemId
        return true
    }

    /// Enables or disables Mouse-Through on the given pin.
    @discardableResult
    public func setMouseThrough(itemId: UUID, enabled: Bool) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == itemId }) else { return false }
        items[idx].isMouseThrough = enabled
        return true
    }

    /// Disables Mouse-Through on all pins (global escape hatch) and returns the affected pin IDs.
    @discardableResult
    public func disableAllMouseThrough() -> [UUID] {
        var disabled: [UUID] = []
        for i in items.indices where items[i].isMouseThrough {
            items[i].isMouseThrough = false
            disabled.append(items[i].id)
        }
        return disabled
    }

    /// Returns the IDs of all pins that should currently be shown on screen.
    public func visiblePinIDs() -> Set<UUID> {
        if let soloId = soloItemId, items.contains(where: { $0.id == soloId }) {
            return [soloId]
        }
        let hiddenGroupIDs = Set(groups.filter(\.isHidden).map(\.id))
        var result: Set<UUID> = []
        for item in items {
            if !item.isHidden && !hiddenGroupIDs.contains(item.groupId) {
                result.insert(item.id)
            }
        }
        return result
    }

    /// Returns all pins belonging to the currently active group.
    public func pinsInActiveGroup() -> [PinItemMetadata] {
        items.filter { $0.groupId == activeGroupId }
    }

    /// Returns the IDs of all pins that currently have Mouse-Through enabled.
    public func allMouseThroughPinIDs() -> [UUID] {
        items.filter(\.isMouseThrough).map(\.id)
    }
}
