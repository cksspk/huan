import Foundation

/// errorDescription 是界面短语，technicalDetail 只在运行详情里显示。
enum RelayError: LocalizedError {
    case unsupportedMac
    case sourceNotRunning
    case sourceReplaced(String)
    case noOutputDevice
    case outputChanged(String)
    case unsupportedTapFormat(String)
    case rendererFailed(String)
    case captureFailed(String)
    case cleanupFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedMac: "仅支持 Apple 芯片 Mac"
        case .sourceNotRunning: "未检测到播放"
        case .sourceReplaced: "音频来源已断开"
        case .noOutputDevice: "无输出设备"
        case .outputChanged: "输出设备已更换"
        case .unsupportedTapFormat: "音频格式不支持"
        case .rendererFailed: "音频播放中断"
        case .captureFailed: "音频接收中断"
        case .cleanupFailed: "音频通道释放失败，需重启应用"
        }
    }

    var technicalDetail: String? {
        switch self {
        case .unsupportedMac, .sourceNotRunning, .noOutputDevice: nil
        case .sourceReplaced(let detail), .outputChanged(let detail), .unsupportedTapFormat(let detail),
             .rendererFailed(let detail), .captureFailed(let detail), .cleanupFailed(let detail): detail
        }
    }
}
