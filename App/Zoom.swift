import AppKit
import SwiftUI

/// The size pages are drawn at, set with ⌘+ and ⌘− (View › Zoom In, Zoom Out, Actual Size ⌘0) and kept between
/// launches. The Mac has no text size SwiftUI follows (dynamic type changes nothing here), so a page is laid out at
/// the window's size divided by the zoom and drawn that much larger or smaller: everything on it grows together and
/// still fits the window. The sidebar keeps the system's size.
enum Zoom {
    static let key = "pageZoom"
    static let steps: [Double] = [0.75, 0.85, 1.0, 1.1, 1.25, 1.4, 1.6]

    static var current: Double {
        get { UserDefaults.standard.object(forKey: key) as? Double ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// The step after `zoom` (`by` 1) or before it (-1), staying within the steps.
    static func step(from zoom: Double, by: Int) -> Double {
        if by > 0 { return steps.first { $0 > zoom + 0.001 } ?? steps.last! }
        return steps.last { $0 < zoom - 0.001 } ?? steps.first!
    }

    static func zoom(by: Int) { current = step(from: current, by: by) }

    /// ⌘= (the + key without Shift) zooms in too, as in Safari: a menu item takes one key, and ⌘+ is its title.
    @MainActor static func watchPlusKey() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command, event.charactersIgnoringModifiers == "=" else { return event }
            zoom(by: 1)
            return nil
        }
    }
}

/// Draws its content at the zoom (`Zoom`), filling the space it's given.
struct Zoomed: ViewModifier {
    @AppStorage(Zoom.key) private var zoom = 1.0

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            content
                .frame(width: proxy.size.width / zoom, height: proxy.size.height / zoom)
                .scaleEffect(zoom, anchor: .topLeading)
        }
    }
}

/// View › Actual Size, Zoom In, Zoom Out.
struct ZoomButtons: View {
    @AppStorage(Zoom.key) private var zoom = 1.0

    var body: some View {
        Button("Actual Size") { zoom = 1 }
            .keyboardShortcut("0")
            .disabled(zoom == 1)
        Button("Zoom In") { zoom = Zoom.step(from: zoom, by: 1) }
            .keyboardShortcut("+")
            .disabled(zoom >= Zoom.steps.last!)
        Button("Zoom Out") { zoom = Zoom.step(from: zoom, by: -1) }
            .keyboardShortcut("-")
            .disabled(zoom <= Zoom.steps.first!)
        Divider()
    }
}
