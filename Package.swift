// swift-tools-version: 5.9
import PackageDescription

// 纯 Foundation 逻辑由 macOS 上的 swift test 验证，无需启动模拟器或访问真实图库。
let package = Package(
    name: "CuratorCore",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "CuratorCore", path: "Core"),
        .testTarget(name: "CuratorCoreTests", dependencies: ["CuratorCore"], path: "Tests",
                    resources: [.process("Fixtures")])
    ]
)
