//
//  EventManagerTests.swift
//  MeetingBar
//
//  Created by Andrii Leitsius on 12.05.2025.
//  Copyright © 2025 Andrii Leitsius. All rights reserved.
//
import Combine
@testable import MeetingBar
import XCTest
import Defaults

@MainActor
class EventManagerTests: BaseTestCase {
    private var cancellables = Set<AnyCancellable>()

    func testInjectedStorePublishesCalendarsAndEvents() {
        // 1) Prepare fakes
        let fakeCal = MBCalendar(title: "Cal A", id: "calA", source: nil, email: nil, color: .black)
        let fakeEvt = makeFakeEvent(
            id: "E1",
            start: Date().addingTimeInterval(60),
            end: Date().addingTimeInterval(3600)
        )
        let fakeStore = FakeEventStore(
            calendars: [fakeCal],
            events: [fakeEvt]
        )

        // 2) Create manager with test initializer
        let manager = EventManager(
            provider: fakeStore,
            refreshInterval: 0.05
        )

        // 3) Observe first non-empty values of calendars & events
        let calExpectation = expectation(description: "calendars published")
        manager.$calendars
            .drop(while: \.isEmpty)
            .first()
            .sink { cals in
                XCTAssertEqual(cals, [fakeCal])
                calExpectation.fulfill()
            }
            .store(in: &cancellables)

        let evtExpectation = expectation(description: "events published")
        manager.$events
            .drop(while: \.isEmpty)
            .first()
            .sink { evts in
                XCTAssertEqual(evts, [fakeEvt])
                evtExpectation.fulfill()
            }
            .store(in: &cancellables)

        // 4) Wait
        wait(for: [calExpectation, evtExpectation], timeout: 1.0)
    }
}

@MainActor class EventManagerSwitchProviderTests: BaseTestCase {

    private var cancellables = Set<AnyCancellable>()

    func testSwitchProviderPublishesNewEvents() async throws {
        // Arrange: two fake stores with different events
        let firstEvent  = makeFakeEvent(
            id: "A",
            start: Date(),
            end: Date().addingTimeInterval(3600)
        )
        let secondEvent = makeFakeEvent(
            id: "B",
            start: Date().addingTimeInterval(7200),
            end: Date().addingTimeInterval(10_800)
        )

        let storeA = FakeEventStore(events: [firstEvent])
        let storeB = FakeEventStore(events: [secondEvent])

        // Start EventManager with Store A
        let manager = EventManager(provider: storeA, refreshInterval: 0)

        // Expect the first publication to contain [firstEvent]
        let initialExp = expectation(description: "initial events")
        manager.$events
            .drop(while: \.isEmpty)
            .first()                                     // Failure == Never
            .sink(
                receiveCompletion: { _ in },
                receiveValue: { events in
                    XCTAssertEqual(events, [firstEvent])
                    initialExp.fulfill()
                }
            )
            .store(in: &cancellables)

        await fulfillment(of: [initialExp], timeout: 1.0)

        // Prepare second expectation BEFORE switching the store
        let switchedExp = expectation(description: "events after switch")
        manager.$events
            .dropFirst()                                // skip current value
            .first()
            .sink(
                receiveCompletion: { _ in },
                receiveValue: { events in
                    XCTAssertEqual(events, [secondEvent])
                    switchedExp.fulfill()
                }
            )
            .store(in: &cancellables)

        // Act: replace the provider and trigger refresh
        manager.provider = storeB
        try await manager.refreshSources()              // sends refreshSubject

        await fulfillment(of: [switchedExp], timeout: 1.0)

    }
}

@MainActor
final class RefreshTriggerTests: BaseTestCase {

    private var cancellables = Set<AnyCancellable>()

    func test_eventsRefreshWhenShowEventsPeriodChanges() {
        // Fake store that can swap its stubbed events on the fly
        let first  = makeFakeEvent(id: "P-A",
                                   start: .init(),
                                   end: .init().addingTimeInterval(60))
        let second = makeFakeEvent(id: "P-B",
                                   start: .init().addingTimeInterval(120),
                                   end: .init().addingTimeInterval(240))

        let store = FakeEventStore(events: [first])

        // Start with `.today`
        Defaults[.showEventsForPeriod] = .today
        let manager = EventManager(provider: store, refreshInterval: 0)

        // Expect initial publication with [first]
        let initialExp = expectation(description: "initial events")
        manager.$events
            .drop(while: \.isEmpty)
            .first()
            .sink { events in
                XCTAssertEqual(events, [first])
                initialExp.fulfill()
            }
            .store(in: &cancellables)

        wait(for: [initialExp], timeout: 1.0)

        // Prepare expectation BEFORE flipping the Default
        let switchedExp = expectation(description: "events after period change")
        manager.$events
            .dropFirst()            // skip current value
            .first()
            .sink { events in
                XCTAssertEqual(events, [second])
                switchedExp.fulfill()
            }
            .store(in: &cancellables)

        // ↻ Mutate store, then toggle Default → Combine trigger fires
        store.stubbedEvents = [second]
        Defaults[.showEventsForPeriod] = .today_n_tomorrow

        wait(for: [switchedExp], timeout: 1.0)
    }

