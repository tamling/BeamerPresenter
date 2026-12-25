import Foundation
import UIKit
import CryptoKit
import MultipeerConnectivity

/// Peer-to-peer link between an iPhone remote and the presenting iPad, built on
/// MultipeerConnectivity (Wi-Fi / Bluetooth, no server, auto-discovery). One
/// instance acts either as the **presenter** (advertises, shows a pairing code,
/// admits one remote that proves it knows the code, applies its commands, pushes
/// state) or the **remote** (browses for a presenter, asks for the code, sends
/// commands, shows the pushed state). The session data channel is encrypted;
/// discovery is not, so nothing private goes into `discoveryInfo`.
///
/// Pairing (protocol 8, mutual): the presenter shows a random 6-digit code and
/// advertises a random nonce. The remote lists the presenters it finds by name
/// and sends nothing until the user picks one and types the code; only then does
/// it send that one peer HMAC-SHA256 over both nonces, keyed by the code, as the
/// invitation `context` — the code itself never travels — and the presenter
/// proves the same secret back over the session before the remote trusts it.
/// Only one remote is admitted at a time and further invitations are declined.
/// A peer that sends 3 bad proofs is ignored for a minute, and all proofs are
/// rate-limited, instead of re-rolling the code on anyone's failures (which let
/// any device keep the iPad's code changing under the speaker). The code is
/// re-rolled on every successful pairing, when that remote drops, and on request.
/// Everything a peer sends is ignored until it is the verified peer.
///
/// Known limit: whoever receives a proof can brute-force a 6-digit code offline,
/// so the remote must only ever prove to the presenter the user chose. Letting the
/// presenter prove first would just move that leak to any rogue remote. Closing it
/// for real needs a PAKE (SPAKE2/CPace) or a high-entropy secret shown as a QR code.
@MainActor
final class RemoteLink: NSObject, ObservableObject {
    enum Role { case presenter, remote }

    /// Remote side: why the last pairing attempt failed.
    enum PairingFailure { case wrongCode, unreachable }

    /// Remote side: whether a discovered presenter speaks our pairing protocol.
    enum Compatibility: Hashable { case compatible, presenterOutdated, remoteOutdated }

    /// Remote side: a presenter seen while browsing, offered to the user by name.
    /// The name is self-chosen by the advertiser, so it is a hint, not an identity.
    struct DiscoveredPresenter: Identifiable, Hashable {
        let id: MCPeerID
        /// When it was first seen, to tell apart rows that share a name.
        let order: Int
        let compatibility: Compatibility
        var name: String { id.displayName }
    }

    @Published private(set) var connected = false
    @Published private(set) var peerName: String?
    @Published private(set) var presenterState: PresenterState?   // remote side

    /// Presenter side: the 6-digit code to show on screen; the remote must enter it.
    @Published private(set) var pairingCode = ""
    /// Presenter side: invitations declined for a bad code since the last pairing.
    @Published private(set) var rejectedAttempts = 0
    /// Remote side: a presenter has been discovered nearby (prompt for the code).
    @Published private(set) var foundPresenter = false
    /// Remote side: the presenters discovered nearby, sorted by name, for the user
    /// to pick from — nobody is sent a proof of the code without being picked.
    @Published private(set) var presenters: [DiscoveredPresenter] = []
    /// Remote side: why the last pairing attempt failed, `nil` while none has.
    @Published private(set) var pairingFailure: PairingFailure?
    /// Remote side: an invitation is out and has neither paired nor failed yet.
    /// A second attempt meanwhile would replace the nonce the presenter's answer
    /// is checked against, so the remote would reject the very pairing it made.
    @Published private(set) var pairingInProgress = false

    /// Remote side: the last pairing attempt failed — let the user retry.
    var pairingFailed: Bool { pairingFailure != nil }

    /// Presenter side: called when a command arrives from the remote.
    var onCommand: ((RemoteCommand) -> Void)?

    // 8: 6-digit codes. A 7 remote would only ever send 4-digit proofs.
    private static let protocolVersion = 8
    static let codeDigits = 6
    private static let nonceBytes = 16
    private static let nonceKey = "n"
    /// Advertised (not secret), so a remote can tell an outdated presenter apart
    /// from a wrong code. Presenters from before it existed advertise only "n".
    private static let versionKey = "v"
    /// Anyone can advertise, so the picker keeps at most this many presenters
    /// (memory only; the list scrolls, so it is high enough not to be a cheap
    /// way to crowd the real iPad out).
    private static let maxListed = 256
    /// Bad proofs from one peer before the presenter ignores it for `lockout`.
    private static let failuresBeforeLockout = 3
    private static let lockout: TimeInterval = 60
    /// Bad proofs from all peers per `lockout` window before every invitation is
    /// declined. A fresh `MCPeerID` costs nothing, so the per-peer limit alone
    /// does not bound online guessing.
    private static let failuresPerWindow = 10
    /// An accepted invitation that never connects must not block pairing.
    private static let pendingTimeout: TimeInterval = 20

