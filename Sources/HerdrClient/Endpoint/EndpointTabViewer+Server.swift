import Domain
import Foundation
import TerminalBackend

// What the server says to a viewer, and what the viewer asks of it: the tab, its size, which pane is alone or has focus, and
// whether a person is looking. Only a viewer someone is looking at asks anything that would put it in front.
extension EndpointTabViewer {
    func receive(_ message: EndpointServerMessage) async {
        switch message {
        case .control(let kind, let data):
            took(control: kind, data: data)
        case .surface(let surface):
            markDirty(state.take(surface))
            if surface.panes.contains(where: { pane in subscribers.values.contains { $0.pane == pane.paneID } }) {
                ownLayout = (EndpointGrid(cols: surface.frame.width, rows: surface.frame.height), state.panes)
            }
            await closeMissingPanes()
            reconsider()
        case .patch(let patch):
            if let touched = state.take(patch) {
                markDirty(touched)
            } else {
                Task { await self.askForFullSurface() }
            }
        case .clipboard(let base64):
            if let data = Data(base64Encoded: base64) { deliverClipboard(data) }
        case .shutdown:
            for id in subscribers.keys where subscribers[id]?.closed == nil {
                subscribers[id]?.closed = .serverShuttingDown
            }
            markDirty(Set(subscribers.values.map(\.pane)))
        default:
            break
        }
    }

    /// The first snapshot means requests can be made. A later one that says this client shows another tab, as when the app moved
    /// herdr's active tab through the API, means the tab has to be asked for again, by `askWhatIsWanted` and only while someone
    /// looks at it: `tab.focus` on this lane moves herdr's active tab too, which the app follows, so a viewer kept for a hidden tab
    /// asking for its own would take a person straight back to the tab they left.
    private func took(control kind: String, data: String) {
        guard kind == EndpointKinds.snapshot else { return }
        guard hasSnapshot else {
            hasSnapshot = true
            for waiter in snapshotWaiters { waiter.resume() }
            snapshotWaiters = []
            reconsider()
            return
        }
        let snapshot = try? JSONDecoder().decode(EndpointSnapshotHead.self, from: Data(data.utf8))
        guard asked.tabFocused, let shown = snapshot?.focusedTabID, shown != tab.rawValue else { return }
        asked.tabFocused = false
        reconsider()
    }

    private func isAloneInTab() async -> Bool {
        guard let pane = subscribers.values.first?.pane,
              case .inTab(_, let count) = await context.whereabouts(PaneID(pane)) else { return false }
        return count <= 1
    }

    /// The panes shown, and the grid each one's view has.
    func wants() -> [String: EndpointGrid] {
        var wants: [String: EndpointGrid] = [:]
        for subscriber in subscribers.values where subscriber.isShown {
            wants[subscriber.pane] = subscriber.grid
        }
        return wants
    }

    private func showTab(_ session: EndpointSession) async {
        guard !asked.tabFocusing else { return }
        asked.tabFocusing = true
        defer { asked.tabFocusing = false }
        do {
            _ = try await session.request("tab.focus", params: ["tab_id": .string(tab.rawValue)])
            asked.tabFocused = true
        } catch {
            // A tab that is gone: its panes find out from the surface and the session.
        }
    }

    private func askForFullSurface() async {
        _ = try? await session?.request("client_shell.surface.set", params: ["active": .bool(true)])
    }

    /// A copy goes to one terminal of this device, the one being looked at if there is one.
    private func deliverClipboard(_ data: Data) {
        let target = subscribers.first { $0.value.presence.isLookedAt } ?? subscribers.first
        guard let id = target?.key else { return }
        subscribers[id]?.clipboard.append(data)
        wakeSubscriber(id)
    }

    /// A pane that is no longer on the surface was closed, or moved to another tab, or is behind a zoom. The session says which.
    private func closeMissingPanes() async {
        guard asked.tabFocused else { return }
        for (id, subscriber) in subscribers where subscriber.closed == nil && state.panes[subscriber.pane] == nil {
            switch await context.whereabouts(PaneID(subscriber.pane)) {
            case .inTab(let tab, _) where tab == self.tab:
                // Behind a zoom, or the session has not heard yet. The next surface asks again.
                continue
            case .inTab:
                // Moved to another tab: an end the pane comes back from, through that tab's viewer.
                subscribers[id]?.closed = .other("the pane moved to another tab")
                wakeSubscriber(id)
            case .gone:
                subscribers[id]?.closed = .terminalNotFound
                wakeSubscriber(id)
            }
        }
    }

    /// Looks again at what to ask the server, soon and once for a burst of changes.
    func reconsider() {
        guard !asked.reconsidering else { return }
        asked.reconsidering = true
        Task {
            await self.askWhatIsWanted()
        }
    }