    func test_refreshSourcesPublishesEvents() async throws {
        let ev = makeFakeEvent(id: "R",
                               start: .init(),
                               end: .init().addingTimeInterval(60))
        let store = FakeEventStore(events: [ev])
        let manager = EventManager(provider: store, refreshInterval: 0)

        // Expectation BEFORE calling refreshSources()
        let exp = expectation(description: "events after manual refresh")
        manager.$events
            .dropFirst()          // skip the initial []
            .first()              // grab only the first non-empty publish
            .sink { events in
                XCTAssertEqual(events, [ev])
                exp.fulfill()
            }
            .store(in: &cancellables)

        // Act
        try await manager.refreshSources()

        await fulfillment(of: [exp], timeout: 1)
    }
}

/// Regression tests for issues #832, #836, #869, #900: the menu used to go
/// blank whenever a refresh failed (post-wake network blip, transient Google
/// 5xx, etc.). EventManager must keep the previously-fetched events around and
/// expose a `lastFetchError` flag that the UI uses to surface the stale state.
@MainActor
final class EventManagerStaleFetchTests: BaseTestCase {

    private var cancellables = Set<AnyCancellable>()

    func test_failedFetchPreservesPreviousEvents() async throws {
        let original = makeFakeEvent(id: "PRE-WAKE",
                                     start: .init(),
                                     end: .init().addingTimeInterval(3600))
        // Select the event's calendar so the failure-path filter keeps it.
        Defaults[.selectedCalendarIDs] = [original.calendar.id]
        let store = FakeEventStore(events: [original])
        let manager = EventManager(provider: store, refreshInterval: 0)

        // Wait for initial successful fetch.
        let initial = expectation(description: "initial fetch")
        manager.$events
            .drop(while: \.isEmpty)
            .first()
            .sink { events in
                XCTAssertEqual(events, [original])
                initial.fulfill()
            }
            .store(in: &cancellables)
        await fulfillment(of: [initial], timeout: 1.0)

        XCTAssertNil(manager.lastFetchError, "no error before any failure")
        XCTAssertNotNil(manager.lastSuccessfulFetch, "a success has been recorded")

        // Arrange a failure on the next fetch.
        let networkError = NSError(domain: NSURLErrorDomain,
                                   code: NSURLErrorNotConnectedToInternet)
        store.pendingError = networkError

        // Wait for `lastFetchError` to flip.
        let errorPublished = expectation(description: "stale flag set after failure")
        manager.$lastFetchError
            .dropFirst()              // skip the current nil
            .compactMap { $0 }        // we want the first non-nil value
            .first()
            .sink { error in
                XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
                errorPublished.fulfill()
            }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [errorPublished], timeout: 1.0)

