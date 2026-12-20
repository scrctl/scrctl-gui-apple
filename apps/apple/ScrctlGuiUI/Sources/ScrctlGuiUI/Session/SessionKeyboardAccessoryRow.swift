import SwiftUI

/// Modifier and navigation key row shown above the software keyboard.
struct SessionKeyboardAccessoryRow: View {
    let model: SessionViewModel

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if model.profile.usesMacHighPerformance {
                        Button { model.toggleHPInput() } label: {
                            Label("Local Input Method", systemImage: model.hpLocalIME ? "checkmark.circle.fill" : "circle")
                        }
                        if !model.hpLocalIME {
                            Button("Switch Remote Input Source") { model.sendCommand(.inputSource) }
                        }
                    }
                    keycap(title: "esc", label: "Escape") {
                        model.sendKey(.escape)
                    }
                    keycap(title: "tab", label: "Tab") {
                        model.sendKey(.tab)
                    }

                    modifierKey("⌃", label: "Control", modifier: .control)
                    modifierKey("⌥", label: "Option", modifier: .option)
                    modifierKey("⇧", label: "Shift", modifier: .shift)
                    modifierKey("⌘", label: "Command", modifier: .command)

                    Divider()
                        .frame(height: 22)
                        .padding(.horizontal, 2)

                    keycap(systemImage: "chevron.left", label: "Left Arrow") {
                        model.sendKey(.arrowLeft)
                    }
                    keycap(systemImage: "chevron.up", label: "Up Arrow") {
                        model.sendKey(.arrowUp)
                    }
                    keycap(systemImage: "chevron.down", label: "Down Arrow") {
                        model.sendKey(.arrowDown)
                    }
                    keycap(systemImage: "chevron.right", label: "Right Arrow") {
                        model.sendKey(.arrowRight)
                    }

                    Divider()
                        .frame(height: 22)
                        .padding(.horizontal, 2)

                    keycap(title: "return", label: "Return") {
                        model.sendKey(.returnKey)
                    }
                    keycap(systemImage: "delete.left", label: "Backspace") {
                        model.sendKey(.backspace)
                    }
                }
                .padding(.horizontal, 10)
            }

            Divider()
                .frame(height: 24)

            RemoteCommandMenu(model: model)
                .labelStyle(.iconOnly)
                .frame(minWidth: 34, minHeight: 34)

            keycap(systemImage: "keyboard.chevron.compact.down", label: "Hide Keyboard") {
                model.setKeyboardActive(false)
            }
            .padding(.trailing, 10)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private func modifierKey(
        _ symbol: String,
        label: String,
        modifier: RemoteModifiers
    ) -> some View {
        ModifierCap(model: model, symbol: symbol, label: label, key: modifier)
    }

    private func keycap(title: String, label: String, action: @escaping () -> Void) -> some View {
        keycap(label: label, action: action) {
            Text(title)
                .font(.callout.weight(.medium))
        }
    }

    private func keycap(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        keycap(label: label, action: action) {
            Image(systemName: systemImage)
                .imageScale(.medium)
        }
    }

    private func keycap<Content: View>(
        label: String,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            content()
                .frame(minWidth: 24, minHeight: 26)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(NSLocalizedString(label, comment: "Keyboard key"))
    }
}

private struct ModifierCap: View {
    let model: SessionViewModel
    let symbol: String
    let label: String
    let key: RemoteModifiers
    @State private var started: TimeInterval?
    @GestureState private var touching = false

    var body: some View {
        let locked = model.lockedModifiers.contains(key)
        let selected = model.keyboardModifiers.contains(key)
        Text(symbol)
            .frame(minWidth: 32, minHeight: 32)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? Color.accentColor : Color.secondary.opacity(0.13),
                        in: RoundedRectangle(cornerRadius: 7))
            .overlay(alignment: .topTrailing) {
                if locked { Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(.white) }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .updating($touching) { _, active, _ in active = true }
                .onChanged { _ in
                    guard started == nil else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    started = now
                    model.beginModifier(key, at: now)
                }
                .onEnded { value in
                    guard let started else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    let tap = now - started < 0.5 && abs(value.translation.width) < 12 && abs(value.translation.height) < 12
                    model.endModifier(key, at: now, tap: tap)
                    self.started = nil
                })
            .onChange(of: touching) { if !touching { cancel() } }
            .onDisappear { cancel() }
            .accessibilityLabel(NSLocalizedString(label, comment: "Keyboard key"))
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
            .accessibilityValue(locked ? Text("Locked") : Text(""))
            .accessibilityAction { model.toggleStickyModifier(key) }
    }

    private func cancel() {
        guard started != nil else { return }
        started = nil
        model.endModifier(key, at: ProcessInfo.processInfo.systemUptime, tap: false)
    }
}
