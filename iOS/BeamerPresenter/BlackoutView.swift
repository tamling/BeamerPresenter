import SwiftUI

/// The audience black-out screen: solid black with an optional centred message
/// and a quiet clock. Shown on the external display (and as the presenter's
/// overlay) while `model.blackout` is on.
struct BlackoutView: View {
    @ObservedObject var model: PresentationModel

    @AppStorage("blackoutMessage") private var message = ""
    @AppStorage("blackoutShowClock") private var showClock = true
    @AppStorage("blackoutImagePath") private var imagePath = ""

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let image = backgroundImage
            let hasImage = image != nil
            ZStack {
                Theme.blackout
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                    // A bright photo needs real darkening behind the text: an
                    // even scrim plus a soft pool of shade around the centre.
                    Color.black.opacity(0.5)
                    RadialGradient(colors: [.black.opacity(0.35), .clear],
                                   center: .center, startRadius: 0, endRadius: s * 0.75)
                }
                VStack(spacing: s * 0.035) {
                    // Just the quiet pulsing dot — no label. Time-driven so the
                    // pulse stays smooth regardless of surrounding re-renders.
                    TimelineView(.animation) { timeline in
                        let t = timeline.date.timeIntervalSinceReferenceDate
                        let phase = (sin(t * 2 * .pi / 2.8) + 1) / 2
                        Circle().fill(Theme.statusOk)
                            .frame(width: max(7, s * 0.012), height: max(7, s * 0.012))
                            .shadow(color: Theme.statusOk.opacity(0.7), radius: 4)
                            .opacity(0.2 + 0.8 * phase)
                    }
                    if !message.isEmpty {
                        Text(message)
                            .font(.display(s * 0.10))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .shadow(color: hasImage ? Color.black.opacity(0.6) : Color.clear, radius: s * 0.012)
                            .padding(.horizontal, 40)
                    }
                    if showClock {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(Self.clock())
                                .font(.mono(s * (message.isEmpty ? 0.15 : 0.07), bold: true))
                                // Near-white over a photo; a calm fixed grey on
                                // black (the adaptive Theme.text* greys turn dark
                                // in the light appearance, this screen does not).
                                .foregroundStyle(hasImage ? Color.white.opacity(0.92)
                                                          : Color(hex: 0xA4ADBA))
                                .shadow(color: hasImage ? Color.black.opacity(0.6) : Color.clear,
                                        radius: s * 0.012)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .ignoresSafeArea()
    }

    private var backgroundImage: UIImage? {
        imagePath.isEmpty ? nil : UIImage(contentsOfFile: imagePath)
    }

    static func clock() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }

    /// Quick away-messages, mirroring the macOS black-screen presets.
    static let presets = ["Back in 5 minutes", "Back in 10 minutes",
                          "Back in 15 minutes", "Short break",
                          "Lunch break", "Back soon"]
}
