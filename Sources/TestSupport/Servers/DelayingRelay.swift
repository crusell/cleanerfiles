#if os(macOS)
    import Foundation
    import Synchronization

    /// A TCP relay on 127.0.0.1 that holds every piece for half of `delay` in each direction, which adds `delay` to a
    /// round trip. Pieces are time stamped, so throughput is not limited as long as they fit the buffer.
    final class DelayingRelay: Sendable {
        /// Also how long a thread can take to notice that the relay stops.
        private static let tick = Duration.milliseconds(100)

        let port: UInt16
        private let listener: LoopbackSocket
        private let target: UInt16
        private let hold: Duration
        private let threads = DispatchGroup()
        private let stopped = Atomic<Bool>(false)

        init(to target: UInt16, delay: Duration) throws {
            listener = try LoopbackSocket.listen()
            port = listener.port
            self.target = target
            hold = delay / 2
            start { self.accept() }
        }

        /// Returns when every thread of the relay has ended. Blocking.
        func stop() {
            stopped.store(true, ordering: .relaxed)
            threads.wait()
            listener.close()
        }

        private var isStopped: Bool { stopped.load(ordering: .relaxed) }

        private func start(_ body: @escaping @Sendable () -> Void) {
            threads.enter()
            Thread.detachNewThread { [threads] in
                body()
                threads.leave()
            }
        }

        private func accept() {
            while !isStopped {
                do {
                    let client = try listener.accept(deadline: .now + Self.tick)
                    let server = try LoopbackSocket.connect(port: target, deadline: .now + .seconds(30))
                    pump(from: client, to: server)
                    pump(from: server, to: client)
                } catch LoopbackSocket.Failure.timedOut {
                } catch {
                    // That connection is lost; its socket closes when it is released.
                }
            }
        }

        /// One direction. The end of either one closes both sockets, as SSH uses no half-closed connection.
        private func pump(from source: LoopbackSocket, to destination: LoopbackSocket) {
            let queue = PieceQueue()
            start {
                while !self.isStopped, !queue.isClosed {
                    do {
                        let bytes = try source.read(upTo: 65536, deadline: .now + Self.tick)
                        queue.push(bytes, due: .now + self.hold)
                        if bytes.isEmpty { return }
                    } catch LoopbackSocket.Failure.timedOut {
                    } catch {
                        break
                    }
                }
                queue.push([], due: .now + self.hold)
            }
            start {
                defer {
                    queue.close()
                    source.close()
                    destination.close()
                }
                while !self.isStopped {
                    guard let piece = queue.pop(wait: Self.tick) else { continue }
                    waitOnThisThread(until: piece.due)
                    if piece.bytes.isEmpty { return }
                    do { try destination.write(piece.bytes, deadline: .now + .seconds(30)) } catch { return }
                }
            }
        }
    }

    /// The pieces on their way in one direction. An empty piece is the end.
    private final class PieceQueue: @unchecked Sendable {
        struct Piece {
            let bytes: [UInt8]
            let due: ContinuousClock.Instant
        }

        /// Far more than what SSH and SFTP have on the way.
        private static let limit = 32 << 20

        // Both are guarded by `condition`.
        private let condition = NSCondition()
        private var pieces: [Piece] = []
        private var size = 0
        private var closed = false

        var isClosed: Bool { condition.withLock { closed } }

        /// Blocks while the buffer is full.
        func push(_ bytes: [UInt8], due: ContinuousClock.Instant) {
            condition.withLock {
                while size >= Self.limit, !closed { condition.wait() }
                pieces.append(Piece(bytes: bytes, due: due))
                size += bytes.count
                condition.broadcast()
            }
        }

        /// Nil when nothing came within `wait`.
        func pop(wait: Duration) -> Piece? {
            condition.withLock {
                if pieces.isEmpty { _ = condition.wait(until: Date(timeIntervalSinceNow: wait / .seconds(1))) }
                guard !pieces.isEmpty else { return nil }
                let piece = pieces.removeFirst()
                size -= piece.bytes.count
                condition.broadcast()
                return piece
            }
        }

        /// Nothing is taken any more, so the reader must not wait for room.
        func close() {
            condition.withLock {
                closed = true
                condition.broadcast()
            }
        }
    }
#endif
