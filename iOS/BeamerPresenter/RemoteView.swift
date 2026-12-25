import SwiftUI

/// Turns this device (e.g. an iPhone) into a remote for a presenting iPad on the
/// same Wi-Fi: big previous/next, the current slide number and speaker note, and
/// black-out / timer controls — the iPad is discovered automatically, then picked
/// by name and paired with the code it shows.
struct RemoteView: View {
    @StateObject private var link = RemoteLink(role: .remote)
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var selected: RemoteLink.DiscoveredPresenter?
    @State private var confirmAmbiguous = false

    private var digits: Int { RemoteLink.codeDigits }

    /// Room for four rows before the presenter list scrolls, so a flood of fake
    /// advertisers cannot push the code field and Connect off screen.
    private var listHeight: CGFloat {
        let rows = min(link.presenters.count, 4)
        let extra: CGFloat = link.presenters.count > 4 ? 26 : 0   // a peek at row 5
        return CGFloat(rows) * 44 + CGFloat(max(rows - 1, 0)) * 8 + extra
    }

    /// The picked presenter, while it is still being advertised.
    private var chosen: RemoteLink.DiscoveredPresenter? {
        selected.flatMap { link.presenters.contains($0) ? $0 : nil }
    }

    var body: some View {
        NavigationStack {
            Group {
                if link.connected {
                    if let state = link.presenterState {
                        connected(state)
                    } else {
                        waiting("Connecting…")
                    }
                } else if link.foundPresenter {
                    pairing
                } else {
                    searching
                }
            }
            .navigationTitle("Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { link.start() }
        .onDisappear { link.stop() }
    }

    private var searching: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
            Text("Looking for a presentation…").font(.headline)
            Text("Open a deck in BeamerPresenter on your iPad, on the same Wi-Fi.")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(40)
    }

    private func waiting(_ text: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
            Text(text).font(.headline)
            Spacer()
        }
        .padding(40)
    }

    /// Presenter(s) found: the user picks the iPad by name and types the code
    /// shown on it. Nothing is sent until they tap Connect, and then only to the
    /// picked iPad — a proof sent to a look-alike would give the code away.
    private var pairing: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "lock.shield").font(.system(size: 40, weight: .semibold))
                .foregroundStyle(Color.brand)
            Text("Enter pairing code").font(.headline)
            Text("Pick your iPad, then type the \(digits)-digit code shown on it.")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(link.presenters) { p in
                        presenterRow(p)
                    }
                }
            }
            .frame(maxWidth: 320)
            .frame(height: listHeight)

            if let c = chosen, link.isAmbiguous(c) {
                // Numbers follow the order the devices appeared in; they tell
                // rows apart, they do not say which one is genuine.
                Text("More than one device is called “\(c.name)” (numbered in the order they appeared). Make sure you picked your iPad.")
                    .font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }

            TextField(String(repeating: "0", count: digits), text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .multilineTextAlignment(.center)
                .font(.system(size: 38, design: .rounded).weight(.semibold).monospacedDigit())
                .frame(width: 220)
                .padding(.vertical, 10)
                .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 12))
                .onChange(of: code) { newValue in
                    // No auto-connect on the last digit: the proof only goes out
                    // on an explicit tap, to the iPad picked above.
                    let filtered = String(newValue.filter { $0.isASCII && $0.isNumber }.prefix(digits))
                    if filtered != code { code = filtered }
                }

            switch link.pairingFailure {
            case .wrongCode:
                // A decline gives no reason: the iPad also turns everyone away
                // for a minute after 3 wrong codes from this device, or after
                // many wrong codes from all devices together.
                Text("The iPad declined — check the code and try again. After several wrong tries, wait a minute.")
                    .font(.subheadline).foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            case .unreachable:
                Text("Couldn't reach the iPad — check it's on the same Wi-Fi.")
                    .font(.subheadline).foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            case nil:
                EmptyView()
            }

            if let c = chosen, c.compatibility != .compatible {
                Text(c.compatibility == .presenterOutdated
                     ? "This iPad runs an older BeamerPresenter. Update it to pair."
                     : "This iPad runs a newer BeamerPresenter. Update this app to pair.")
                    .font(.subheadline).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }

            Button {
                guard let c = chosen else { return }
                // A look-alike would receive the proof and could recover the
                // code offline, so a shared name needs an explicit go-ahead.
                if link.isAmbiguous(c) { confirmAmbiguous = true } else { link.connect(code: code, to: c) }
            } label: {
                if link.pairingInProgress {
                    ProgressView()
                } else {
                    Text("Connect")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(code.count != digits || chosen == nil || link.pairingInProgress
                      || chosen?.compatibility != .compatible)
            .confirmationDialog("Several devices use this name",
                                isPresented: $confirmAmbiguous, titleVisibility: .visible) {
                Button("Connect anyway") {
                    if let c = chosen { link.connect(code: code, to: c) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only one of them is your iPad. If you pick a device posing as it, that device can learn the code and take over the presentation. Connect only if you are sure this is the right one.")
            }
            Spacer()
        }
        .padding(40)
    }

    /// One discovered presenter; a shared name gets its first-seen number, and
    /// an incompatible version says so instead of failing later as a wrong code.
    private func presenterRow(_ p: RemoteLink.DiscoveredPresenter) -> some View {
        Button { selected = p } label: {
            HStack {
                Image(systemName: chosen == p ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosen == p ? Color.brand : .secondary)
                Text(p.name).lineLimit(1)
                if let rank = link.duplicateRank(p) {
                    Text("#\(rank)").monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                if p.compatibility != .compatible {
                    Text("Needs update").font(.caption).foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 14).frame(height: 44)
            .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private func connected(_ s: PresenterState) -> some View {
        VStack(spacing: 18) {
            VStack(spacing: 4) {
                Text(s.title.isEmpty ? "Presentation" : s.title)
                    .font(.headline).lineLimit(1)
                Text("\(s.index + 1) / \(s.pageCount)")
                    .font(.system(.largeTitle, design: .rounded).weight(.semibold).monospacedDigit())
            }

            // Speaker note for the current slide.
            ScrollView {
                Text(s.note.isEmpty ? "—" : s.note)
                    .font(.title3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(s.note.isEmpty ? .secondary : .primary)
            }
            .frame(maxWidth: .infinity)
            .padding(14)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 12))

            // Big prev / next.
            HStack(spacing: 14) {
                bigButton("chevron.left", "Prev") { link.send(command: .previous) }
                bigButton("chevron.right", "Next") { link.send(command: .next) }
            }

            // Secondary controls.
            HStack(spacing: 14) {
                pill(s.blackout ? "eye.slash.fill" : "eye.slash", "Black-out",
                     active: s.blackout) { link.send(command: .blackout) }
                pill(s.timerRunning ? "pause.fill" : "play.fill",
                     TimerControls.elapsedString(Double(s.elapsed)),
                     active: s.timerRunning) { link.send(command: .toggleTimer) }
                pill("arrow.counterclockwise", "Reset") { link.send(command: .resetTimer) }
            }
        }
        .padding(20)
    }

    private func bigButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 40, weight: .semibold))
                Text(title).font(.headline)
            }
            .frame(maxWidth: .infinity).frame(height: 130)
            .background(Color.brand.opacity(0.9), in: RoundedRectangle(cornerRadius: 16))
            .foregroundStyle(.white)
        }
    }

    private func pill(_ icon: String, _ title: String, active: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption.monospacedDigit())
            }
            .frame(maxWidth: .infinity).frame(height: 64)
            .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(active ? Color.accentColor : .primary)
        }
    }
}
