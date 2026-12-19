import Foundation

/// 小图保留一份压缩后的 JPEG。高清主图和 MOV 只传递文件引用。
struct Material {
    enum Still {
        case jpeg(Data)
        case file(URL)
    }

    let metadata: Metadata
    let still: Still
    let video: URL?

    init(metadata: Metadata, still: URL, video: URL?) {
        self.metadata = metadata
        self.still = .file(still)
        self.video = video
    }

    init(metadata: Metadata, jpeg: Data) {
        self.metadata = metadata
        self.still = .jpeg(jpeg)
        self.video = nil
    }

    var byteCount: Int {
        func size(_ file: URL) -> Int {
            (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        let movie = video.map(size) ?? 0
        switch still {
        case .jpeg(let data): return data.count + movie
        case .file(let file): return size(file) + movie
        }
    }
}

enum Multipart {
    /// 直接生成 URLSession 可复用的请求体；网络重试无需再次导出素材。
    static func write(_ items: [Material], to url: URL, boundary: String) throws -> Int {
        try Data().write(to: url)
        let body = try FileHandle(forWritingTo: url)
        defer { try? body.close() }
        func line(_ value: String) throws {
            try body.write(contentsOf: Data((value + "\r\n").utf8))
        }
        func attach(_ source: Material.Still, field: String, name: String) throws {
            try Task.checkCancellation()
            try line("--\(boundary)")
            try line("Content-Disposition: form-data; name=\"\(field)\"; filename=\"\(name)\"")
            try line("Content-Type: application/octet-stream")
            try line("")
            switch source {
            case .jpeg(let data):
                try body.write(contentsOf: data)
            case .file(let file):
                let input = try FileHandle(forReadingFrom: file)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 128 * 1024), !chunk.isEmpty {
                    try Task.checkCancellation()
                    try body.write(contentsOf: chunk)
                }
            }
            try line("")
        }

        try line("--\(boundary)")
        try line("Content-Disposition: form-data; name=\"metadata\"")
        try line("")
        try body.write(contentsOf: Wire.encode(items.map(\.metadata)))
        try line("")
        for (index, item) in items.enumerated() {
            try attach(item.still, field: "files", name: "\(index).img")
            if let video = item.video {
                try attach(.file(video), field: "video", name: "\(index).mov")
            }
        }
        try line("--\(boundary)--")
        return Int(try body.offset())
    }
}