    private let role: Role
    private let serviceType = "bp-remote"
    private let myPeerID = MCPeerID(displayName: String(UIDevice.current.name.prefix(60)))
    private lazy var session: MCSession = {
        let s = MCSession(peer: myPeerID, securityIdentity: nil, encryptionPreference: .required)
        s.delegate = self
        return s
    }()
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    // The one peer whose packets count, on either side, plus (presenter side) the
    // invitation that has been accepted but has not connected yet.
    private var verifiedPeer: MCPeerID?
    private var pendingPeer: MCPeerID?
    private var pendingNonce = Data()
    private var pendingSince = Date.distantPast

    // Presenter side: the nonce published alongside the code, and recent bad
    // proofs per peer and overall (pruned after `lockout`).
    private var pairingNonce = Data()
    private struct Failures { var count: Int; var last: Date }
    private var peerFailures: [MCPeerID: Failures] = [:]
    private var recentFailures: [Date] = []

    // Remote side: presenters seen while browsing (with their nonce), the code
    // the user typed, and the nonce sent to the one presenter invited.
    private struct Found { var nonce: Data; let version: Int; let order: Int }
    private var foundPeers: [MCPeerID: Found] = [:]
    private var seenCount = 0
    private var remoteCode = ""
    private var invitedNonces: [MCPeerID: Data] = [:]
    // The presenter nonce the proof was made over, so a re-advertised nonce that
    // arrives mid-handshake cannot make the presenter's answer look wrong.
    private var invitedPresenterNonce = Data()
    private var reachedConnecting = false
    private var attempt = 0
    private var pairingTimeout: Task<Void, Never>?

    init(role: Role) { self.role = role; super.init() }

    /// `title` is deliberately not advertised: `discoveryInfo` is readable by any
    /// unpaired browser, so the deck name only travels inside `PresenterState`.
    func start(title: String = "") {
        switch role {
        case .presenter:
            startAdvertising()
        case .remote:
            let b = MCNearbyServiceBrowser(peer: myPeerID, serviceType: serviceType)
            b.delegate = self
            b.startBrowsingForPeers()
            browser = b
        }
    }

    func stop() {
        pairingTimeout?.cancel(); pairingTimeout = nil
        advertiser?.stopAdvertisingPeer(); advertiser = nil
        browser?.stopBrowsingForPeers(); browser = nil
        session.disconnect()
        connected = false; peerName = nil; presenterState = nil
        pairingCode = ""; pairingNonce = Data(); rejectedAttempts = 0
        peerFailures.removeAll(); recentFailures.removeAll()
        foundPresenter = false; presenters = []; pairingFailure = nil; pairingInProgress = false
        verifiedPeer = nil; pendingPeer = nil; pendingNonce = Data()
        foundPeers.removeAll(); invitedNonces.removeAll(); invitedPresenterNonce = Data()
        remoteCode = ""; reachedConnecting = false
    }

    /// Presenter side: advertise a fresh code and nonce. Called on start and on
    /// every re-roll, so a leaked code does not outlive the pairing it was shown for.
    private func startAdvertising() {
        guard role == .presenter else { return }
        advertiser?.stopAdvertisingPeer()
        pairingCode = Self.makeCode()
        pairingNonce = Self.makeNonce()
        let info = [Self.nonceKey: pairingNonce.base64EncodedString(),
                    Self.versionKey: String(Self.protocolVersion)]
        let a = MCNearbyServiceAdvertiser(peer: myPeerID, discoveryInfo: info, serviceType: serviceType)
        a.delegate = self
        a.startAdvertisingPeer()
        advertiser = a
    }

    /// Presenter side: show a new code on request (e.g. it was seen by the room).
    func newPairingCode() {
        guard role == .presenter, advertiser != nil else { return }
        startAdvertising()
    }

    /// Remote side: whether another discovered presenter uses the same name, so
    /// the user is warned that one of them may be posing as the other.
    func isAmbiguous(_ presenter: DiscoveredPresenter) -> Bool {
        presenters.contains { $0.id != presenter.id && $0.name == presenter.name }
    }

