import SwiftUI

struct ContentView: View {
    @ObservedObject var viewModel: RelayViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Huan").font(.title3.weight(.semibold))
                Spacer(minLength: 0)
                RelayMenu(viewModel: viewModel)
            }
            route
            status
            mainButton
        }
        .padding(20)
        .onAppear {
            viewModel.updateSources()
            viewModel.refresh(preservingError: true)
        }
    }

    private var route: some View {
        VStack(spacing: 0) {
            routeRow("音频来源", icon: "music.note") { SourceMenu(viewModel: viewModel) }
            Divider()
            routeRow("输出设备", icon: viewModel.outputSymbolName) {
                Text(viewModel.outputDetail).lineLimit(1).truncationMode(.middle).help(viewModel.outputDetail)
                if viewModel.outputState != .ready {
                    Image(systemName: viewModel.outputState.symbolName)
                        .foregroundStyle(viewModel.outputState.color)
                        .accessibilityLabel(viewModel.outputState.accessibilityDescription)
                }
            }
        }
        .padding(.horizontal, 14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func routeRow<Detail: View>(_ title: String, icon: String, @ViewBuilder detail: () -> Detail) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20).accessibilityHidden(true)
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            detail()
        }
        .font(.callout)
        .frame(height: 42)
    }

    private var statusText: String {
        if viewModel.isBusy { return viewModel.operationLabel }
        guard viewModel.isRelaying else { return "已停止" }
        if viewModel.suggestsPermission { return "无声音" }
        return viewModel.isIdle ? "等待播放" : "正在中转"
    }

    private var statusColor: Color {
        if viewModel.isBusy || viewModel.suggestsPermission { return .orange }
        if viewModel.isRelaying { return viewModel.isIdle ? .secondary : .green }
        return viewModel.message?.kind == .error ? .red : .secondary
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(statusText).font(.callout.weight(.medium))
                Spacer(minLength: 0)
                if viewModel.isRelaying && !viewModel.isIdle && !viewModel.isBusy {
                    BufferLabel(meters: viewModel.meters)
                }
            }
            LevelBars(meters: viewModel.meters)
            if viewModel.suggestsPermission {
                Text("录音权限可能未开启")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            } else if let message = viewModel.message, message.kind == .error || !viewModel.isRelaying {
                Label(message.text, systemImage: message.kind.symbolName)
                    .foregroundStyle(message.kind.color)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            } else if viewModel.autoPaused && viewModel.autoStart {
                Text("自动启停已暂停").font(.caption).foregroundStyle(.secondary)
                    .help("重新连接耳机后恢复")
            }
        }
    }

    @ViewBuilder
    private var mainButton: some View {
        if viewModel.suggestsPermission {
            Button { viewModel.openPrivacySettings() } label: { buttonLabel("打开系统设置") }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        } else if viewModel.isRelaying && viewModel.isIdle && !viewModel.isBusy {
            Button { viewModel.toggleRelay() } label: { buttonLabel("停止中转") }
                .buttonStyle(.bordered)
                .controlSize(.large)
        } else {
            Button { viewModel.toggleRelay() } label: { buttonLabel(viewModel.isRelaying ? "停止中转" : "开始中转") }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!viewModel.canToggleRelay)
        }
    }

    private func buttonLabel(_ title: String) -> some View {
        Text(title).frame(maxWidth: .infinity, minHeight: 24)
    }
}

/// 随电平采样实时更新，每秒约 8 次。
struct BufferLabel: View {
    @ObservedObject var meters: RelayMeters

    var body: some View {
        Text(String(format: "缓冲 %.0f ms", meters.bufferedMilliseconds))
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .help("不含蓝牙延迟")
    }
}

/// 把每秒约 8 次的电平采样补成逐帧连续的数值。
final class LevelSmoother {
    private(set) var value: CGFloat = 0
    private var last: Date?

    func step(to target: CGFloat, at date: Date) -> CGFloat {
        let elapsed = min(0.1, max(0, date.timeIntervalSince(last ?? date)))
        last = date
        let response = target > value ? 0.06 : 0.14
        value += (target - value) * CGFloat(1 - exp(-elapsed / response))
        return value
    }
}

/// 竖条位置固定，整体高度跟随真实音量；各条之间的起伏是装饰，不代表频谱。
/// 只有这里订阅高频电平。面板不可见或静音时停止逐帧绘制。
struct LevelBars: View {
    @ObservedObject var meters: RelayMeters
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var smoother = LevelSmoother()
    @State private var isVisible = false
    private static let count = 44

