import Foundation
import Darwin

/// 记录各阶段占用的实际墙钟时间。重叠的预上传计入等待当前批分析的时间，不重复累加。
struct PerformanceMeter {
    private var lastStage: String?
    private var since = Date()
    private var elapsed: [String: TimeInterval] = [:]
    private var peakResident = 0
    private var lastMemorySample = Date.distantPast

    mutating func record(_ stage: String?) -> String {
        let now = Date()
        if let lastStage { elapsed[lastStage, default: 0] += max(0, now.timeIntervalSince(since)) }
        lastStage = stage
        since = now
        if now.timeIntervalSince(lastMemorySample) >= 1 {
            lastMemorySample = now
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { value in
                value.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            if result == KERN_SUCCESS { peakResident = max(peakResident, Int(info.resident_size)) }
        }
        var parts = ["清单", "上传", "分析", "同步"].compactMap { key in
            elapsed[key].map { "\(key) \(Int($0)) 秒" }
        }
        if peakResident > 0 { parts.append("内存峰值 \(peakResident / 1_048_576) MiB") }
        return parts.joined(separator: " · ")
    }
}
