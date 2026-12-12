import AppKit
import SwiftUI

/// The size the app's text is drawn at, set with ⌘+ and ⌘− (View › Zoom In, Zoom Out, Actual Size ⌘0) and kept
/// between launches. The Mac has no text size SwiftUI follows (dynamic type changes nothing here), and scaling a
/// drawn page blurs it, so the zoom works on the fonts themselves: the text styles below stand in for SwiftUI's
/// throughout the app, at the size macOS gives each style times the zoom, and text stays as sharp as at 100%. The
/// window is rebuilt when the zoom changes (`MainWindow`'s `.id`), so every view picks up the new sizes.
enum Zoom {
    static let key = "pageZoom"
    static let steps: [Double] = [0.85, 1.0, 1.1, 1.2, 1.35, 1.5]

    /// The zoom now, read where fonts are made.
    static var scale: CGFloat {
        let stored = UserDefaults.standard.double(forKey: key)
        return stored > 0 ? CGFloat(stored) : 1
    }

    /// The step after `zoom` (`by` 1) or before it (-1), staying within the steps.
    static func step(from zoom: Double, by: Int) -> Double {
        if by > 0 { return steps.first { $0 > zoom + 0.001 } ?? steps.last! }
        return steps.last { $0 < zoom - 0.001 } ?? steps.first!
    }

    static func zoom(by: Int) {
        let current = UserDefaults.standard.double(forKey: key)
        UserDefaults.standard.set(step(from: current > 0 ? current : 1, by: by), forKey: key)
    }

    /// ⌘= (the + key without Shift) zooms in too, as in Safari: a menu item takes one key, and ⌘+ is its title.
    @MainActor static func watchPlusKey() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command, event.charactersIgnoringModifiers == "=" else { return event }
            zoom(by: 1)
            return nil
        }
    }

    /// A text style at the size and weight macOS gives it, times the zoom.
    static func font(_ style: NSFont.TextStyle) -> Font { Font(nsFont(style)) }

    /// The same, for AppKit views (Chat's message box).
    static func nsFont(_ style: NSFont.TextStyle) -> NSFont {
        let base = NSFont.preferredFont(forTextStyle: style)
        return NSFont(descriptor: base.fontDescriptor, size: base.pointSize * scale) ?? base
    }

    /// The system font at a size, times the zoom, in a design.
    static func system(size: CGFloat, design: Font.Design?) -> Font {
        let size = size * scale
        var font = NSFont.systemFont(ofSize: size)
        let wanted: NSFontDescriptor.SystemDesign? = switch design {
        case .monospaced?: .monospaced
        case .rounded?: .rounded
        case .serif?: .serif
        default: nil
        }
        if let wanted, let descriptor = font.fontDescriptor.withDesign(wanted) { font = NSFont(descriptor: descriptor, size: size) ?? font }
        return Font(font)
    }

    static func nsStyle(_ style: Font.TextStyle) -> NSFont.TextStyle {
        switch style {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        default: return .body
        }
    }
}

/// SwiftUI's text styles, zoomed (`Zoom`). Declared in this module, they stand in for SwiftUI's own wherever the app
/// writes `.font(.caption)`, `.callout.weight(.medium)` and the like.
extension Font {
    static var largeTitle: Font { Zoom.font(.largeTitle) }
    static var title: Font { Zoom.font(.title1) }
    static var title2: Font { Zoom.font(.title2) }
    static var title3: Font { Zoom.font(.title3) }
    static var headline: Font { Zoom.font(.headline) }
    static var subheadline: Font { Zoom.font(.subheadline) }
    static var body: Font { Zoom.font(.body) }
    static var callout: Font { Zoom.font(.callout) }
    static var footnote: Font { Zoom.font(.footnote) }
    static var caption: Font { Zoom.font(.caption1) }
    static var caption2: Font { Zoom.font(.caption2) }

    static func system(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil) -> Font {
        let font = Zoom.system(size: size, design: design)
        return weight.map { font.weight($0) } ?? font
    }

    static func system(_ style: Font.TextStyle, design: Font.Design? = nil, weight: Font.Weight? = nil) -> Font {
        let base = NSFont.preferredFont(forTextStyle: Zoom.nsStyle(style))
        var font = design.map { Zoom.system(size: base.pointSize, design: $0) } ?? Zoom.font(Zoom.nsStyle(style))
        if style == .headline && weight == nil && design != nil { font = font.weight(.bold) }
        return weight.map { font.weight($0) } ?? font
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
