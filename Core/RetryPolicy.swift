import Foundation

struct HTTPFailure: LocalizedError {
    let status: Int
    let detail: String
    var isPhotoError = false
    var errorDescription: String? {
        if status == 401 { return "认证失败，请检查 API Key。" }
        return "HTTP \(status) · \(detail.prefix(240))"
    }
}

enum RetryPolicy {
    /// 计数只作进度展示。并发请求可能乱序返回，补传必须比较照片 ID 差集。
    static func reconcile(ids: [String], all: [String], missing: [String], failed: [String]) throws
        -> (remaining: Set<String>, received: Int) {
        let group = Set(ids)
        let known = Set(all)
        let pending = Set(missing)
        // 回执丢失后，Stage 1 可能已经隔离了本组中的坏图。它们已处理，只补传 missing。
        let rejected = Set(failed)
        guard !group.isEmpty, known.count == all.count, group.count == ids.count,
              pending.count == missing.count, rejected.count == failed.count,
              group.isSubset(of: known), pending.isSubset(of: known), rejected.isSubset(of: known),
              pending.isDisjoint(with: rejected) else {
            throw Problem("批次成员或失败记录已变化，请重新进入任务。")
        }
        return (group.intersection(pending), all.count - pending.count - rejected.count)
    }

    static func transient(_ error: Error) -> Bool {
        if let http = error as? HTTPFailure {
            return [408, 429, 500, 502, 503, 504].contains(http.status)
        }
        guard let url = error as? URLError else { return false }
        switch url.code {
        case .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet,
             .cannotFindHost, .dnsLookupFailed, .timedOut, .dataNotAllowed:
            return true
        default: return false
        }
    }

    /// 只重放服务端明确具有幂等性的接口；草稿替换中断时需重新查询当前版本和断点。
    static func canReplay(path: String, body: Data) -> Bool {
        let parts = path.split(separator: "/")
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        func hasToken(_ field: String) -> Bool {
            guard let value = json[field] as? String else { return false }
            return !value.isEmpty
        }
        if path == "tasks" { return hasToken("request_id") }
        guard parts.count == 3 else { return false }
        switch (parts[0], parts[2]) {
        case ("tasks", "runs"), ("runs", "retry"), ("runs", "manifest"):
            return hasToken("generation")
        case ("runs", "check"), ("runs", "failures"),
             ("tasks", "albums"):
            return true
        default:
            return false
        }
    }

    static func delay(_ retry: Int) -> Int {
        min(30, 1 << min(5, max(1, retry)))
    }
}
