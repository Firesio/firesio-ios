@testable import FiresioCore
import Foundation
import Testing

/// Stands in for `UIApplication`: an Objective-C class with a class property named `sharedApplication`.
private final class FakeApplication: NSObject, @unchecked Sendable {
    @objc static let sharedApplication = FakeApplication()
}

@Suite("FiresioApplication")
struct ApplicationLookupTests {
    @Test("the way FiresioApplication.shared finds the application: the class property by name")
    func lookupByName() {
        #expect(FiresioApplication.sharedInstance(of: FakeApplication.self) === FakeApplication.sharedApplication)
    }

    @Test("a class with no such property gives nil (asking key-value coding blindly would raise)")
    func unknownProperty() {
        #expect(FiresioApplication.sharedInstance(of: NSObject.self) == nil)
        #expect(FiresioApplication.sharedInstance(of: FakeApplication.self, property: "noSuchApplication") == nil)
    }

    @Test("a test process is not an app extension")
    func notAnExtension() {
        #expect(FiresioApplication.isAppExtension == false)
    }
}
