import SwiftUI
import DuplixCore

struct ResultsView: View {
    let card: ResultCard
    let scrollable: Bool
    let close: () -> Void
    @State private var copied = false

    private var copyText: String {
        ([card.title].compactMap { $0 } + card.items).joined(separator: "\n")
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = card.title {
                Text(verbatim: title).font(.system(size: 20, weight: .semibold)).foregroundStyle(Color(red: 0.29, green: 0.78, blue: 0.95))
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Color(red: 0.2, green: 0.24, blue: 0.31), in: RoundedRectangle(cornerRadius: 18))
            }
            ForEach(Array(card.items.enumerated()), id: \.offset) { _, item in
                Text(verbatim: item).font(.system(size: 16)).foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Color(red: 0.2, green: 0.24, blue: 0.31), in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                Button(action: close) { Image(systemName: "xmark").font(.caption.bold()).padding(6) }
                    .buttonStyle(.plain).background(.black.opacity(0.35), in: Circle()).foregroundStyle(.white)
                    .accessibilityLabel("关闭结果卡片")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copyText, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption.bold()).padding(6)
                }
                .buttonStyle(.plain).background(.black.opacity(0.35), in: Circle()).foregroundStyle(.white)
                .help(copied ? "已复制" : "复制全部").accessibilityLabel("复制结果卡片")
                Spacer()
            }
            if scrollable {
                ScrollView(.vertical) { cards }
            } else {
                cards
            }
        }
        .padding(12)
        .frame(width: 380, alignment: .leading)
    }
}