    var body: some View {
        let target = meters.level
        let isStill = reduceMotion || !isVisible || target < 0.004
        TimelineView(.animation(paused: isStill)) { timeline in
            let level = isStill ? target : smoother.step(to: target, at: timeline.date)
            let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                Self.draw(level: level, time: time, in: &context, size: size)
            }
        }
        .frame(height: 28)
        .background(WindowVisibility(isVisible: $isVisible))
        .accessibilityElement()
        .accessibilityLabel("音频电平")
        .accessibilityValue("\(Int(target * 100))%")
    }

    private static func draw(level: CGFloat, time: Double, in context: inout GraphicsContext, size: CGSize) {
        let gap: CGFloat = 3
        let width = (size.width - gap * CGFloat(count - 1)) / CGFloat(count)
        let color: Color = level > 0.03 ? .green : .secondary.opacity(0.35)
        for i in 0..<count {
            let x = Double(i)
            let envelope = 0.35 + 0.65 * sin(.pi * (x + 0.5) / Double(count))
            let ripple = 0.55 + 0.45 * sin(time * 3.85 + x * 0.9) * sin(time * 2.44 + x * 0.37)
            let height = 3 + max(0, min(1, level * envelope * ripple)) * (size.height - 3)
            let bar = CGRect(x: CGFloat(i) * (width + gap), y: (size.height - height) / 2, width: width, height: height)
            context.fill(Path(roundedRect: bar, cornerRadius: width / 2), with: .color(color))
        }
    }
}

/// 菜单栏面板关闭后视图可能仍然存在，用窗口遮挡状态判断是否真的可见。
struct WindowVisibility: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onChange = { isVisible = $0 }
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        var onChange: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map { window in
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.report() } }
            }
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        private func report() { onChange?(window?.occlusionState.contains(.visible) ?? false) }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}

struct SourceMenu: View {
    @ObservedObject var viewModel: RelayViewModel

    var body: some View {
        Menu {
            Picker("音频来源", selection: Binding(get: { viewModel.selectedID }, set: { viewModel.selectSource($0) })) {
                Text(RelayViewModel.autoTitle).tag(SourceProcessMatcher.automatic)
                Divider()
                ForEach(SourceProcessMatcher.players + viewModel.otherSourceIDs, id: \.self) {
                    Text(viewModel.sources[$0] ?? $0).tag($0)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if !viewModel.followsMusic && !viewModel.isRelaying {
                Divider()
                Button("打开\(viewModel.selectedName)") { viewModel.openSource() }
            }
        } label: {
            HStack(spacing: 6) {
                Text(viewModel.sourceSummary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(viewModel.isBusy || viewModel.isRefreshing)
        .accessibilityLabel("音频来源，\(viewModel.sourceSummary)")
        .help("选择音频来源")
    }
}

struct RelayMenu: View {
    @ObservedObject var viewModel: RelayViewModel

    var body: some View {
        Menu {
            if viewModel.suggestsPermission {
                Button("停止中转", systemImage: "stop") { viewModel.toggleRelay() }
                Divider()
            }
            Toggle("耳机自动启停", isOn: $viewModel.autoStart)
            Divider()
            Button("运行详情", systemImage: "info.circle") {
                AuxiliaryWindows.shared.show("运行详情") { DetailsWindow(viewModel: viewModel, meters: viewModel.meters) }
            }
            Divider()
            Button("关于", systemImage: "gearshape") { AuxiliaryWindows.shared.showAbout() }
            Button("退出", systemImage: "power") { viewModel.quitApplication() }.keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis").font(.title3).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("更多选项")
        .help("更多选项")
    }
}

struct DetailsWindow: View {
    @ObservedObject var viewModel: RelayViewModel
    @ObservedObject var meters: RelayMeters

    private var source: String {
        let playing = viewModel.streamLabel
        return viewModel.isRelaying && viewModel.followsMusic && !playing.isEmpty ? playing : viewModel.sourceSummary
    }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 10) {
            row("音频来源", source)
            row("输出设备", viewModel.outputDetail)
            row("软件缓冲", viewModel.isRelaying ? String(format: "%.0f ms", meters.bufferedMilliseconds) : "—")
                .help("不含蓝牙延迟")
            if meters.droppedFrameCount > 0 { row("丢帧", String(meters.droppedFrameCount)) }
            if let detail = viewModel.errorDetail { row("错误信息", detail) }
        }
        .padding(20)
        .frame(width: 320, alignment: .leading)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit().textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension RelayViewModel.CheckState {
    var symbolName: String {
        switch self {
        case .ready: "checkmark.circle"
        case .warning: "exclamationmark.circle"
        case .unavailable: "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .ready: .green
        case .warning: .orange
        case .unavailable: .secondary
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .ready: "就绪"
        case .warning: "警告"
        case .unavailable: "不可用"
        }
    }
}

private extension RelayViewModel.Message.Kind {
    var symbolName: String {
        switch self {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }
}
