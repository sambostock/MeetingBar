//
//  FakeEventStore.swift
//  MeetingBar
//
//  Created by Andrii Leitsius on 12.05.2025.
//  Copyright © 2025 Andrii Leitsius. All rights reserved.
//

import Foundation
@testable import MeetingBar

final class FakeEventStore: EventStore {
    var stubbedCalendars: [MBCalendar]
    var stubbedEvents: [MBEvent]
    /// When set, the next `fetchAllCalendars` / `fetchEventsForDateRange` call
    /// throws this error. Cleared after one throw so callers can simulate a
    /// transient failure followed by recovery.
    var pendingError: Error?
    /// Counter so tests can assert on the number of fetch attempts.
    private(set) var fetchCallCount: Int = 0

    init(calendars: [MBCalendar] = [], events: [MBEvent] = []) {
        stubbedCalendars = calendars
        stubbedEvents = events
    }

    // MARK: - EventStore

    func fetchAllCalendars() async throws -> [MBCalendar] {
        fetchCallCount += 1
        if let error = pendingError {
            pendingError = nil
            throw error
        }
        return stubbedCalendars
    }

    func fetchEventsForDateRange(
        for _: [MBCalendar],
        from _: Date,
        to _: Date
    ) async throws -> [MBEvent] {
        stubbedEvents
    }

    func refreshSources() async { /* no-op */ }
    func signIn(forcePrompt: Bool = false) async throws { /* no-op */ }
    func signOut() async { /* no-op */ }
}
