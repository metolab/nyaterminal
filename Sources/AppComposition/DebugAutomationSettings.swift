#if DEBUG
import Foundation

/// Settings on a Mac, page by page, as a person goes through them.
extension AutomationRun {
    /// The sidebar stays where it is whichever page is beside it, a machine's own page included: a toolbar item on the list pages
    /// alone once made the toolbar taller there, so the sidebar moved, and squeezed the plus. Each page shows what it should: the
    /// add controls at their full size under the lists, and the icon and the name on About.
    func settingsScenario() async throws {
        graph.showSettings()
        try await wait("the Settings window") { self.graph.frameRecorder.frames["settings.row.machines"] != nil }
        try await settle()
        var rowTops: [String: CGFloat] = [:]
        var heights: [String: String] = [:]
        for page in SettingsPage.allCases {
            graph.automationSettingsPage = page
            try await settle(.milliseconds(800))
            rowTops[page.rawValue] = try sidebarTop(on: page.rawValue)
            heights[page.rawValue] = layout()
            try await requireShown(on: page)
            try await shoot("mac-40-settings-\(page.rawValue)")
        }
        let host = try unwrap(graph.catalog.hosts.first, "a machine")
        graph.automationSettingsPage = .machines
        graph.settings.route = .host(host.id)
        try await settle(.seconds(2))
        rowTops["a machine's page"] = try sidebarTop(on: "a machine's page")
        heights["a machine's page"] = layout()
        let key = try unwrap(graph.keys.keys.first, "a key")
        graph.automationSettingsPage = .keys
        graph.settings.route = .key(key.id)
        try await settle(.seconds(2))
        rowTops["a key's page"] = try sidebarTop(on: "a key's page")
        heights["a key's page"] = layout()
        graph.settings.route = nil
        try await settle(.seconds(2))
        rowTops["back on keys"] = try sidebarTop(on: "back on keys")
        heights["back on keys"] = layout()
        try require(Set(rowTops.values).count == 1, "the sidebar stays put from page to page (\(rowTops))")
        try require(Set(heights.values).count == 1, "the window keeps its size from page to page (\(heights))")
        graph.settings.route = nil
    }

    /// From the top of the window's content, which stays where it is when the window changes height: AppKit's window coordinates
    /// start at the bottom.
    private func sidebarTop(on page: String) throws -> CGFloat {
        let frames = graph.frameRecorder.frames
        let row = try unwrap(frames["settings.row.machines"], "the sidebar's first row on \(page)")
        let root = try unwrap(frames["settings.root"], "the Settings window's content")
        return root.maxY - row.maxY
    }

    private func layout() -> String {
        let frames = graph.frameRecorder.frames
        return frames["settings.root"].map { "\($0.size)" } ?? "-"
    }

    private func requireShown(on page: SettingsPage) async throws {
        let frames = graph.frameRecorder.frames
        let expected: [String] = switch page {
        case .machines: ["hosts.add"]
        case .keys: ["keys.add"]
        case .about: ["about.icon", "about.name"]
        default: []
        }
        for name in expected {
            let frame = try unwrap(frames[name], "\(name) on \(page.rawValue)")
            try require(frame.width >= 40 && frame.height >= 20, "\(name) at its full size (\(frame.size))")
        }
    }
}
#endif