    private func askWhatIsWanted() async {
        asked.reconsidering = false
        guard let session, hasSnapshot, failure == nil else { return }
        let lookedAt = subscribers.values.contains { $0.presence.isLookedAt }
        if asked.focused != lookedAt {
            if lookedAt { asked.lookedAtEpoch += 1 }
            asked.focused = lookedAt
            // herdr's own client says whether its terminal has focus; finishes where nobody looks stay `done`.
            try? await session.send(.focus(lookedAt))
        }
        await tellColors(session)
        guard lookedAt else { return }
        if !asked.tabFocused { await showTab(session) }
        guard asked.tabFocused else { return }
        await askForSize(session)
        await askForLayout(session)
    }

    /// The colours the panes are drawn in, as herdr's own client reports its terminal's: herdr answers a program's OSC 10, 11, 4
    /// and `?996n` from them while this client is in front, and keeps them for when it is.
    private func tellColors(_ session: EndpointSession) async {
        guard let colors = subscribers.values.lazy.compactMap(\.presence.colors).first, colors != asked.colors else {
            return
        }
        asked.colors = colors
        for update in Self.themeUpdates(colors) { try? await session.send(.hostTheme(update)) }
    }

    static func themeUpdates(_ colors: TerminalColors) -> [EndpointThemeUpdate] {
        func color(_ rgb: UInt32, index: Int = 0) -> EndpointPaletteColor {
            EndpointPaletteColor(
                index: UInt8(truncatingIfNeeded: index), red: UInt8(truncatingIfNeeded: rgb >> 16),
                green: UInt8(truncatingIfNeeded: rgb >> 8), blue: UInt8(truncatingIfNeeded: rgb)
            )
        }
        let foreground = color(colors.foreground)
        let background = color(colors.background)
        return [
            .defaultForeground(red: foreground.red, green: foreground.green, blue: foreground.blue),
            .defaultBackground(red: background.red, green: background.green, blue: background.blue),
            .palette(colors.palette.prefix(256).enumerated().map { color($1, index: $0) }),
            .appearance(dark: colors.isDark)
        ]
    }

    private func askForSize(_ session: EndpointSession) async {
        // From the last surface that showed this tab: one of another tab, which herdr may have shown this client meanwhile, says
        // nothing of how this one is laid out.
        let alone = await isAloneInTab()
        let inLayout = subscribers.values.contains { $0.isShown && $0.presence.showsWholeTab }
        guard let target = EndpointSizing.surface(
            for: wants(), current: ownLayout, aloneInTab: alone, inLayout: inLayout
        ), target != asked.size else { return }
        let now = ContinuousClock.now
        asked.resizes = asked.resizes.filter { now - $0 < .seconds(2) }
        // Rounding in herdr's layout could make two sizes chase each other. A few tries, then the closest one stays.
        guard asked.resizes.count < 8 else { return }
        asked.resizes.append(now)
        let count = wants().count
        EndpointLog.log.debug(
            "tab \(self.tab.rawValue, privacy: .public): size \(target.cols)x\(target.rows) for \(count) panes"
        )
        asked.size = target
        try? await session.send(.resize(cols: target.cols, rows: target.rows, cellWidth: 0, cellHeight: 0))
    }

    /// A device that shows one pane at a time has herdr show it alone; one that shows the tab's layout has the whole tab. The
    /// keyboard's pane has herdr's focus, which is where its cursor is drawn.
    ///
    /// Zoom and focus are the tab's, shared by every client showing it. So a wish is asked once for each time this device takes
    /// the tab over (looked at again, another pane chosen, another way of showing it), not again whenever the surface changes:
    /// two devices looked at together would otherwise zoom and unzoom each other for ever. It counts as asked once it was.
    private func askForLayout(_ session: EndpointSession) async {
        let visible = subscribers.values.filter(\.presence.isVisible)
        guard let selected = visible.first(where: \.presence.isSelected) ?? visible.first else { return }
        let whole = visible.contains { $0.presence.showsWholeTab }
        let wish = "\(asked.lookedAtEpoch) \(whole) \(selected.pane)"
        guard wish != asked.layoutWish, !asked.layoutInFlight else { return }
        guard case .inTab(let tab, let count) = await context.whereabouts(PaneID(selected.pane)), tab == self.tab,
              state.frame != nil else { return }
        asked.layoutInFlight = true
        defer { asked.layoutInFlight = false }
        let shown = state.paneOrder
        let focused = state.panes.values.first(where: \.focused)?.paneID
        let pane: [String: EndpointJSON] = ["pane_id": .string(selected.pane)]
        do {
            if !whole, count > 1, shown != [selected.pane] {
                _ = try await session.request("pane.focus", params: pane)
                _ = try await session.request("pane.zoom", params: pane.merging(["mode": .string("on")]) { $1 })
            } else if whole, count > 1, shown.count == 1, let alone = shown.first {
                _ = try await session.request("pane.zoom", params: ["pane_id": .string(alone), "mode": .string("off")])
            } else if focused != selected.pane, shown.contains(selected.pane) {
                _ = try await session.request("pane.focus", params: pane)
            }
            asked.layoutWish = wish
        } catch {
            // Asked again at the next change.
        }
    }
}
