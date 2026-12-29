import SwiftUI

/// Covers a panel or window while the screen is locked. A panel is its own window above the main one, so the
/// main window's lock can't hide it. Covered, not closed: a half-done signing review survives the lock.
private struct PrivacyCover: ViewModifier {
    @Binding var locked: Bool

    func body(content: Content) -> some View {
        content
            .disabled(locked)  // Return and Esc must not reach a button nobody can see
            .accessibilityHidden(locked)
            .overlay {
                if locked {
                    VStack(spacing: 12) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 34, weight: .medium))
                            .foregroundStyle(.green)
                        Text("CACSign Screen Locked")
                            .font(.headline)
                        // No Return shortcut: a second Return would press the panel's own default button.
                        Button("Unlock") { locked = false }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                }
            }
            .interactiveDismissDisabled(locked)
    }
}

public extension View {
    func privacyCover(_ locked: Binding<Bool>) -> some View {
        modifier(PrivacyCover(locked: locked))
    }

    /// Use these for every panel, never `.sheet` (tests/test_privacy_cover.py checks).
    func coveredSheet<Panel: View>(isPresented: Binding<Bool>, locked: Binding<Bool>,
                                   @ViewBuilder content: @escaping () -> Panel) -> some View {
        sheet(isPresented: isPresented) { content().privacyCover(locked) }
    }

    func coveredSheet<Item: Identifiable, Panel: View>(item: Binding<Item?>, locked: Binding<Bool>,
                                                       @ViewBuilder content: @escaping (Item) -> Panel) -> some View {
        sheet(item: item) { content($0).privacyCover(locked) }
    }
}

public extension Binding where Value == Bool {
    /// For alerts and popovers, which can't be covered: down while locked, back after.
    func hidden(while locked: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { wrappedValue && !locked.wrappedValue },
                set: { if !locked.wrappedValue { wrappedValue = $0 } })
    }
}
