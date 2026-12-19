import Foundation

/// 这些值只限制本机资源。分析批次上限由服务端任务决定，预上传窗口在创建执行时固定。
struct PerformanceSettings: Codable, Equatable {
    var quickReads = 4
    var hdReads = 2
    var liveReads = 1
    var quickUploads = 2
    var hdUploads = 2
    var liveUploads = 1
    var quickGroup = 8
    var quickPreload = 32
    var hdPreload = 4
    var livePreload = 2
    var prefetchBatches = 0
    var maxRetries = 3
    var wifiOnly = true
    var backgroundUploads = false
    var allowBackgroundProcessing = false
    var incrementalHistory = true
    var notifications = false
    var liveActivity = true
    var isolateFailures = true
    var pollSeconds = 1.5
    var stallSeconds = 600
    var mode: Mode = .quick

    func forMode(_ selected: Mode) -> Self {
        var copy = self
        copy.mode = selected
        return copy
    }

    var readConcurrency: Int {
        switch mode {
        case .quick: return quickReads
        case .hd: return hdReads
        case .live: return liveReads
        }
    }

    var uploadConcurrency: Int {
        switch mode {
        case .quick: return quickUploads
        case .hd: return hdUploads
        case .live: return liveUploads
        }
    }

    var preload: Int {
        switch mode {
        case .quick: return quickPreload
        case .hd: return hdPreload
        case .live: return livePreload
        }
    }

    var groupSize: Int { mode == .quick ? quickGroup : 1 }
}

/// 进度变化立刻恢复正常频率，连续相同逐步退避，长期无变化只提醒，不重复提交。
struct PollingClock {
    private var last: String?
    private var since = Date()
    private var repetitions = 0

    mutating func tick(_ status: BatchStatus, settings: PerformanceSettings, now: Date = Date()) -> (seconds: Double, stalled: Bool) {
        let key = "\(status.status)-\(status.progress)"
        if last == key {
            repetitions += 1
        } else {
            since = now
            repetitions = 0
            last = key
        }
        return (min(12, settings.pollSeconds * pow(2, Double(min(3, repetitions / 4)))),
                now.timeIntervalSince(since) >= Double(settings.stallSeconds))
    }
}
