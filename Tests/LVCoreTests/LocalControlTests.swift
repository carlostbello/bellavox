import Foundation
@testable import BellaVoxControl
import Testing

struct LocalControlTests {
    @Test func clientAcceptsOnlyItsOwnReplyAndCleansUp() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailbox = try LocalControl.Mailbox(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try mailbox.writeResponse(.init(request: .init(command: .status), result: .ready))
        async let reply = mailbox.send(.open(.output), navigationConfirmed: true)
        for _ in 0..<100 where mailbox.readRequest() == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = try #require(mailbox.readRequest())
        #expect(request.navigationConfirmed == true)
        try mailbox.writeResponse(.init(request: request, result: .opened))
        let response = try await reply
        #expect(response.id == request.id)
        #expect(response.result == .opened)
        #expect(mailbox.readRequest() == nil)
        #expect(mailbox.readResponse() == nil)
    }

    @Test func navigationRequiresExplicitConfirmationBeforeSending() async {
        await #expect(throws: LocalControl.ControlError.confirmationRequired) {
            try await LocalControl.send(.open(.history))
        }
    }

    @Test func lifecycleSnapshotContainsOnlyPhaseNames() throws {
        let snapshot = LocalControl.Lifecycle(dictation: .failed, meeting: .stopping)
        let request = LocalControl.Request(command: .status)
        let encoded = try JSONEncoder().encode(LocalControl.Response(
            request: request, result: .ready, lifecycle: snapshot
        ))
        let decoded = try JSONDecoder().decode(LocalControl.Response.self, from: encoded)
        #expect(decoded.lifecycle == snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["lifecycle"] as? [String: String] == ["dictation": "failed", "meeting": "stopping"])
    }

    @Test func acceptsLegacyStatusResponsesAndTreatsLegacyNavigationAsUnconfirmed() throws {
        let response = Data(#"{"version":1,"id":"11111111-1111-1111-1111-111111111111","result":"ready","panes":["general","output","labs"]}"#.utf8)
        #expect(try JSONDecoder().decode(LocalControl.Response.self, from: response).lifecycle == nil)

        let request = Data(#"{"version":1,"id":"11111111-1111-1111-1111-111111111111","issuedAt":100,"command":{"open":{"_0":"output"}}}"#.utf8)
        #expect(try JSONDecoder().decode(LocalControl.Request.self, from: request).navigationConfirmed == nil)
    }

    @Test func rejectsRequestsOutsideTheCurrentSessionAndDeadline() {
        let request = LocalControl.Request(command: .status, issuedAt: 100)
        #expect(request.isCurrent(after: 99, now: 100))
        #expect(!request.isCurrent(after: 100, now: 100))
        #expect(!request.isCurrent(after: 99, now: 99))
        #expect(!request.isCurrent(after: 99, now: 100 + LocalControl.timeout))
    }

    @Test func roundTripsARequestAndResponseWithExclusiveLeases() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailbox = try LocalControl.Mailbox(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try withExtendedLifetime(try #require(mailbox.acquire(.client))) {
            #expect(mailbox.acquire(.client) == nil)
            try withExtendedLifetime(try #require(mailbox.acquire(.app))) {
                #expect(mailbox.acquire(.app) == nil)
                let request = LocalControl.Request(command: .open(.output))
                try mailbox.writeRequest(request)
                let received = try #require(mailbox.readRequest())
                guard case .open(.output) = received.command else {
                    Issue.record("Expected an Output navigation request")
                    return
                }
                try mailbox.writeResponse(.init(request: received, result: .opened))
                let response = try #require(mailbox.readResponse())
                #expect(response.id == request.id)
                #expect(response.version == LocalControl.version)
                #expect(response.result == .opened)
                #expect(response.panes == [.general, .output, .labs, .history, .meetings])
                mailbox.clearMessages()
                #expect(mailbox.readRequest() == nil)
                #expect(mailbox.readResponse() == nil)
            }
        }
        #expect(mailbox.acquire(.client) != nil)
        #expect(mailbox.acquire(.app) != nil)
    }

    @Test func rejectsSymlinkAndOversizedMessages() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailbox = try LocalControl.Mailbox(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = directory.appendingPathComponent("request.json")
        let payload = directory.appendingPathComponent("payload")
        let data = try JSONEncoder().encode(LocalControl.Request(command: .status))
        try data.write(to: payload)
        try FileManager.default.createSymbolicLink(at: request, withDestinationURL: payload)
        #expect(mailbox.readRequest() == nil)
        try FileManager.default.removeItem(at: request)
        try (data + Data(repeating: 32, count: 4096)).write(to: request)
        #expect(mailbox.readRequest() == nil)
    }
}
