import SwiftUI

struct KeyboardTypingPreview: Identifiable {
    let id = UUID()
    let text: String
}

/// The preview only lives in this session. Never bind its text to the remote
/// keyboard proxy, clipboard synchronization or persistent settings.
struct KeyboardTypingSheet: View {
    let model: SessionViewModel
    let id: UUID
    @State private var text: String

    init(model: SessionViewModel, preview: KeyboardTypingPreview) {
        self.model = model
        self.id = preview.id
        _text = State(initialValue: preview.text)
    }

    private var validation: Result<KeyboardTypingPlan, KeyboardTypingPlan.Issue> {
        do { return .success(try KeyboardTypingPlan(text)) }
        catch { return .failure(error) }
    }

    private var editor: some View {
        TextEditor(text: $text)
            .font(.body.monospaced())
            .accessibilityLabel("Text to type")
            .privacySensitive()
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .disabled(model.isTypingPreview)
    }

    var body: some View {
        let result = validation
        let typing = model.isTypingPreview
        VStack(alignment: .leading, spacing: 14) {
            Text("Simulate Keyboard Input").font(.headline)
            #if os(macOS)
            Text("Text is typed into the focused remote field. The remote keyboard layout and Unicode support affect the result.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            editor
                .scrollContentBackground(.hidden)
                .frame(height: 140)
                .padding(6)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
            #else
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Review the text before typing it into the focused remote field. Results depend on the remote keyboard layout and Unicode support.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    editor
                        .frame(minHeight: 140)
                        .padding(4)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.5)))
                }
            }
            #endif
            Group {
                switch result {
                case .failure(.empty):
                    Text("Enter text to type.").foregroundStyle(.secondary)
                case .failure(.tooLong):
                    Text("Limit the text to 4096 Unicode scalars.").foregroundStyle(.red)
                case .failure(.controlCharacter):
                    Text("Remove control characters other than line breaks and tabs.").foregroundStyle(.red)
                case .success(let plan):
                    if plan.hasReturn {
                        Label("Line breaks press Return and may run commands.", systemImage: "exclamationmark.triangle")
                    }
                    if plan.hasTab {
                        Label("Tabs may move focus to another field.", systemImage: "exclamationmark.triangle")
                    }
                }
            }
            .font(.callout)
            HStack {
                if typing {
                    ProgressView().controlSize(.small)
                    Text("Typing…")
                }
                Spacer()
                Button(LocalizedStringKey(typing ? "Stop" : "Cancel")) { model.cancelKeyboardTyping() }
                    .keyboardShortcut(.cancelAction)
                if !typing {
                    Button("Type") { model.confirmKeyboardTyping(id: id, text: text) }
                        .buttonStyle(.borderedProminent)
                        .disabled((try? result.get()) == nil || model.typingPreview?.id != id)
                }
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .presentationSizing(.fitted)
        #endif
        .interactiveDismissDisabled(typing)
    }
}
