import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The colors an app gives once, from which every Firesio library draws its views.
///
/// The chat bubble colors have defaults built from the other colors, so an app only gives them to differ.
public protocol FiresioTheme: Sendable {
    /// Buttons, links, the selected state and the app's own chat bubbles.
    var accent: Color { get }
    /// Text and icons drawn on `accent`.
    var onAccent: Color { get }
    /// The screen's background.
    var canvas: Color { get }
    /// Cards and grouped rows on `canvas`.
    var card: Color { get }
    var primaryText: Color { get }
    var secondaryText: Color { get }
    /// Errors and destructive or denied states.
    var danger: Color { get }
    /// Hairlines around cards and fields.
    var border: Color { get }
    /// The other side's chat bubble (the team's replies). Default: a light fill of `secondaryText`.
    var incomingBubble: Color { get }
    /// Text in `incomingBubble`. Default: `primaryText`.
    var incomingText: Color { get }
    /// The person's own chat bubble. Default: `accent`.
    var outgoingBubble: Color { get }
    /// Text in `outgoingBubble`. Default: `onAccent`.
    var outgoingText: Color { get }
}

public extension FiresioTheme {
    var incomingBubble: Color { secondaryText.opacity(0.15) }
    var incomingText: Color { primaryText }
    var outgoingBubble: Color { accent }
    var outgoingText: Color { onAccent }
}

/// The default `FiresioTheme`: system colors that follow light and dark mode. Every color can be replaced.
public struct FiresioDefaultTheme: FiresioTheme {
    public var accent: Color
    public var onAccent: Color
    public var canvas: Color
    public var card: Color
    public var primaryText: Color
    public var secondaryText: Color
    public var danger: Color
    public var border: Color
    public var incomingBubble: Color
    public var incomingText: Color
    public var outgoingBubble: Color
    public var outgoingText: Color

    /// A theme from the given colors; each one left out takes its system default, and the chat
    /// bubble colors left out are built from the others as `FiresioTheme` describes.
    public init(
        accent: Color = .accentColor,
        onAccent: Color = .white,
        canvas: Color = FiresioDefaultTheme.systemCanvas,
        card: Color = FiresioDefaultTheme.systemCard,
        primaryText: Color = .primary,
        secondaryText: Color = .secondary,
        danger: Color = .red,
        border: Color = Color.secondary.opacity(0.2),
        incomingBubble: Color? = nil,
        incomingText: Color? = nil,
        outgoingBubble: Color? = nil,
        outgoingText: Color? = nil
    ) {
        self.accent = accent
        self.onAccent = onAccent
        self.canvas = canvas
        self.card = card
        self.primaryText = primaryText
        self.secondaryText = secondaryText
        self.danger = danger
        self.border = border
        self.incomingBubble = incomingBubble ?? secondaryText.opacity(0.15)
        self.incomingText = incomingText ?? primaryText
        self.outgoingBubble = outgoingBubble ?? accent
        self.outgoingText = outgoingText ?? onAccent
    }

    /// The grouped background of the platform.
    public static var systemCanvas: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.gray.opacity(0.1)
        #endif
    }

    /// The grouped row background of the platform.
    public static var systemCard: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.white
        #endif
    }
}
