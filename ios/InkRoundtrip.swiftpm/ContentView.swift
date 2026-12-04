import SwiftUI
import UIKit

/// One window. The canvas (a single UIView with a single tool picker) is shown by the first window
/// only; if iPadOS opens a second window of this app, that one shows a note and asks to be closed.
struct ContentView: View {
    @ObservedObject var model: BoardModel
    @Environment(\.scenePhase) private var scenePhase
    /// Identity of this window (kept for the window's lifetime).
    @State private var windowToken = UUID()
    /// nil until this window has asked whether it owns the canvas.
    @State private var ownsCanvas: Bool? = nil

    var body: some View {
        // A ZStack (not a Group): its appear/disappear fire once for the window, not per branch.
        ZStack {
            switch ownsCanvas {
            case .some(true):
                BoardScreen(model: model)
            case .some(false):
                SecondWindowNote()
            case .none:
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            }
        }
        .onAppear {
            let token = windowToken
            ownsCanvas = model.claimWindow(token)
            if ownsCanvas == false {
                // If SwiftUI rebuilt this window's view and the old one has not let go yet, it will in a
                // moment: ask once more before treating this as a second window.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if model.claimWindow(token) {
                        ownsCanvas = true
                    }
                }
            }
        }
        .onDisappear {
            model.releaseWindow(windowToken)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if ownsCanvas != true && newPhase == .active && model.claimWindow(windowToken) {
                ownsCanvas = true   // the first window was closed: this one takes over
            }
            if ownsCanvas == true {
                model.scenePhaseChanged(newPhase)   // only the owning window drives saving and polling
            }
        }
    }
}

/// Shown in a second window: this app works in one window only.
struct SecondWindowNote: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.on.rectangle.slash")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(L.t("手写板只能开一个窗口", "InkRoundtrip uses one window only"))
                .font(.title3.weight(.semibold))
            Text(L.t("请回到第一个窗口写字；这个窗口会自动关闭。", "Please write in the first window; this one will close by itself."))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .background(SceneCloser())
    }
}

/// Asks iPadOS to close the window this view is in, a second later, and only if the app really has
/// another window (it never closes the app's only window).
struct SceneCloser: UIViewRepresentable {
    final class CloserView: UIView {
        private var asked = false
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard !asked, window != nil else { return }
            asked = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self = self, let scene = self.window?.windowScene,
                      UIApplication.shared.connectedScenes.count > 1 else { return }
                UIApplication.shared.requestSceneSessionDestruction(scene.session, options: nil, errorHandler: nil)
            }
        }
    }

    func makeUIView(context: Context) -> CloserView {
        return CloserView()
    }

    func updateUIView(_ uiView: CloserView, context: Context) {
    }
}

struct BoardScreen: View {
    @ObservedObject var model: BoardModel
    @State private var confirmClear = false
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model, confirmClear: $confirmClear, showSettings: $showSettings)
            if model.pageId != nil, model.saveState == .offline || model.localFailed, let problem = model.connectProblem {
                ProblemStrip(text: problem)
            }
            ZStack(alignment: .top) {
                CanvasHost(canvas: model.canvas)
                    .ignoresSafeArea(.container, edges: .bottom)
                if model.pageId == nil {
                    ConnectBanner(model: model, showSettings: $showSettings)
                        .padding(.top, 56)
                        .padding(.horizontal, 24)
                }
                if let text = model.toast {
                    ToastView(text: text)
                        .padding(.top, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: model.toast)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .alert(L.t("清空这一页？", "Clear this page?"), isPresented: $confirmClear) {
            Button(L.t("清空", "Clear"), role: .destructive) {
                model.clearPage()
                model.reclaimToolPicker()
            }
            Button(L.t("取消", "Cancel"), role: .cancel) {
                model.reclaimToolPicker()
            }
        } message: {
            Text(L.t("清空后可以点「撤销」恢复。", "You can undo this."))
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            model.reclaimToolPicker()
        }) {
            SettingsView(model: model)
        }
        .onChange(of: showSettings) { _, shown in
            if shown {
                model.releaseFocus()
            }
        }
    }
}

// MARK: - Top bar

/// Pen, colours, widths, eraser and lasso are in the system tool picker at the bottom; the bar keeps
/// only what PencilKit does not provide: undo/redo/clear, pages, the annotation layer, status, settings.
struct TopBar: View {
    @ObservedObject var model: BoardModel
    @Binding var confirmClear: Bool
    @Binding var showSettings: Bool

