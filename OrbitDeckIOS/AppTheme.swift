import SwiftUI

enum ODTheme {
    static let background = Color(red: 13/255, green: 17/255, blue: 23/255)
    static let panel = Color(red: 22/255, green: 27/255, blue: 34/255)
    static let accent = Color(red: 47/255, green: 129/255, blue: 247/255)
    static let good = Color(red: 63/255, green: 185/255, blue: 80/255)
    static let warn = Color(red: 210/255, green: 153/255, blue: 34/255)
    static let warning = warn
    static let muted = Color(red: 139/255, green: 148/255, blue: 158/255)
    static let grid = Color(red: 48/255, green: 54/255, blue: 61/255)
    static let mapLand = Color(red: 44/255, green: 74/255, blue: 99/255)
    static let passElevationMid = Color(red: 0.23, green: 0.36, blue: 0.65)
    static let globeOcean = Color(red: 0.04, green: 0.10, blue: 0.17)

    /// Unit symbols whose case carries meaning ("mHz" isn't "MHz"), so section
    /// headers leave them alone.
    private static let caseSensitiveUnits: Set<String> = ["Hz", "kHz", "MHz", "GHz", "dB", "dBm", "dBi", "dBd", "dBc", "dBW"]

    /// Section-header casing: uppercases the title but keeps unit symbols as
    /// written, so "Downlink 437.275 MHz" becomes "DOWNLINK 437.275 MHz", not "MHZ".
    static func headerCase(_ title: String) -> String {
        var out = ""
        var word = ""
        func flush() {
            out += caseSensitiveUnits.contains(word) ? word : word.uppercased()
            word = ""
        }
        for ch in title {
            if ch.isLetter {
                word.append(ch)
            } else {
                flush()
                out.append(ch)
            }
        }
        flush()
        return out
    }
}

extension View {
    func odPanel() -> some View {
        self
            .padding(14)
            .background(ODTheme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ODTheme.grid, lineWidth: 1)
            )
    }
}

/// A themed text-field treatment: a filled, hairline-bordered box so any field
/// that accepts typed input reads as obviously editable against the dark panels,
/// while staying visually quiet.
struct ODFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(ODTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ODTheme.grid, lineWidth: 1)
            )
    }
}

extension TextFieldStyle where Self == ODFieldStyle {
    static var odField: ODFieldStyle { ODFieldStyle() }
}

struct MetricRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary

    var body: some View {
        // Label and value on one line when they fit at full size; otherwise the
        // value moves under the label (still trailing) instead of shrinking to
        // 60%, which left e.g. Radio's TCA visibly smaller than AOS and LOS.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                labelText
                Spacer(minLength: 12)
                valueText.lineLimit(1).fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                labelText
                // Still too wide on its own line: wrap at full size rather than
                // scale (a smaller value reads as less important).
                valueText
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var labelText: some View {
        Text(LocalizedStringKey(label)).foregroundStyle(ODTheme.muted)
    }

    private var valueText: some View {
        Text(value)
            .font(.system(.body, design: .monospaced))
            .foregroundStyle(valueColor)
            .multilineTextAlignment(.trailing)
    }
}

// The majority of call sites pass label and value positionally. Declaring the
// convenience initializer in an extension keeps the compiler-synthesized
// memberwise `init(label:value:valueColor:)` available for the call sites that
// use it.
extension MetricRow {
    init(_ label: String, _ value: String, valueColor: Color = .primary) {
        self.label = label
        self.value = value
        self.valueColor = valueColor
    }
}

struct SectionCard<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ODTheme.headerCase(String(localized: String.LocalizationValue(title))))
                .font(.caption.weight(.bold))
                .foregroundStyle(ODTheme.accent)
            Divider().overlay(ODTheme.grid)
            content
        }
        .odPanel()
    }
}

