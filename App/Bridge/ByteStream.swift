import Foundation

extension AsyncThrowingStream where Element == UInt8, Failure == any Error {
    init(_ data: Data) {
        self.init { continuation in
            for byte in data { continuation.yield(byte) }
            continuation.finish()
        }
    }
}

extension URLSession {
    func byteStream(for request: URLRequest) async throws -> (AsyncThrowingStream<UInt8, any Error>, URLResponse) {
        let (bytes, response) = try await bytes(for: request)
        let stream = AsyncThrowingStream<UInt8, any Error> { continuation in
            let reader = Task {
                do {
                    for try await byte in bytes { continuation.yield(byte) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
        return (stream, response)
    }
}