    private var editDisabled: Bool { model.pageId == nil || model.busy }

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                IconButton(symbol: "arrow.uturn.backward", label: L.t("撤销", "Undo")) {
                    model.undo()
                }
                IconButton(symbol: "arrow.uturn.forward", label: L.t("重做", "Redo")) {
                    model.redo()
                }
                IconButton(symbol: "trash", label: L.t("清空本页", "Clear page"), tint: .red) {
                    confirmClear = true
                }
            }
            .disabled(editDisabled)

            Spacer(minLength: 8)

            PageSwitcher(model: model)
                .disabled(editDisabled)

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                OverlayToggle(isOn: model.showOverlay, hasOverlay: model.hasOverlay,
                              stale: model.overlayStale, label: model.overlayLabel) {
                    model.showOverlay.toggle()
                }
                .disabled(model.pageId == nil)
                StatusPill(state: model.localFailed ? .offline : model.saveState, text: model.statusText)
                IconButton(symbol: "gearshape", label: L.t("设置", "Settings")) {
                    showSettings = true
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 52)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: 0.5)
        }
    }
}

/// A plain SF Symbol button with a 44 pt touch target.
struct IconButton: View {
    let symbol: String
    let label: String
    var tint: Color = .primary
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(isEnabled ? tint : Color.secondary.opacity(0.5))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// ‹  第 3 / 5 页  ›  ＋
struct PageSwitcher: View {
    @ObservedObject var model: BoardModel
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 2) {
            IconButton(symbol: "chevron.left", label: L.t("上一页", "Previous page")) {
                model.goPrevious()
            }
            VStack(spacing: 0) {
                Text(model.pagePosition)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                Text(model.pageId ?? "—")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 86)
            IconButton(symbol: "chevron.right", label: L.t("下一页", "Next page")) {
                model.goNext()
            }
            Divider()
                .frame(height: 22)
                .padding(.horizontal, 2)
            IconButton(symbol: "plus", label: L.t("新页", "New page")) {
                model.newPage()
            }
        }
        .padding(.horizontal, 4)
        .background(
            Capsule().fill(Color(uiColor: .tertiarySystemFill))
        )
        .opacity(isEnabled ? 1 : 0.6)
    }
}

/// Shows / hides the red annotations; a red dot when there are any, an orange one and
/// "旧批注" when they were made for an older version of the page (then they are drawn faded).
struct OverlayToggle: View {
    let isOn: Bool
    let hasOverlay: Bool
    let stale: Bool
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isOn ? "eye" : "eye.slash")
                    .font(.system(size: 15, weight: .medium))
                Text(label)
                    .font(.system(size: 15, weight: .medium))
                if hasOverlay {
                    Circle()
                        .fill(stale ? Color.orange : Color.red)
                        .frame(width: 7, height: 7)
                }
            }
            .foregroundStyle(isOn ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(
                Capsule().fill(isOn ? Color.accentColor : Color(uiColor: .tertiarySystemFill))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isOn ? L.t("隐藏批注", "Hide marks") : L.t("显示批注", "Show marks"))
    }
}

struct StatusPill: View {
    let state: SaveState
    let text: String

    private var color: Color {
        switch state {
        case .saved:
            return .green
        case .saving:
            return .orange
        case .connecting:
            return .gray
        case .offline:
            return .red
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Capsule().fill(color.opacity(0.12)))
    }
}

/// One red line under the bar saying exactly why the Mac is not answering.
struct ProblemStrip: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(text)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.system(size: 13))
        .foregroundStyle(Color.red)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color.red.opacity(0.08))
    }
}

// MARK: - Banner and toast

struct ConnectBanner: View {
    @ObservedObject var model: BoardModel
    @Binding var showSettings: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: model.connectProblem == nil ? "antenna.radiowaves.left.and.right" : "wifi.exclamationmark")
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(model.connectProblem == nil ? Color.secondary : Color.red)
            Text(model.connectProblem == nil ? L.t("正在连接电脑…", "Connecting to the computer…") : L.t("连不上电脑", "Cannot reach the computer"))
                .font(.title3.weight(.semibold))
            Text(model.serverURL)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
            if let problem = model.connectProblem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(Color.red)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            Text(L.t("电脑上要先运行 server.py --lan，iPad 和电脑连同一个 Wi-Fi。", "Run server.py --lan on the computer, with the iPad and computer on the same Wi-Fi."))
                .font(.footnote)
                .foregroundStyle(.secondary)
            if model.hasRescue {
                Text(L.t("有没传上去的笔迹（已存在 iPad 上），连上后会放到新的一页。", "Some ink has not been uploaded yet (it is saved on the iPad); it will go onto a new page once connected."))
                    .font(.footnote)
                    .foregroundStyle(Color.orange)
            }
            HStack(spacing: 12) {
                Button(L.t("重试", "Retry")) {
                    model.retryConnect()
                }
                .buttonStyle(.borderedProminent)
                Button(L.t("设置", "Settings")) {
                    showSettings = true
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .padding(.top, 4)
        }
        .padding(28)
        .frame(maxWidth: 520)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(uiColor: .systemBackground))
                .shadow(color: Color.black.opacity(0.12), radius: 18, x: 0, y: 6)
        )
    }
}

struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 3)
    }
}

// MARK: - Canvas bridge

struct CanvasHost: UIViewRepresentable {
    let canvas: BoardCanvasView

    func makeUIView(context: Context) -> BoardCanvasView {
        return canvas
    }

    func updateUIView(_ uiView: BoardCanvasView, context: Context) {
    }
}
