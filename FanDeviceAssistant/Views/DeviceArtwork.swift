import SwiftUI

/// 纯矢量设备示意图，不读取手机屏幕。小尺寸侧栏与概览共用同一构图。
struct DeviceArtwork: View {
    var isPad = false

    var body: some View {
        GeometryReader { proxy in
            let ratio: CGFloat = isPad ? 0.73 : 0.49
            let width = min(proxy.size.width, proxy.size.height * ratio)
            let height = width / ratio
            let radius = width * (isPad ? 0.075 : 0.19)
            let bezel = max(1, width * 0.046)
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: radius)
                    .fill(.black)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius)
                            .strokeBorder(LinearGradient(colors: [.gray, .white, .gray, .black, .gray],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing),
                                          lineWidth: max(0.7, width * 0.021))
                    }
                ZStack {
                    LinearGradient(colors: [Color(red: 0.17, green: 0.38, blue: 0.99), .cyan, .indigo],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Circle().fill(LinearGradient(colors: [.white.opacity(0.94), .cyan, .blue, .indigo],
                                                 startPoint: .top, endPoint: .bottomTrailing))
                        .frame(width: width * 1.85).offset(x: width * 0.64, y: -height * 0.13)
                    Circle().fill(LinearGradient(colors: [.cyan, .blue, .indigo, Color(red: 0.05, green: 0.08, blue: 0.36)],
                                                 startPoint: .topTrailing, endPoint: .bottomLeading))
                        .frame(width: width * 2.05).offset(x: -width * 0.46, y: height * 0.4)
                    Circle().fill(LinearGradient(colors: [.white, .cyan, .blue, .indigo],
                                                 startPoint: .topLeading, endPoint: .trailing))
                        .frame(width: width * 1.5).offset(x: width * 0.62, y: height * 0.48)
                }
                .frame(width: width - 2 * bezel, height: height - 2 * bezel)
                .clipShape(.rect(cornerRadius: radius - bezel))
                .padding(bezel)
                if !isPad {
                    Capsule().fill(.black).frame(width: width * 0.29, height: width * 0.084)
                        .padding(.top, width * 0.088)
                }
            }
            .frame(width: width, height: height)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
    }
}
