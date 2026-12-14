import Foundation
@testable import BellaVoxControl
import Testing

struct LocalControlTests {
    @Test func clientAcceptsOnlyItsOwnReplyAndCleansUp() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailbox = try LocalControl.Mailbox(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try mailbox.writeResponse(.init(request: .init(command: .status), result: .ready))
        async let reply = mailbox.send(.open(.output))
        for _ in 0..<100 where mailbox.readRequest() == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = try #require(mailbox.readRequest())
        try mailbox.writeResponse(.init(request: request, result: .opened))
        let response = try await reply
        #expect(response.id == request.id)
        #expect(response.result == .opened)
        #expect(mailbox.readRequest() == nil)
        #expect(mailbox.readResponse() == nil)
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
                #expect(response.panes == [.general, .output, .labs])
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
