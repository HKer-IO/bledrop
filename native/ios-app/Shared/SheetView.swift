import SwiftUI
import BledropShare

/// What the sheet shows and what its taps do. `SheetController` owns it.
@MainActor
final class SheetModel: ObservableObject {
    @Published var screen = Screen()
    /// The header can be tapped to edit what is shared.
    @Published var edits = false
    /// The field is up in place of a share: its text, and whether it is a secret.
    @Published var editor: Editor?
    /// Counts flips of the lock, so the header can show that it changed.
    @Published var flips = 0

    struct Editor: Equatable {
        var text: String
        var secret: Bool
        /// A field that opened empty has nothing to go back to, so its button says Send.
        var opensEmpty: Bool
    }

    var tapped: (Screen.Tap) -> Void = { _ in }
    var choose: (PcKey) -> Void = { _ in }
    var lock: (Bool) -> Void = { _ in }
    var edit: () -> Void = {}
    var cancelEdit: () -> Void = {}
    var sendEdited: (String) -> Void = { _ in }
    var enterCode: (String) -> Void = { _ in }
    var closeFromScrim: () -> Void = {}
}

struct SheetView: View {
    @ObservedObject var model: SheetModel
    private let words: Words = BundleWords.user
    @FocusState private var fieldFocused: Bool
    @State private var lockPop: CGFloat = 1
    /// The height the scrolling part wants. It takes that, or what is left above the buttons.
    @State private var contentHeight: CGFloat = 0
    @State private var code = ""
    @FocusState private var codeFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let editor = model.editor {
                editorView(editor)
            } else {
                content
            }
        }
        .padding(.bottom, 24)
        .animation(.easeInOut(duration: 0.2), value: model.screen)
        .animation(.easeInOut(duration: 0.2), value: model.editor)
    }

    // MARK: - The share

    private var content: some View {
        let screen = model.screen
        let linked = screen.link != nil
        let along: TextAlignment = linked ? .center : .leading
        let frameAlign: Alignment = linked ? .center : .leading
        return VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if let header = screen.header { headerView(header) }
                    if let link = screen.link {
                        LinkView(link: link).padding(.bottom, 8)
                    }
                    if let title = screen.title {
                        Text(title)
                            .font(.system(size: linked ? 22 : 28, weight: .medium))
                            .foregroundColor(Palette.ink)
                            .multilineTextAlignment(along)
                            .frame(maxWidth: .infinity, alignment: frameAlign)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityLabel(screen.spoken ?? title)
                    }
                    if let key = screen.keyLine {
                        Text(key.shown)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(Palette.inkSoft)
                            .multilineTextAlignment(along)
                            .frame(maxWidth: .infinity, alignment: frameAlign)
                            .padding(.top, 6)
                            .accessibilityLabel(key.spoken)
                    }
                    if let body = screen.body {
                        small(body, size: 15)
                            .multilineTextAlignment(along)
                            .frame(maxWidth: .infinity, alignment: frameAlign)
                            .padding(.top, 12)
                    }
                    if !screen.facts.isEmpty {
                        VStack(spacing: 4) {
                            ForEach(screen.facts, id: \.label) { fact in
                                HStack {
                                    Text(fact.label).font(.system(size: 15)).foregroundColor(Palette.ink)
                                    Spacer()
                                    Text(fact.value).font(.system(size: 13, design: .monospaced)).foregroundColor(Palette.inkSoft)
                                }
                            }
                        }
                        .padding(.top, 12)
                    }
                    if !screen.rows.isEmpty {
                        rows(screen.rows)
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(screen.title == nil ? (screen.spoken ?? "") : "")
                    }
                    if let field = screen.code {
                        TextField(field.placeholder, text: $code)
                            .font(.system(size: 28, weight: .medium, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .focused($codeFocused)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.inkSoft.opacity(0.08)))
                            .padding(.top, 16)
                            .accessibilityLabel(field.spoken)
                            .onAppear {
                                code = ""
                                codeFocused = true
                            }
                    }
                    if let more = screen.moreComing { small(more).padding(.top, 10) }
                    if let note = screen.rowsNote { small(note).padding(.top, 10) }
                }
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .background(GeometryReader { Color.clear.preference(key: ContentHeight.self, value: $0.size.height) })
            }
            .frame(maxHeight: contentHeight)
            .onPreferenceChange(ContentHeight.self) { contentHeight = $0 }
            .modifier(ScrollsOnlyWhenLong())

            if screen.primary != nil || screen.secondary != nil {
                HStack(spacing: 12) {
                    if let secondary = screen.secondary { button(secondary, primary: false) }
                    if let primary = screen.primary { button(primary, primary: true) }
                }
                .padding(.horizontal, 24)
                .padding(.top, 24)
            }
            if let footnote = screen.footnote {
                small(footnote)
                    .multilineTextAlignment(screen.rows.isEmpty ? along : .center)
                    .frame(maxWidth: .infinity, alignment: screen.rows.isEmpty ? frameAlign : .center)
                    .padding(.horizontal, 24)
                    .padding(.top, 16)
            }
        }
    }

    private func headerView(_ header: Screen.Header) -> some View {
        HStack(spacing: 0) {
            Button(action: model.edit) {
                HStack(spacing: 12) {
                    Image(systemName: icon(header.kind))
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(Palette.blue)
                        .frame(width: 44, height: 44)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.blueTint))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(header.title)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Palette.ink)
                            .lineLimit(1)
                        Text(header.detail)
                            .font(.system(size: 14))
                            .foregroundColor(Palette.inkSoft)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                }
                .id(model.flips)
                .transition(.opacity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Not tappable is not dimmed: what is shared reads the same either way.
            .allowsHitTesting(model.edits)
            .accessibilityRemoveTraits(model.edits ? [] : .isButton)
            if model.edits {
                Button(action: model.edit) {
                    Image(systemName: "pencil")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(Palette.inkSoft)
                        .frame(width: 48, height: 48)
                }
                .accessibilityLabel(words.text("edit"))
            }
            if let lock = header.lock {
                Button {
                    feel(.tap)
                    model.lock(!lock.on)
                } label: {
                    Image(systemName: lock.on ? "lock.fill" : "lock.open")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundColor(lock.on ? Palette.blue : Palette.inkSoft)
                        .frame(width: 48, height: 48)
                        .scaleEffect(lockPop)
                }
                .accessibilityLabel(lock.spoken)
                .onChange(of: model.flips) { _ in
                    lockPop = 0.7
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.45)) { lockPop = 1 }
                }
            }
        }
        .padding(.bottom, 16)
    }

    private func icon(_ kind: Screen.Header.Kind) -> String {
        switch kind {
        case .link: return "link"
        case .text: return "text.alignleft"
        case .files: return "doc.fill"
        case .secret: return "key.fill"
        }
    }

    private func rows(_ rows: [Screen.Row]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Palette.line.frame(height: 1) }
                Button { model.choose(row.key) } label: { rowView(row) }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.spoken)
                    .accessibilityAddTraits(row.chosen ? [.isButton, .isSelected] : .isButton)
            }
        }
        .card()
    }

    private func rowView(_ row: Screen.Row) -> some View {
        HStack(spacing: 12) {
            Text(row.face.initial)
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.pc(row.face.hue)))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(Palette.ink)
                    .lineLimit(1)
                Text(row.keyLine)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(Palette.inkSoft)
                if let warning = row.warning {
                    Text(warning)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Palette.warn)
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "checkmark")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(Palette.blue)
                .frame(width: 24, height: 24)
                .opacity(row.chosen ? 1 : 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 60)
        .contentShape(Rectangle())
    }

    private func button(_ button: Screen.Button, primary: Bool) -> some View {
        Button(button.label) {
            if button.tap == .enterCode {
                // Cleared for a second try: a code that was not 6 digits is asked for again.
                let typed = code
                code = ""
                model.enterCode(typed)
            } else {
                model.tapped(button.tap)
            }
        }
            .buttonStyle(SheetButtonStyle(primary: primary))
            .disabled(!button.enabled)
    }

    private func small(_ text: String, size: CGFloat = 14) -> some View {
        Text(text)
            .font(.system(size: size))
            .foregroundColor(Palette.inkSoft)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - The field

    private func editorView(_ editor: SheetModel.Editor) -> some View {
        let binding = Binding(
            get: { model.editor?.text ?? "" },
            set: { model.editor?.text = $0 }
        )
        return VStack(spacing: 16) {
            Group {
                if editor.secret {
                    SecureField(words.text("edit_hint"), text: binding)
                } else {
                    TextField(words.text("edit_hint"), text: binding, axis: .vertical)
                        .lineLimit(1...6)
                }
            }
            .font(.system(size: 16))
            .foregroundColor(Palette.ink)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($fieldFocused)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(minHeight: 56)
            .card()
            HStack(spacing: 12) {
                Button(words.text("cancel"), action: model.cancelEdit).buttonStyle(SheetButtonStyle(primary: false))
                Button(words.text(editor.opensEmpty ? "send" : "save")) { model.sendEdited(binding.wrappedValue) }
                    .buttonStyle(SheetButtonStyle(primary: true))
                    .disabled(binding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .onAppear { fieldFocused = true }
    }
}

private struct ContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Content that fits does not scroll: a swipe down on it then takes the sheet away, as on any
/// system sheet, instead of pulling the content.
private struct ScrollsOnlyWhenLong: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.scrollBounceBehavior(.basedOnSize)
        } else {
            content
        }
    }
}
