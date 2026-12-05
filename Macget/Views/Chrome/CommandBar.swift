import SwiftUI

extension Notification.Name {
    /// ⌘K: focus the command bar.
    static let focusCommandBar = Notification.Name("Macget.focusCommandBar")
    /// Paste with no text field focused: fill the command bar.
    static let pasteIntoCommandBar = Notification.Name("Macget.pasteIntoCommandBar")
}

/// One field for links, magnets and search. It reads a pasted link before the
/// user commits and shows type, size, whether it resumes and the connection
/// count, with a Download button inside the bar. The chevron (or ⌘N) opens the
/// add options.
struct CommandBar: View {
    @Environment(\.theme) private var theme
    @Environment(\.motion) private var motion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Bindable var model: CommandBarModel
    let add: (URL) -> Void
    let addOptions: () -> AnyView
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.muted)
            TextField("", text: $model.text, prompt: Text("Paste a link, magnet or search…").foregroundStyle(theme.muted))
                .textFieldStyle(.plain)
                .font(Theme.Typeface.body)
                .foregroundStyle(theme.text)
                .focused($focused)
                .onChange(of: model.text) { _, _ in model.textChanged() }
                .onSubmit(submit)
                .accessibilityLabel("Command bar")
            trailing
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: Theme.Size.commandHeight)
        .frame(maxWidth: Theme.Size.commandMaxWidth)
        .background { surface }
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.command, style: .continuous)
            .strokeBorder(theme.stroke.opacity(0.85)))
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.command))
        .onTapGesture { focused = true }
        .popover(isPresented: $model.isExpanded, arrowEdge: .bottom) {
            addOptions().themedRoot()
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusCommandBar)) { _ in focused = true }
        .onReceive(NotificationCenter.default.publisher(for: .openAddDownload)) { _ in
            withAnimation(motion.animation(.heroExpand)) { model.isExpanded = true }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("commandBar")
    }

    @ViewBuilder
    private var surface: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.command, style: .continuous)
        if reduceTransparency {
            shape.fill(theme.raised)
        } else {
            shape.fill(theme.raised.opacity(0.78))
                .glassEffect(.regular, in: .rect(cornerRadius: Theme.Radius.command))
                .overlay(alignment: .top) {
                    shape.inset(by: 0.5).stroke(LinearGradient(colors: [theme.highlight, .clear],
                                                               startPoint: .top, endPoint: .init(x: 0.5, y: 0.2)),
                                                lineWidth: 1)
                }
                .shadow(color: theme.shadow.opacity(0.5), radius: 8, y: 6)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch model.phase {
        case .idle, .searching:
            if model.phase == .idle {
                Text("⌘K")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.muted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 6).fill(theme.surface))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.stroke))
                    .accessibilityHidden(true)
            } else {
                Text("Searching the library")
                    .font(Theme.Typeface.meta).foregroundStyle(theme.muted).lineLimit(1)
            }
            chevron
        case .detecting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Reading link…").font(Theme.Typeface.meta).foregroundStyle(theme.muted)
            }
            .transition(chipTransition)
            downloadButton
            chevron
        case .detected(_, let d):
            detectionChip(d).transition(chipTransition)
            downloadButton
            chevron
        case .unreachable:
            Text("Couldn't read the link")
                .font(Theme.Typeface.meta).foregroundStyle(theme.muted).lineLimit(1)
                .transition(chipTransition)
            downloadButton
            chevron
        }
    }

    private var chipTransition: AnyTransition {
        motion.reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
    }

    private func detectionChip(_ d: LinkDetection) -> some View {
        var parts: [String] = []
        if let size = d.sizeText { parts.append(size) }
        if let r = d.resumable { parts.append(r ? "resumable" : "won't resume") }
        if let c = d.connections { parts.append("\(c) conn") }
        return HStack(spacing: 8) {
            Text(d.typeLabel).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.text)
            if !parts.isEmpty {
                Text(parts.joined(separator: " · ")).font(Theme.Typeface.meta).foregroundStyle(theme.muted)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var downloadButton: some View {
        Button("Download", action: submit)
            .buttonStyle(.moon(.primary, compact: true))
            .keyboardShortcut(.defaultAction)
    }

    private var chevron: some View {
        Button {
            withAnimation(motion.animation(.heroExpand)) { model.isExpanded.toggle() }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.muted)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Add options (⌘N)")
        .accessibilityLabel("Add options")
    }

    private func submit() {
        guard let url = model.addableURL else { return }
        add(url)
        withAnimation(motion.animation(.cardEnter)) { model.clear() }
    }
}
