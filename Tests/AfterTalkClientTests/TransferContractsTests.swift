// TransferContractsTests.swift
// AfterTalkClientTests
//
// Tests for the shared transfer contracts (package E).

import Foundation
import Testing

@testable import AfterTalkClient

@Suite struct TransferContractsTests {

    @Test("A reconnect invalidates handles from the previous incarnation")
    func generationInvalidatesHandles() {
        let appID = UUID()
        let first = ConnectionIdentity(applicationID: appID, generation: 1)
        let second = ConnectionIdentity(applicationID: appID, generation: 2)
        #expect(!first.isSameIncarnation(as: second))
        #expect(first.isSameIncarnation(as: ConnectionIdentity(applicationID: appID, generation: 1)))
    }

    @Test("Only success counts as success")
    func onlySuccessIsSuccess() {
        #expect(OperationOutcome.succeeded(bytesTransferred: 10).isSuccess)
        #expect(!OperationOutcome.failed(message: "x").isSuccess)
        #expect(!OperationOutcome.cancelled(completed: [], partialEntry: nil).isSuccess)
        #expect(!OperationOutcome.partial(results: []).isSuccess)
        #expect(!OperationOutcome.uncertain(operation: "rename", detail: "disconnect").isSuccess)
    }

    @Test("An uncertain outcome says so rather than implying a retry")
    func uncertainOutcomeIsExplicit() {
        let outcome = OperationOutcome.uncertain(
            operation: "delete", detail: "the connection dropped after the request was sent")
        #expect(outcome.summary.contains("may or may not"))
        #expect(outcome.summary.contains("Verify"))
    }

    @Test("The default collision policy refuses to overwrite")
    func defaultPolicyIsFail() {
        let request = TransferRequest(
            direction: .upload(
                localSource: URL(fileURLWithPath: "/tmp/x"),
                destinationDirectoryID: 2,
                name: "x"
            )
        )
        #expect(request.collisionPolicy == .fail)
    }

    @Test("Progress reports a fraction only when the total is known")
    func progressFraction() {
        let known = TransferProgress(
            bytesTransferred: 50, totalBytes: 100, entriesCompleted: 0,
            totalEntries: 1, currentEntry: "a")
        #expect(known.fraction == 0.5)

        let unknown = TransferProgress(
            bytesTransferred: 50, totalBytes: nil, entriesCompleted: 0,
            totalEntries: nil, currentEntry: "a")
        #expect(unknown.fraction == nil)
    }

    @Test("The AFP 2.x fork limit is the signed 32-bit maximum")
    func forkLimit() {
        #expect(AFPLimits.maximumForkSize == 2_147_483_647)
    }
}