    /// Remote side: for a name shared by several presenters, this one's place in
    /// the order they were first seen (1-based); `nil` when the name is unique.
    func duplicateRank(_ presenter: DiscoveredPresenter) -> Int? {
        let same = presenters.filter { $0.name == presenter.name }
        guard same.count > 1 else { return nil }
        return same.filter { $0.order < presenter.order }.count + 1
    }

    /// Remote side: try to pair with the presenter the user picked, using `code`.
    /// The proof goes to that one peer only: anyone who receives it can recover
    /// the code offline, so it is never broadcast to everything that advertises.
    func connect(code: String, to presenter: DiscoveredPresenter) {
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        guard role == .remote, !connected, !pairingInProgress,
              trimmed.count == Self.codeDigits,
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let found = foundPeers[presenter.id],
              found.version == Self.protocolVersion else { return }
        let presenterNonce = found.nonce
        remoteCode = trimmed
        pairingFailure = nil
        attempt += 1
        invitedNonces.removeAll()
        reachedConnecting = false
        let nonce = Self.makeNonce()
        let request = PairingRequest(bpPairing: Self.protocolVersion, nonce: nonce,
                                     proof: Self.proof("remote", code: remoteCode,
                                                       presenterNonce: presenterNonce,
                                                       remoteNonce: nonce))
        guard let data = try? JSONEncoder().encode(request) else { return }
        invitedNonces[presenter.id] = nonce
        invitedPresenterNonce = presenterNonce
        pairingInProgress = true
        browser?.invitePeer(presenter.id, to: session, withContext: data, timeout: 12)
        startPairingTimeout()
    }

