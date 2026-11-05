@testable import AppComposition
import Foundation
import SwiftUI
import Testing

/// One window going to the background used to release every stream, also those of a window still on screen beside it.
@Suite struct SceneActivityTests {
    @Test func aWindowInTheBackgroundDoesNotSpeakForTheOthers() {
        var scenes = SceneActivity()
        let (front, other) = (UUID(), UUID())
        scenes.set(front, .active)
        scenes.set(other, .active)
        scenes.set(other, .background)
        #expect(scenes.anyVisible)
        #expect(!scenes.allInBackground)
        #expect(scenes.anyDetailInFront)
        scenes.set(front, covered: true)
        #expect(!scenes.anyDetailInFront, "a sheet is over what it shows")
        scenes.set(front, covered: false)
        scenes.set(front, .inactive)
        #expect(scenes.anyVisible, "a window without focus is still on screen")
        #expect(!scenes.anyDetailInFront, "but nobody is looking at it")
        scenes.set(front, .background)
        #expect(!scenes.anyVisible)
        #expect(scenes.allInBackground)
        scenes.set(front, nil)
        scenes.set(other, nil)
        #expect(!scenes.allInBackground, "no window at all is not the background")
    }
}
