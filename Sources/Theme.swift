import SwiftUI

extension Color {
    init(hex: String) {
        let v = UInt64(hex, radix: 16) ?? 0
        self.init(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255)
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

    private func binding(_ value: Binding<String>) -> Binding<Color> {
        Binding(get: { Color(hex: value.wrappedValue) }, set: { value.wrappedValue = $0.hex })
    }

    var body: some View {
        NavigationStack {
            Form {
                ColorPicker("Carcasa", selection: binding($shell), supportsOpacity: false)
                ColorPicker("Rueda", selection: binding($wheel), supportsOpacity: false)
                ColorPicker("Letras de la rueda", selection: binding($wheelText), supportsOpacity: false)
                ColorPicker("Pantalla", selection: binding($screen), supportsOpacity: false)
                ColorPicker("Texto", selection: binding($text), supportsOpacity: false)
                ColorPicker("Selección", selection: binding($accent), supportsOpacity: false)
                Button("Restaurar colores") {
                    shell = "C9CCD1"; wheel = "F4F4F4"; wheelText = "77797D"
                    screen = "FFFFFF"; text = "111111"; accent = "2F7DE1"
                }
            }
            .navigationTitle("Colores")
            .toolbar { Button("Listo") { dismiss() } }
        }
    }
}