        // The previous event must still be published — that's the fix.
        XCTAssertEqual(manager.events, [original],
                       "events from the last successful fetch must survive a transient failure")
    }

    func test_failureRespectsSelectedCalendarToggle() async throws {
        // Two events from two different calendars.
        let calA = MBCalendar(title: "A", id: "cal-A", source: nil, email: nil, color: .black)
        let calB = MBCalendar(title: "B", id: "cal-B", source: nil, email: nil, color: .black)
        let evA = makeFakeEvent(id: "from-A",
                                start: .init(),
                                end: .init().addingTimeInterval(3600),
                                calendar: calA)
        let evB = makeFakeEvent(id: "from-B",
                                start: .init(),
                                end: .init().addingTimeInterval(3600),
                                calendar: calB)
        let store = FakeEventStore(calendars: [calA, calB], events: [evA, evB])
        Defaults[.selectedCalendarIDs] = ["cal-A", "cal-B"]
        let manager = EventManager(provider: store, refreshInterval: 0)

        // Initial fetch publishes both.
        let initial = expectation(description: "initial fetch")
        manager.$events
            .drop(while: { $0.count < 2 })
            .first()
            .sink { _ in initial.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initial], timeout: 1.0)

        // User unchecks calendar B. Defaults publisher fires a refresh; arrange
        // that refresh to fail.
        store.pendingError = NSError(domain: NSURLErrorDomain,
                                     code: NSURLErrorNotConnectedToInternet)

        // Wait for the failure handler to run by observing the stale flag.
        let staleObserved = expectation(description: "stale flag set")
        manager.$lastFetchError
            .dropFirst()
            .compactMap { $0 }
            .first()
            .sink { _ in staleObserved.fulfill() }
            .store(in: &cancellables)
        Defaults[.selectedCalendarIDs] = ["cal-A"]
        await fulfillment(of: [staleObserved], timeout: 1.0)

        // Events from cal-B must be gone — the toggle is honored even though
        // the refresh failed.
        XCTAssertEqual(manager.events, [evA],
                       "deselected calendar's events must be removed even on a failed refresh")
    }

    func test_changeEventStoreProvider_clearsStaleState() async throws {
        let oldEvent = makeFakeEvent(id: "old",
                                     start: .init(),
                                     end: .init().addingTimeInterval(60))
        let oldStore = FakeEventStore(events: [oldEvent])
        let manager = EventManager(provider: oldStore, refreshInterval: 0)

        // Get initial events + a recorded success.
        let initial = expectation(description: "initial fetch")
        manager.$events
            .drop(while: \.isEmpty)
            .first()
            .sink { _ in initial.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initial], timeout: 1.0)
        XCTAssertNotNil(manager.lastSuccessfulFetch)

        // Make the next refresh fail so lastFetchError becomes non-nil.
        oldStore.pendingError = NSError(domain: NSURLErrorDomain,
                                        code: NSURLErrorTimedOut)
        let failed = expectation(description: "failure observed")
        manager.$lastFetchError
            .dropFirst()
            .compactMap { $0 }
            .first()
            .sink { _ in failed.fulfill() }
            .store(in: &cancellables)
        try await manager.refreshSources()
        await fulfillment(of: [failed], timeout: 1.0)

        // Switching provider should wipe everything tied to the old one.
        await manager.changeEventStoreProvider(.macOSEventKit, withSignOut: false)

        XCTAssertEqual(manager.events, [], "events from the old provider must be cleared")
        XCTAssertEqual(manager.calendars, [], "calendars from the old provider must be cleared")
        XCTAssertNil(manager.lastFetchError, "stale flag from the old provider must be cleared")
        XCTAssertNil(manager.lastSuccessfulFetch, "success timestamp from the old provider must be cleared")
    }

    func test_recoveryClearsStaleFlag() async throws {
        let event = makeFakeEvent(id: "RECOVER",
                                  start: .init(),
                                  end: .init().addingTimeInterval(60))
        let store = FakeEventStore(events: [event])
        let manager = EventManager(provider: store, refreshInterval: 0)

        // Initial success.
        let initial = expectation(description: "initial fetch")
        manager.$events
            .drop(while: \.isEmpty)
            .first()
            .sink { _ in initial.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initial], timeout: 1.0)

        // Trigger failure.
        store.pendingError = NSError(domain: NSURLErrorDomain,
                                     code: NSURLErrorTimedOut)
        let failed = expectation(description: "failure observed")
        manager.$lastFetchError
            .dropFirst()
            .compactMap { $0 }
            .first()
            .sink { _ in failed.fulfill() }
            .store(in: &cancellables)
        try await manager.refreshSources()
        await fulfillment(of: [failed], timeout: 1.0)

        // Now a successful refresh: lastFetchError should clear, and the
        // success timestamp should advance.
        let priorSuccess = manager.lastSuccessfulFetch
        let recovered = expectation(description: "stale flag cleared")
        manager.$lastFetchError
            .dropFirst()
            .filter { $0 == nil }
            .first()
            .sink { _ in recovered.fulfill() }
            .store(in: &cancellables)
        try await manager.refreshSources()
        await fulfillment(of: [recovered], timeout: 1.0)

        XCTAssertNil(manager.lastFetchError)
        if let prior = priorSuccess, let now = manager.lastSuccessfulFetch {
            XCTAssertGreaterThanOrEqual(now, prior, "success timestamp should be >= the previous one")
        } else {
            XCTAssertNotNil(manager.lastSuccessfulFetch)
        }
    }
}
