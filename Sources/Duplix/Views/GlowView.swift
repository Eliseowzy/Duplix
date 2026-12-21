import SwiftUI

struct GlowView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(LinearGradient(colors: [Color(red: 0.13, green: 0.88, blue: 0.79), Color(red: 0.24, green: 0.48, blue: 1),
                                                  Color(red: 0.48, green: 0.38, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing),
                          lineWidth: 4)
            .opacity(0.85)
    }
}
