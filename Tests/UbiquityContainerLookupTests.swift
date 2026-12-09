import Foundation
import XCTest
@testable import OpenLift

/// Regression: a slow `url(forUbiquityContainerIdentifier:)` on the main thread at
/// launch left the app on a black screen until iCloud answered.
final class UbiquityContainerLookupTests: XCTestCase {
    private let identifier = "iCloud.test.openlift"
    private let containerURL = URL(fileURLWithPath: "/tmp/openlift-test-ubiquity", isDirectory: true)

    override func setUp() {
        super.setUp()
        SessionExportService.resetCachedUbiquityURLForTesting()
    }

    override func tearDown() {
        SessionExportService.resetCachedUbiquityURLForTesting()
        super.tearDown()
    }

    func testMainThreadNeverResolvesSynchronouslyAndWarmsCacheInBackground() {
        let resolvedOffMain = expectation(description: "lookup runs off the main thread")
        let calls = LockedCounter()
        let url = containerURL
        let result = SessionExportService.cachedUbiquityURL(for: identifier, isMainThread: true) { _ in
            calls.increment()
            XCTAssertFalse(Thread.isMainThread)
            resolvedOffMain.fulfill()
            return url
        }
        XCTAssertNil(result, "A cold main-thread caller must not wait for iCloud.")
        wait(for: [resolvedOffMain], timeout: 5)

        let deadline = Date().addingTimeInterval(5)
        var cached: URL?
        while cached == nil, Date() < deadline {
            cached = SessionExportService.cachedUbiquityURL(for: identifier, isMainThread: true) { _ in
                XCTFail("A warmed cache must not trigger another lookup.")
                return nil
            }
            if cached == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        XCTAssertEqual(cached, url)
        XCTAssertEqual(calls.value, 1)
    }

    func testMainThreadDoesNotWaitOnSlowBackgroundLookup() {
        let release = DispatchSemaphore(value: 0)
        let started = expectation(description: "slow lookup started")
        SessionExportService.warmUbiquityURL(for: identifier) { [containerURL] _ in
            started.fulfill()
            release.wait()
            return containerURL
        }
        wait(for: [started], timeout: 5)

        let begin = Date()
        let result = SessionExportService.cachedUbiquityURL(for: identifier, isMainThread: true) { _ in
            XCTFail("Only one background lookup may run at a time.")
            return nil
        }
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 0.5)
        release.signal()

        // Let the background lookup finish so it cannot leak into the next test.
        let deadline = Date().addingTimeInterval(5)
        while SessionExportService.cachedUbiquityURL(for: identifier, isMainThread: false, resolve: { _ in nil }) == nil,
              Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testBackgroundCallerResolvesAndCachesOnlySuccess() {
        let calls = LockedCounter()
        XCTAssertNil(SessionExportService.cachedUbiquityURL(for: identifier, isMainThread: false) { _ in
            calls.increment(); return nil
        })
        let url = containerURL
        XCTAssertEqual(SessionExportService.cachedUbiquityURL(for: identifier, isMainThread: false) { _ in
            calls.increment(); return url
        }, url)
        XCTAssertEqual(SessionExportService.cachedUbiquityURL(for: identifier, isMainThread: false) { _ in
            calls.increment(); return nil
        }, url)
        XCTAssertEqual(calls.value, 2, "nil is retried; a successful lookup is cached.")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