    /// Remote side: a declined invitation gives no callback, so report a failed
    /// attempt by timeout — one task per attempt, cancelled once it pairs, so a
    /// stale attempt can never flag a newer one.
    private func startPairingTimeout() {
        pairingTimeout?.cancel()
        let generation = attempt
        pairingTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 13_000_000_000)
            guard let self, !Task.isCancelled,
                  self.attempt == generation, !self.connected else { return }
            // Reaching .connecting means the presenter accepted the proof, so the
            // code was right and the link, not the code, is what failed.
            self.pairingFailure = self.reachedConnecting ? .unreachable : .wrongCode
            self.pairingInProgress = false
            // A session that connected but never proved itself would keep the
            // presenter thinking it is paired (and declining everyone); drop it.
            if self.reachedConnecting { self.session.disconnect() }
        }
    }

    /// Presenter side: the invited remote connected — prove the code back to it,
    /// then treat it as the one authorised peer.
    private func admit(_ peerID: MCPeerID) {
        guard role == .presenter, peerID == pendingPeer else { return }
        sendPairingProof(to: peerID, remoteNonce: pendingNonce)
        pendingPeer = nil
        verifiedPeer = peerID
        peerName = peerID.displayName
        rejectedAttempts = 0
        connected = true
        // The proof above used the old code; nobody can reuse it from here on.
        // Only the code changes: the advertised nonce stays, so the remote is
        // not handed a new one while it is still checking this proof.
        pairingCode = Self.makeCode()
    }

    /// Remote side: accept the link only once the presenter has proved the code
    /// too — a rogue advertiser accepts every invitation but cannot do this.
    private func verifyPresenterProof(_ frame: PairingFrame, from peerID: MCPeerID) {
        guard role == .remote, verifiedPeer == nil,
              frame.bpPairing == Self.protocolVersion,
              let remoteNonce = invitedNonces[peerID],
              Self.isValidProof(frame.proof, "presenter", code: remoteCode,
                                presenterNonce: invitedPresenterNonce,
                                remoteNonce: remoteNonce) else { return }
        pairingTimeout?.cancel(); pairingTimeout = nil
        verifiedPeer = peerID
        peerName = peerID.displayName
        pairingFailure = nil
        pairingInProgress = false
        connected = true
    }

    private func sendPairingProof(to peer: MCPeerID, remoteNonce: Data) {
        let frame = PairingFrame(bpPairing: Self.protocolVersion,
                                 proof: Self.proof("presenter", code: pairingCode,
                                                   presenterNonce: pairingNonce,
                                                   remoteNonce: remoteNonce))
        guard let data = try? JSONEncoder().encode(frame) else { return }
        try? session.send(data, toPeers: [peer], with: .reliable)
    }

    /// Presenter side: whether invitations from `peer` are ignored right now —
    /// it sent too many bad proofs lately, or everyone together did.
    /// Checked before the proof on purpose: while the global limit holds, a right
    /// guess is declined too, or the limit would not slow guessing at all. The
    /// price is a residual DoS: ~10 bogus proofs a minute keep pairing blocked.
    private func isLockedOut(_ peer: MCPeerID, now: Date = Date()) -> Bool {
        peerFailures = peerFailures.filter { now.timeIntervalSince($0.value.last) < Self.lockout }
        recentFailures.removeAll { now.timeIntervalSince($0) >= Self.lockout }
        if recentFailures.count >= Self.failuresPerWindow { return true }
        return (peerFailures[peer]?.count ?? 0) >= Self.failuresBeforeLockout
    }

    /// Presenter side: a bad proof. Count it against that peer only; the code
    /// stays, so a stranger's failures cannot change it under the speaker.
    private func noteRejectedInvitation(from peer: MCPeerID, now: Date = Date()) {
        rejectedAttempts += 1
        var f = peerFailures[peer] ?? Failures(count: 0, last: now)
        f.count += 1
        f.last = now
        peerFailures[peer] = f
        recentFailures.append(now)
    }

    private static func makeCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    private static func makeNonce() -> Data {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }

    private static func proofMessage(_ label: String, _ presenterNonce: Data, _ remoteNonce: Data) -> Data {
        var m = Data(label.utf8)
        m.append(presenterNonce)
        m.append(remoteNonce)
        return m
    }

    private static func proof(_ label: String, code: String,
                              presenterNonce: Data, remoteNonce: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(
            for: proofMessage(label, presenterNonce, remoteNonce),
            using: SymmetricKey(data: Data(code.utf8))))
    }

    private static func isValidProof(_ proof: Data, _ label: String, code: String,
                                     presenterNonce: Data, remoteNonce: Data) -> Bool {
        guard !code.isEmpty else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof,
            authenticating: proofMessage(label, presenterNonce, remoteNonce),
            using: SymmetricKey(data: Data(code.utf8)))
    }

    /// A peer's state is untrusted input: clamp it into ranges the UI can render.
    /// Unbounded `Int`s trap in `index + 1` and in the timer formatters, and an
    /// unbounded note wedges the main thread in the SwiftUI text.
    private static func sanitized(_ s: PresenterState) -> PresenterState {
        var out = s
        out.title = String(s.title.prefix(200))
        out.note = String(s.note.prefix(20_000))
        out.pageCount = min(max(s.pageCount, 0), 100_000)
        out.index = min(max(s.index, 0), max(out.pageCount - 1, 0))
        out.elapsed = min(max(s.elapsed, 0), 24 * 3600)
        return out
    }

    func send(command: RemoteCommand) { send(.command(command)) }
    func send(state: PresenterState) { send(.state(state)) }

    private func send(_ packet: RemotePacket) {
        guard let peer = verifiedPeer,
              let data = try? JSONEncoder().encode(packet) else { return }
        try? session.send(data, toPeers: [peer], with: .reliable)
    }

    /// The remote's proof of the code, carried in the invitation `context`.
    private struct PairingRequest: Codable {
        var bpPairing: Int
        var nonce: Data
        var proof: Data
    }

    /// The presenter's proof of the code, sent over the session once connected.
    /// Separate from `RemotePacket`, so an unverified peer can send nothing else.
    private struct PairingFrame: Codable {
        var bpPairing: Int
        var proof: Data
    }
}

