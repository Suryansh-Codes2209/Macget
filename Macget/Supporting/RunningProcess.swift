import Foundation

/// A started program whose end can be waited for. Use it in place of
/// `Process.waitUntilExit()`, which can miss the end and then never returns:
/// it runs the calling thread's run loop, and Swift concurrency's threads don't
/// keep one.
struct RunningProcess: @unchecked Sendable {
    private let exit = DispatchGroup()

    init(_ process: Process) throws {
        exit.enter()
        process.terminationHandler = { [exit] _ in exit.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            exit.leave()
            throw error
        }
    }

    /// Returns only once the program has ended, also when the task is
    /// cancelled: `terminationStatus` raises an exception before that.
    func ended() async {
        await withCheckedContinuation { continuation in
            exit.notify(queue: .global()) { continuation.resume() }
        }
    }

    /// The same for code that isn't async. Blocks the thread.
    func waitUntilEnded() { exit.wait() }
}
