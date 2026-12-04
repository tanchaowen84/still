import AppKit
import SwiftUI

@MainActor
final class StatusPopover: ObservableObject {
    @Published var status = "已暂停"
    @Published var action = "继续"
    @Published var active = false
    @Published fileprivate var pointerX: CGFloat = 116

    private let size = NSSize(width: 232, height: 73)
    private var panel: NSPanel?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var anchor = NSRect.zero

    func toggle(at button: NSStatusBarButton, changeRecording: @escaping () -> Void, openContext: @escaping () -> Void) {
        if panel?.isVisible == true { close(); return }
        guard let window = button.window, let screen = window.screen else { return }
        anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let frame = screen.visibleFrame.insetBy(dx: 8, dy: 0)
        let x = min(max(anchor.midX - size.width / 2, frame.minX), frame.maxX - size.width)
        pointerX = anchor.midX - x
        let panel = panel ?? makePanel(changeRecording: changeRecording, openContext: openContext)
        panel.setFrameOrigin(NSPoint(x: x, y: anchor.minY - size.height - 1))
        panel.orderFrontRegardless()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.close(); return nil }
            } else if let panel = self.panel, !panel.frame.contains(NSEvent.mouseLocation),
                      !self.anchor.contains(NSEvent.mouseLocation) {
                self.close()
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
    }

    func close() {
        panel?.orderOut(nil)
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
    }

    private func makePanel(changeRecording: @escaping () -> Void, openContext: @escaping () -> Void) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.contentView = NSHostingView(rootView: StatusPopoverView(state: self, changeRecording: changeRecording, openContext: openContext))
        self.panel = panel
        return panel
    }
}

private struct StatusPopoverView: View {
    @ObservedObject var state: StatusPopover
    var changeRecording: () -> Void
    var openContext: () -> Void
    @Environment(\.displayScale) private var scale
    private let ink = Color(red: 0.15, green: 0.19, blue: 0.25)
    private let quiet = Color(red: 0.33, green: 0.39, blue: 0.47)
    private let accent = Color(red: 0.27, green: 0.39, blue: 0.54)
    private let paper = Color(red: 0.98, green: 0.99, blue: 1)
    private let actionFill = Color(red: 0.93, green: 0.95, blue: 0.98)

    var body: some View {
        let outline = StatusPopoverOutline(pointerX: state.pointerX)
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.active ? accent : quiet.opacity(0.63))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(state.status)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(quiet)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(action: changeRecording) {
                    Text(state.action).font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                }.buttonStyle(StatusPopoverButton())
            }
            .padding(.leading, 3)
            .frame(height: 24)
            Button(action: openContext) {
                HStack {
                    Text("打开 Still").font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(actionFill, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }.buttonStyle(StatusPopoverButton())
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 10)
        .padding(.top, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            outline.fill(paper)
                .overlay { outline.stroke(quiet.opacity(0.24), lineWidth: 1 / scale) }
        }
    }
}

private struct StatusPopoverButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.52 : 1)
            .contentShape(Rectangle())
    }
}

private struct StatusPopoverOutline: Shape {
    let pointerX: CGFloat

    func path(in rect: CGRect) -> Path {
        let left = rect.minX + 0.5, right = rect.maxX - 0.5
        let top = rect.minY + 6.5, bottom = rect.maxY - 0.5
        let radius: CGFloat = 10
        let pointer = min(max(pointerX, left + radius + 9), right - radius - 9)
        return Path { path in
            path.move(to: CGPoint(x: left + radius, y: top))
            path.addLine(to: CGPoint(x: pointer - 9, y: top))
            path.addQuadCurve(to: CGPoint(x: pointer - 6, y: top - 2), control: CGPoint(x: pointer - 7, y: top))
            path.addLine(to: CGPoint(x: pointer - 1, y: 1.5))
            path.addQuadCurve(to: CGPoint(x: pointer + 1, y: 1.5), control: CGPoint(x: pointer, y: 0))
            path.addLine(to: CGPoint(x: pointer + 6, y: top - 2))
            path.addQuadCurve(to: CGPoint(x: pointer + 9, y: top), control: CGPoint(x: pointer + 7, y: top))
            path.addLine(to: CGPoint(x: right - radius, y: top))
            path.addQuadCurve(to: CGPoint(x: right, y: top + radius), control: CGPoint(x: right, y: top))
            path.addLine(to: CGPoint(x: right, y: bottom - radius))
            path.addQuadCurve(to: CGPoint(x: right - radius, y: bottom), control: CGPoint(x: right, y: bottom))
            path.addLine(to: CGPoint(x: left + radius, y: bottom))
            path.addQuadCurve(to: CGPoint(x: left, y: bottom - radius), control: CGPoint(x: left, y: bottom))
            path.addLine(to: CGPoint(x: left, y: top + radius))
            path.addQuadCurve(to: CGPoint(x: left + radius, y: top), control: CGPoint(x: left, y: top))
            path.closeSubpath()
        }
    }
}
