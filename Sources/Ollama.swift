import Foundation

// Ollama HTTP client.
//
// Every response shape below was verified against a live ollama 0.32.5 rather
// than taken from docs — notably that /api/tags already carries `capabilities`,
// so the vision filter needs no extra round trip per model.

struct OllamaModel: Identifiable, Hashable {
    var name: String
    var sizeBytes: Int64
    var parameterSize: String
    var quantization: String
    var capabilities: [String]

    var id: String { name }
    var isVision: Bool { capabilities.contains("vision") }
    var sizeGB: Double { Double(sizeBytes) / 1_000_000_000 }
    var sizeText: String { String(format: "%.1f GB", sizeGB) }
}

/// One progress tick from `POST /api/pull` (NDJSON stream).
struct PullProgress {
    var status: String
    var completed: Int64?
    var total: Int64?

    var fraction: Double? {
        guard let total, let completed, total > 0 else { return nil }
        return min(1.0, Double(completed) / Double(total))
    }
}

enum OllamaError: LocalizedError {
    case notRunning
    case http(Int)
    case server(String)
    case decode(String)

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return tr("Ollama 서버에 연결할 수 없습니다. Ollama.app을 실행하거나 터미널에서 `ollama serve`를 실행해 주세요.",
                      "Cannot reach the Ollama server. Open Ollama.app, or run `ollama serve` in a terminal.")
        case .http(let code):
            return tr("Ollama가 HTTP \(code)를 반환했습니다.", "Ollama returned HTTP \(code).")
        case .server(let message):
            return tr("Ollama 오류: \(message)", "Ollama error: \(message)")
        case .decode(let detail):
            return tr("Ollama 응답을 해석하지 못했습니다: \(detail)",
                      "Could not parse the Ollama response: \(detail)")
        }
    }
}

actor OllamaClient {
    /// Honors OLLAMA_HOST so a remote or non-default port keeps working — one
    /// Mac may point at a different daemon than another.
    static func baseURL() -> URL {
        let raw = ProcessInfo.processInfo.environment["OLLAMA_HOST"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty { return URL(string: "http://127.0.0.1:11434")! }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return URL(string: raw) ?? URL(string: "http://127.0.0.1:11434")!
        }
        return URL(string: "http://\(raw)") ?? URL(string: "http://127.0.0.1:11434")!
    }

    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        // A pull of a 17 GB model on a slow link must not be killed mid-stream.
        config.timeoutIntervalForResource = 24 * 60 * 60
        session = URLSession(configuration: config)
    }

    private func request(_ path: String, body: [String: Any]? = nil, method: String = "GET") -> URLRequest {
        var req = URLRequest(url: Self.baseURL().appendingPathComponent(path))
        req.httpMethod = method
        if let body {
            req.httpMethod = method == "GET" ? "POST" : method
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    func isReachable() async -> Bool {
        var req = request("/api/tags")
        req.timeoutInterval = 3
        guard let (_, response) = try? await session.data(for: req) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// Locally installed models, newest first.
    func listModels() async throws -> [OllamaModel] {
        let (data, response) = try await dataOrNotRunning(request("/api/tags"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw OllamaError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        guard
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rows = root["models"] as? [[String: Any]]
        else { throw OllamaError.decode("/api/tags") }

        return rows.map { row in
            let details = row["details"] as? [String: Any] ?? [:]
            return OllamaModel(
                name: row["name"] as? String ?? row["model"] as? String ?? "?",
                sizeBytes: (row["size"] as? NSNumber)?.int64Value ?? 0,
                parameterSize: details["parameter_size"] as? String ?? "",
                quantization: details["quantization_level"] as? String ?? "",
                capabilities: row["capabilities"] as? [String] ?? []
            )
        }
        .sorted { $0.name < $1.name }
    }

    /// Fallback for older daemons whose /api/tags omits `capabilities`.
    func capabilities(of model: String) async throws -> [String] {
        let (data, _) = try await dataOrNotRunning(request("/api/show", body: ["model": model]))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OllamaError.decode("/api/show")
        }
        if let error = root["error"] as? String { throw OllamaError.server(error) }
        return root["capabilities"] as? [String] ?? []
    }

    func delete(model: String) async throws {
        let (data, response) = try await dataOrNotRunning(request("/api/delete", body: ["model": model], method: "DELETE"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = root["error"] as? String {
                throw OllamaError.server(error)
            }
            throw OllamaError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    /// Streams `POST /api/pull`. Yields one value per NDJSON line; throws on
    /// `{"error": ...}`, which is how Ollama reports a bad tag name mid-stream
    /// (the HTTP status is still 200, so the body is the only signal).
    func pull(model: String) -> AsyncThrowingStream<PullProgress, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let req = request("/api/pull", body: ["model": model, "stream": true])
                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        throw OllamaError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
                    }
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard
                            let data = line.data(using: .utf8),
                            let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }
                        if let error = row["error"] as? String {
                            throw OllamaError.server(error)
                        }
                        continuation.yield(PullProgress(
                            status: row["status"] as? String ?? "",
                            completed: (row["completed"] as? NSNumber)?.int64Value,
                            total: (row["total"] as? NSNumber)?.int64Value
                        ))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let error as URLError where error.code == .cannotConnectToHost {
                    continuation.finish(throwing: OllamaError.notRunning)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func dataOrNotRunning(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: req)
        } catch let error as URLError
            where error.code == .cannotConnectToHost || error.code == .cannotFindHost {
            throw OllamaError.notRunning
        }
    }
}
