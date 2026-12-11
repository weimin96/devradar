import Darwin
import Foundation

/// Optional integration fixture: both ephemeral listeners belong to this process on 127.0.0.1.
enum LoopbackWebProbeCheck {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    private final class Listener: @unchecked Sendable {
        let fd: Int32
        let port: Int

        init() throws {
            let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard socket >= 0 else { throw Failure("Cannot create fixture socket: \(errno)") }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let success = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                    Darwin.bind(socket, ptr, len) == 0 && Darwin.listen(socket, 1) == 0
                        && Darwin.getsockname(socket, ptr, &len) == 0
                }
            }
            guard success else { Darwin.close(socket); throw Failure("Cannot bind fixture listener") }
            fd = socket
            port = Int(UInt16(bigEndian: addr.sin_port))
        }

        nonisolated func contacted(timeout: Int32) throws -> Bool {
            var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pending, 1, timeout)
            guard ready >= 0 else { throw Failure("Cannot poll fixture listener: \(errno)") }
            return ready > 0 && pending.revents & Int16(POLLIN) != 0
        }

        nonisolated func redirect(to port: Int) throws -> Bool {
            guard try contacted(timeout: 5_000) else { throw Failure("Loopback probe did not contact fixture") }
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { throw Failure("Cannot accept loopback probe") }
            defer { Darwin.close(client) }
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            var bytes = [UInt8](repeating: 0, count: 4096), request = Data()
            while request.range(of: Data("\r\n\r\n".utf8)) == nil && request.count < 16384 {
                let count = Darwin.recv(client, &bytes, bytes.count, 0)
                guard count > 0 else { throw Failure("Incomplete loopback HTTP request") }
                request.append(contentsOf: bytes.prefix(count))
            }
            let reply = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/target\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            guard reply.withCString({ Darwin.send(client, $0, reply.utf8.count, 0) }) == reply.utf8.count else {
                throw Failure("Could not send fixture redirect")
            }
            return request.starts(with: Data("HEAD / HTTP/1.".utf8))
        }

        deinit { Darwin.close(fd) }
    }

    @MainActor
    static func run() async throws {
        let initial = try Listener(), target = try Listener()
        let served = Task.detached { try initial.redirect(to: target.port) }
        let found = await withCheckedContinuation { done in
            AppPortScanner.probeWebServices([initial.port]) { done.resume(returning: $0) }
        }
        guard try await served.value, found == [initial.port], try !target.contacted(timeout: 0) else {
            throw Failure("Expected exactly a local HEAD: 302 counts as HTTP, redirect target must remain untouched")
        }
        print("LoopbackWebProbeCheck: initial HEAD received; 302 identified; redirect port untouched")
    }
}
