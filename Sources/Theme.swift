import SwiftUI

extension Color {
    init(hex: String) {
        let v = UInt64(hex, radix: 16) ?? 0
        self.init(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255)
    }
    var isLight: Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.299 * r + 0.587 * g + 0.114 * b > 0.5
    }
    var hex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        func c(_ x: CGFloat) -> Int { Int((min(1, max(0, x)) * 255).rounded()) }
        return String(format: "%02X%02X%02X", c(r), c(g), c(b))
    }
}

struct ThemeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("body") private var shell = "C9CCD1"
    @AppStorage("wheel") private var wheel = "F4F4F4"
    @AppStorage("wheelText") private var wheelText = "77797D"
    @AppStorage("screen") private var screen = "FFFFFF"
    @AppStorage("text") private var text = "111111"
    @AppStorage("accent") private var accent = "2F7DE1"
    @AppStorage("carousel") private var carousel = "1E1F22"
    @AppStorage("topbar") private var topBar = ""

    private func binding(_ value: Binding<String>) -> Binding<Color> {
        Binding(get: { Color(hex: value.wrappedValue) }, set: { value.wrappedValue = $0.hex })
    }

    var body: some View {
        NavigationStack {
            Form {
                ColorPicker("Body", selection: binding($shell), supportsOpacity: false)
                ColorPicker("Wheel", selection: binding($wheel), supportsOpacity: false)
                ColorPicker("Wheel Labels", selection: binding($wheelText), supportsOpacity: false)
                ColorPicker("Screen", selection: binding($screen), supportsOpacity: false)
                ColorPicker("Text", selection: binding($text), supportsOpacity: false)
                ColorPicker("Selection", selection: binding($accent), supportsOpacity: false)
                ColorPicker("Carousel Background", selection: binding($carousel), supportsOpacity: false)
                ColorPicker("Top Bar", selection: Binding(get: { Color(hex: topBar.isEmpty ? "AEAEAE" : topBar) },
                                                          set: { topBar = $0.hex }), supportsOpacity: false)
                Button("Reset Colors") {
                    topBar = ""
                    shell = "C9CCD1"; wheel = "F4F4F4"; wheelText = "77797D"
                    screen = "FFFFFF"; text = "111111"; accent = "2F7DE1"; carousel = "1E1F22"
                }
            }
            .navigationTitle("Colors")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