extension RemoteLink: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        Task { @MainActor in
            switch state {
            case .connecting:
                if self.role == .remote { self.reachedConnecting = true }
            case .connected:
                // Presenter: admit the remote it accepted. Remote: stay untrusted
                // until the presenter's proof arrives and verifies.
                self.admit(peerID)
            case .notConnected:
                if peerID == self.verifiedPeer {
                    // A paired peer dropping is not a pairing failure.
                    self.verifiedPeer = nil
                    self.invitedNonces[peerID] = nil
                    self.connected = false; self.peerName = nil; self.presenterState = nil
                    // Presenter: show a fresh code, so the old one cannot be reused.
                    if self.role == .presenter { self.startAdvertising() }
                } else {
                    if peerID == self.pendingPeer { self.pendingPeer = nil }
                    // Remote: an invitation that came back without pairing failed;
                    // the framework gives no reason, so fall back to the heuristic.
                    if self.role == .remote, self.verifiedPeer == nil,
                       self.invitedNonces[peerID] != nil {
                        self.pairingFailure = self.reachedConnecting ? .unreachable : .wrongCode
                        self.pairingInProgress = false
                    }
                }
            @unknown default: break
            }
        }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        if let frame = try? JSONDecoder().decode(PairingFrame.self, from: data) {
            Task { @MainActor in self.verifyPresenterProof(frame, from: peerID) }
            return
        }
        guard let packet = try? JSONDecoder().decode(RemotePacket.self, from: data) else { return }
        Task { @MainActor in
            guard peerID == self.verifiedPeer else { return }
            switch packet {
            case .command(let c): if self.role == .presenter { self.onCommand?(c) }
            case .state(let s):   if self.role == .remote { self.presenterState = Self.sanitized(s) }
            }
        }
    }

    nonisolated func session(_ s: MCSession, didReceive stream: InputStream, withName: String, fromPeer: MCPeerID) {}
    nonisolated func session(_ s: MCSession, didStartReceivingResourceWithName: String, fromPeer: MCPeerID, with: Progress) {}
    nonisolated func session(_ s: MCSession, didFinishReceivingResourceWithName: String, fromPeer: MCPeerID, at: URL?, withError: Error?) {}
}

extension RemoteLink: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                                didReceiveInvitationFromPeer peerID: MCPeerID,
                                withContext context: Data?,
                                invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        Task { @MainActor in
            // Drop an accepted invitation that never connected, then take one
            // remote at a time: decline while a remote is pending or paired.
            if let pending = self.pendingPeer,
               Date().timeIntervalSince(self.pendingSince) > Self.pendingTimeout,
               !self.session.connectedPeers.contains(pending) {
                self.pendingPeer = nil
            }
            guard self.verifiedPeer == nil, self.pendingPeer == nil else {
                invitationHandler(false, nil); return
            }
            if self.isLockedOut(peerID) { invitationHandler(false, nil); return }
            // Not a BeamerPresenter 8 remote at all — not a guess at the code.
            guard let data = context,
                  let request = try? JSONDecoder().decode(PairingRequest.self, from: data),
                  request.bpPairing == Self.protocolVersion,
                  request.nonce.count == Self.nonceBytes else {
                invitationHandler(false, nil); return
            }
            // Accept only a proof of the code we are showing, never the code itself.
            guard Self.isValidProof(request.proof, "remote", code: self.pairingCode,
                                    presenterNonce: self.pairingNonce,
                                    remoteNonce: request.nonce) else {
                invitationHandler(false, nil)
                self.noteRejectedInvitation(from: peerID)
                return
            }
            self.pendingPeer = peerID
            self.pendingNonce = request.nonce
            self.pendingSince = Date()
            invitationHandler(true, self.session)
        }
    }
}

extension RemoteLink: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID,
                             withDiscoveryInfo info: [String: String]?) {
        Task { @MainActor in
            // Only a BeamerPresenter 7+ presenter advertises a pairing nonce. No
            // invitation goes out here: the user has to pick this peer first.
            guard let encoded = info?[Self.nonceKey],
                  let nonce = Data(base64Encoded: encoded),
                  nonce.count == Self.nonceBytes else { return }
            // No version key: a 7 presenter, which still shows 4-digit codes.
            let version = info?[Self.versionKey].flatMap { Int($0) } ?? 7
            if var known = self.foundPeers[peerID] {
                // Same peer re-advertising (its code was re-rolled): new nonce,
                // same place in the list.
                known.nonce = nonce
                self.foundPeers[peerID] = known
            } else {
                guard self.foundPeers.count < Self.maxListed else { return }
                self.seenCount += 1
                self.foundPeers[peerID] = Found(nonce: nonce, version: version, order: self.seenCount)
            }
            self.refreshPresenters()
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            self.foundPeers[peerID] = nil
            self.invitedNonces[peerID] = nil
            self.refreshPresenters()
        }
    }
}

extension RemoteLink {
    /// Remote side: republish the discovered presenters for the picker.
    fileprivate func refreshPresenters() {
        presenters = foundPeers.map { peer, found in
            let compatibility: Compatibility =
                found.version < Self.protocolVersion ? .presenterOutdated
                : found.version > Self.protocolVersion ? .remoteOutdated : .compatible
            return DiscoveredPresenter(id: peer, order: found.order, compatibility: compatibility)
        }
        .sorted {
            switch $0.name.localizedCaseInsensitiveCompare($1.name) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return $0.order < $1.order
            }
        }
        foundPresenter = !presenters.isEmpty
    }
}
