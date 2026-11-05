import FeatureTerminal
import FeatureWorkspace
import Foundation
import Observation

/// One setting that follows the account, as a property list value.
struct SyncedValue {
    let key: String
    let read: @MainActor () -> Any?
    let write: @MainActor (Any) -> Void

    /// A setting kept in user defaults, as `@AppStorage` keeps them.
    static func defaults(_ key: String) -> SyncedValue {
        SyncedValue(
            key: key,
            read: { UserDefaults.standard.object(forKey: key) },
            write: { UserDefaults.standard.set($0, forKey: key) }
        )
    }
}

/// Settings that follow the account, through iCloud key-value storage: how the sidebar looks, what Option does and whether to ask
/// before a paste, the terminal's fonts, and whether keys and passwords sync. What only fits one screen, a font size or a column's width, stays.
///
/// The latest change wins, wherever it was made. On starting, what the account has wins over this device's. Nothing goes up
/// until a person changes it: a new device has not downloaded the account's values yet, and its defaults must not replace them.
@MainActor
final class SyncedPreferences {
    private let values: [SyncedValue]
    private let store: NSUbiquitousKeyValueStore
    /// What each setting was when last sent or received, so that a change from iCloud is not sent back.
    private var lastSeen: [String: Any] = [:]
    private var observers: [any NSObjectProtocol] = []
    private var running = false

    init(values: [SyncedValue], store: NSUbiquitousKeyValueStore = .default) {
        self.values = values
        self.store = store
    }

    static func standard(terminal: TerminalPreferences) -> SyncedPreferences {
        let sidebar = [SidebarSettingKeys.detail, SidebarSettingKeys.status, SidebarSettingKeys.font]
            + [SidebarSettingKeys.connectionWords]
        let optionKey = SyncedValue(
            key: "terminal.optionKey",
            read: { terminal.optionKey.rawValue },
            write: { value in
                guard let policy = (value as? String).flatMap(OptionKeyPolicy.init(rawValue:)) else { return }
                terminal.optionKey = policy
            }
        )
        let paste = SyncedValue(
            key: "terminal.warnsOnMultilinePaste",
            read: { terminal.warnsOnMultilinePaste },
            write: { value in if let warns = value as? Bool { terminal.warnsOnMultilinePaste = warns } }
        )
        let copy = SyncedValue(
            key: "terminal.copiesOnSelect",
            read: { terminal.copiesOnSelect },
            write: { value in if let copies = value as? Bool { terminal.copiesOnSelect = copies } }
        )
        let font = SyncedValue(
            key: "terminal.font",
            read: { terminal.font.rawValue },
            write: { value in
                guard let font = (value as? String).flatMap(TerminalFont.init(rawValue:)) else { return }
                terminal.font = font
            }
        )
        let cjkFont = SyncedValue(
            key: "terminal.cjkFont",
            read: { terminal.cjkFont.rawValue },
            write: { value in
                guard let font = (value as? String).flatMap(TerminalCJKFont.init(rawValue:)) else { return }
                terminal.cjkFont = font
            }
        )
        return SyncedPreferences(values: sidebar.map(SyncedValue.defaults) + [optionKey, paste, copy, font, cjkFont])
    }

    func start() {
        guard !running else { return }
        running = true
        store.synchronize()
        for value in values {
            if let remote = store.object(forKey: value.key) {
                receive(remote, for: value)
            } else {
                lastSeen[value.key] = value.read()
            }
        }
        observe()
        track()
    }

    /// Asks the key-value store to exchange what it has now, rather than when the system next gets to it.
    func synchronize() {
        guard running else { return }
        localMayHaveChanged()
        store.synchronize()
    }

    func stop() {
        running = false
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: .main
        ) { [weak self] note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            MainActor.assumeIsolated { self?.received(keys: keys) }
        })
        // `@AppStorage` writes say nothing else.
        let defaults = UserDefaults.didChangeNotification
        observers.append(center.addObserver(forName: defaults, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.localMayHaveChanged() }
        })
    }

    /// Settings in observable models say they changed through observation.
    private func track() {
        guard running else { return }
        withObservationTracking {
            for value in values { _ = value.read() }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.localMayHaveChanged()
                self?.track()
            }
        }
    }

    private func received(keys: [String]) {
        guard running else { return }
        for value in values where keys.contains(value.key) {
            if let remote = store.object(forKey: value.key) { receive(remote, for: value) }
        }
    }

    private func receive(_ remote: Any, for value: SyncedValue) {
        lastSeen[value.key] = remote
        if !Self.same(value.read(), remote) { value.write(remote) }
    }

    private func localMayHaveChanged() {
        guard running else { return }
        for value in values {
            let current = value.read()
            guard !Self.same(current, lastSeen[value.key]) else { continue }
            lastSeen[value.key] = current
            if let current { store.set(current, forKey: value.key) } else { store.removeObject(forKey: value.key) }
        }
    }

    private static func same(_ left: Any?, _ right: Any?) -> Bool {
        switch (left, right) {
        case (nil, nil): true
        case (let left?, let right?): (left as AnyObject).isEqual(right)
        default: false
        }
    }
}
