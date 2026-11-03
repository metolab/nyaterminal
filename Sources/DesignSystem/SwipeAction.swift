import SwiftUI

/// A red swipe button whose action does not itself remove the row.
///
/// SwiftUI treats `role: .destructive` in `swipeActions` as "this row is going", and removes it from the collection view at once. Every
/// delete here asks first, or is answered later by a server, so the data still has the row. UIKit then throws "invalid number of items
/// in section". Tinted red it looks the same and promises nothing: the row goes when the list says so.
public struct DestructiveSwipeButton: View {
    private let title: String
    private let identifier: String
    private let action: () -> Void

    public init(_ title: String, identifier: String, action: @escaping () -> Void) {
        self.title = title
        self.identifier = identifier
        self.action = action
    }

    public var body: some View {
        Button(action: action) { Text(verbatim: title) }
            .tint(Palette.failure)
            .accessibilityIdentifier(identifier)
    }
}
