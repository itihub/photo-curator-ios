import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 前台 HTTP 请求拒绝跳转。系统后台传输例外，仅向用户明确授权的服务器启用。
        completionHandler(nil)
    }
}

final class Client {
    private let connection: Connection
    private let session: URLSession
    private let retries: Int
    private let wifiOnly: Bool
    private let backgroundUploads: Bool

    enum Purpose { case transfer, connectionCheck }

    init(_ connection: Connection, settings: PerformanceSettings = PerformanceSettings(),
         configuration: URLSessionConfiguration = .ephemeral, purpose: Purpose = .transfer) {
        self.connection = connection
        let checking = purpose == .connectionCheck
        retries = checking ? 0 : max(0, min(8, settings.maxRetries))
        wifiOnly = settings.wifiOnly
        backgroundUploads = settings.backgroundUploads
        let config = configuration
        // 连接检查不等待网络恢复，也不套用大文件上传的超时和重试策略。
        config.timeoutIntervalForRequest = checking ? 6 : 180
        config.timeoutIntervalForResource = checking ? 6 : 900
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.allowsCellularAccess = !settings.wifiOnly
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func request(_ path: String, post: Bool) throws -> URLRequest {
        try Task.checkCancellation()
        guard path.range(of: #"^[a-z0-9_/-]+$"#, options: .regularExpression) != nil,
              let url = URL(string: connection.address + "/api/v1/" + path) else {
            throw Problem("请求路径无效。")
        }
        var req = URLRequest(url: url)
        req.httpMethod = post ? "POST" : "GET"
        req.allowsCellularAccess = !wifiOnly
        req.setValue(connection.key, forHTTPHeaderField: "X-API-Key")
        req.setValue(connection.device, forHTTPHeaderField: "X-Device-ID")
        return req
    }

    private func read<T: Decodable>(_ pair: (Data, URLResponse)) throws -> T {
        let (data, response) = pair
        guard let http = response as? HTTPURLResponse else { throw Problem("服务端响应无效。") }
        guard (200..<300).contains(http.statusCode) else {
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let detail = info?["detail"] as? String
            // FastAPI 的字段校验也返回 422。不能把鉴权头、协议或清单错误误判为整批损坏。
            let invalidMedia = http.value(forHTTPHeaderField: "X-Photo-Error") == "invalid-media"
            let media = http.url?.lastPathComponent == "photos" &&
                (http.statusCode == 413 || (http.statusCode == 422 && invalidMedia))
            throw HTTPFailure(status: http.statusCode, detail: detail ?? "请求被拒绝，请核对服务器和照片格式。",
                              isPhotoError: media)
        }
        do { return try Wire.decode(T.self, from: data) }
        catch { throw Problem("无法读取服务端响应，请检查 v1 接口版本。") }
    }

    private func backoff(after error: Error, retry: Int) async throws {
        try Task.checkCancellation()
        if error is URLError {
            try await NetworkGate.wait(wifiOnly: wifiOnly, seconds: 120)
        }
        try await Task.sleep(for: .seconds(RetryPolicy.delay(retry)))
    }

    private func send<T: Decodable>(_ req: URLRequest, replayable: Bool) async throws -> T {
        var retry = 0
        while true {
            try Task.checkCancellation()
            do { return try read(await session.data(for: req)) }
            catch {
                guard replayable, retry < retries, RetryPolicy.transient(error) else { throw error }
                retry += 1
                try await backoff(after: error, retry: retry)
            }
        }
    }

    func get<T: Decodable>(_ path: String) async throws -> T {
        try await send(request(path, post: false), replayable: true)
    }

    func post<Body: Encodable, Reply: Decodable>(_ path: String, _ value: Body) async throws -> Reply {
        var req = try request(path, post: true)
        let data = try Wire.encode(value)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        return try await send(req, replayable: RetryPolicy.canReplay(path: path, body: data))
    }

    /// 启动刷新和手动保存都要确认协议与任务访问权限，检查结束即释放临时会话。
    static func probe(_ connection: Connection, settings: PerformanceSettings,
                      configuration: URLSessionConfiguration = .ephemeral) async throws -> [ScanTask] {
        let client = Client(connection, settings: settings, configuration: configuration, purpose: .connectionCheck)
        try await client.checkVersion()
        try Task.checkCancellation()
        let list: [ScanTask] = try await client.get("tasks")
        try Task.checkCancellation()
        return list
    }

    /// 首次写入前确认支持持续上传，避免在旧服务端误建任务。
    @discardableResult
    func checkVersion() async throws -> (upload: Int, pending: Int) {
        struct Capability: Decodable { let protocolVersion, maxUploadFiles, maxPendingSize: Int }
        do {
            let value: Capability = try await get("system/info")
            guard value.protocolVersion == 4, value.maxUploadFiles > 0, value.maxPendingSize > 0 else {
                throw Problem("请连接支持协议 4 的照片整理服务端。")
            }
            return (value.maxUploadFiles, value.maxPendingSize)
        } catch let issue as HTTPFailure where issue.status == 404 {
            throw Problem("此服务器尚未启用持续上传，请连接新版服务器。")
        }
    }

    /// 同一执行的后台传输结束后，再向服务器取缺失清单。
    func waitForTransfers(runId: String) async throws {
        #if os(iOS)
        let req = try request("runs/\(runId)/photos", post: true)
        try await BackgroundTransfers.shared.waitForExisting(req)
        #endif
    }

    private func push(_ request: URLRequest, file: URL, retry: Int) async throws -> (Data, URLResponse) {
        #if os(iOS)
        if backgroundUploads {
            return try await BackgroundTransfers.shared.send(request, file: file, retry: retry)
        }
        #endif
        return try await session.upload(for: request, fromFile: file)
    }

    func upload(_ items: [Material], runId: String, folder: URL) async throws -> Int {
        struct Receipt: Decodable { let uploadedCount: Int }
        let path = "runs/\(runId)"
        var req = try request("\(path)/photos", post: true)
        let file: URL
        #if os(iOS)
        if backgroundUploads {
            file = try await BackgroundTransfers.shared.reserveFile()
        } else { file = folder.appendingPathComponent("body") }
        #else
        file = folder.appendingPathComponent("body")
        #endif
        defer { try? FileManager.default.removeItem(at: file) }

        let boundary = UUID().uuidString
        var pending = items
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var bytes = try Multipart.write(pending, to: file, boundary: boundary)
        var retry = 0
        while true {
            try Task.checkCancellation()
            req.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
            do {
                let receipt: Receipt = try read(await push(req, file: file, retry: retry))
                return receipt.uploadedCount
            } catch {
                let conflict = (error as? HTTPFailure)?.status == 409
                guard conflict || RetryPolicy.transient(error) else { throw error }
                let canRetry = !conflict && retry < retries
                if canRetry {
                    retry += 1
                    try await backoff(after: error, retry: retry)
                }
                // 超时可能只是回执丢失，重新查询实际落库的 ID，绝不凭累计张数重发整组。
                let snapshot: Manifest = try await post("\(path)/check", ["local_ids": items.map { $0.metadata.localId }])
                guard snapshot.runId == runId else { throw Problem("上传回执与执行不一致。") }
                let state = try RetryPolicy.reconcile(ids: items.map { $0.metadata.localId },
                                                      all: snapshot.localIds, missing: snapshot.missing,
                                                      failed: snapshot.failedIds)
                let remaining = items.filter { state.remaining.contains($0.metadata.localId) }
                if remaining.isEmpty { return state.received }
                guard canRetry else { throw error }
                if pending.map({ $0.metadata.localId }) != remaining.map({ $0.metadata.localId }) {
                    pending = remaining
                    bytes = try Multipart.write(pending, to: file, boundary: boundary)
                }
            }
        }
    }

    func acknowledge(_ id: String, action: String) async throws {
        struct Receipt: Decodable { let batchId: String }
        guard ["retry", "ack"].contains(action) else { throw Problem("不支持的批次操作。") }
        let req = try request("batches/\(id)/\(action)", post: true)
        var retry = 0
        while true {
            try Task.checkCancellation()
            do {
                let reply: Receipt = try read(await session.data(for: req))
                guard reply.batchId == id else { throw Problem("批次回执不匹配。") }
                return
            } catch {
                let conflict = (error as? HTTPFailure)?.status == 409
                guard conflict || RetryPolicy.transient(error) else { throw error }
                // ACK 可能已被服务端接收。避免重复提交 已运行或已失败的分析。
                let status: BatchStatus = try await get("batches/\(id)/status")
                if status.status == "SYNCED" { return }
                if action == "retry", ["QUEUED", "RUNNING_L1", "RUNNING_L2", "READY"].contains(status.status) {
                    return
                }
                guard !conflict, retry < retries,
                      action == "ack", status.status == "READY" else { throw error }
                retry += 1
                try await backoff(after: error, retry: retry)
            }
        }
    }
}
