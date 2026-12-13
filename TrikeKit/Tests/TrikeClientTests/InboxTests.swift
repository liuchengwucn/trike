import Foundation
import Synchronization
import Testing

@testable import TrikeClient

/// Whether a background push has returned.
private final class Flag: Sendable {
    private let value = Mutex(false)
    func set() { value.withLock { $0 = true } }
    func withLock<R>(_ body: (inout Bool) -> R) -> R { value.withLock { body(&$0) } }
}

/// A push running in the background, and whether it has returned.
private func backgroundPush(_ inbox: Inbox, _ data: Data) -> (Task<Void, Never>, Flag) {
    let done = Flag()
    let task = Task {
        await inbox.push(data)
        done.set()
    }
    return (task, done)
}

@Test func inboxPausesTheReaderWhileFullAndKeepsTheOrder() async throws {
    let inbox = Inbox()
    for index in 0..<Inbox.maxMessages { await inbox.push(Data([UInt8(index)])) }
    let (task, done) = backgroundPush(inbox, Data([0xFF]))
    try await Task.sleep(for: .milliseconds(100))
    #expect(!done.withLock { $0 })  // full at 32 messages
    #expect(await inbox.pop() == Data([0]))
    await task.value
    #expect(done.withLock { $0 })
    for index in 1..<Inbox.maxMessages { #expect(await inbox.pop() == Data([UInt8(index)])) }
    #expect(await inbox.pop() == Data([0xFF]))
}

@Test func inboxIsFullAtTwoMebibytes() async throws {
    let inbox = Inbox()
    let half = Data(count: Inbox.maxBytes / 2)
    await inbox.push(half)
    await inbox.push(half)
    let (task, done) = backgroundPush(inbox, Data([1]))
    try await Task.sleep(for: .milliseconds(100))
    #expect(!done.withLock { $0 })
    #expect(await inbox.pop()?.count == half.count)
    await task.value
    #expect(done.withLock { $0 })
}

@Test func inboxHandsToAWaitingConsumerAndEnds() async throws {
    let inbox = Inbox()
    let waiting = Task { await inbox.pop() }
    try await Task.sleep(for: .milliseconds(50))
    await inbox.push(Data([7]))
    #expect(await waiting.value == Data([7]))

    // What was queued before the end is still handed out, then nil; later pushes are dropped.
    await inbox.push(Data([8]))
    inbox.finish()
    await inbox.push(Data([9]))
    #expect(await inbox.pop() == Data([8]))
    #expect(await inbox.pop() == nil)

    let idle = Inbox()
    let parked = Task { await idle.pop() }
    try await Task.sleep(for: .milliseconds(50))
    idle.finish()
    #expect(await parked.value == nil)
}

@Test func inboxFinishOrDiscardReleasesAPausedReader() async throws {
    for release in [{ (inbox: Inbox) in inbox.finish() }, { (inbox: Inbox) in inbox.discard() }] {
        let inbox = Inbox()
        for _ in 0..<Inbox.maxMessages { await inbox.push(Data([0])) }
        let (task, done) = backgroundPush(inbox, Data([1]))
        try await Task.sleep(for: .milliseconds(50))
        #expect(!done.withLock { $0 })
        release(inbox)
        await task.value
        #expect(done.withLock { $0 })
    }
}
