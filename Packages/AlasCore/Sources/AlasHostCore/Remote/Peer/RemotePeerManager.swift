import Foundation
import Observation
import AlasFoundation
import AlasModel
import AlasPlatform
import AlasFeatures
import AlasCode
import AlasAgents

/// Owns this Mac's outbound peers: the persisted records, one link each, and
/// both halves of reciprocal pairing. Session traffic over the links is
/// consumed by `FederatedSessionsProvider` through `FederatedPeerLinks`; a
/// frame is only handed over when the link carries sessions.
///
/// **The owner must call `disconnectAll()` before releasing this manager.**
/// It holds a `RemotePeerConnection` per peer, and dropping the last reference
/// to one of those is not enough to close it: a connected link keeps itself,
/// its task, and an authenticated socket to the peer alive until `disconnect()`
/// is called. Releasing the manager without `disconnectAll()` leaks one of each
/// per connected peer.
@MainActor
@Observable
public final class RemotePeerManager {
    public struct LocalIdentity: Equatable, Sendable {
        public let serverId: String
        public let name: String
        /// Advertised beside `name` when pairing, so the far side's record
        /// has it before the first `hello`.
        public let icon: PeerIcon?
        public let origins: [String]
        /// Base64 of this Mac's peer identity public key, advertised so the
        /// far side can pin it. Empty when this build has no key, which
        /// leaves the far side's record unverified rather than wrong.
        public let publicKey: String

        public init(serverId: String, name: String, icon: PeerIcon? = nil, origins: [String], publicKey: String = "") {
            self.serverId = serverId
            self.name = name
            self.icon = icon
            self.origins = origins
            self.publicKey = publicKey
        }
    }

    public enum AddError: Error, Equatable, Sendable {
        case invalidLink
        case expiredCode
        case originRejected
        case approvalExpired
        case approvalDisabled
        case unreachable
        /// This Mac advertises no address a peer could dial back on, so the
        /// exchange cannot complete even if the far side is reachable.
        case noLocalAddress
        /// The far side's reciprocal pair-back was never confirmed within
        /// `addPeer`'s wait: it neither redeemed our counter-code (which
        /// would have set `localDeviceId`) nor gave any other signal, because
        /// a failed pair-back on its end produces no error message routed
        /// back to us — only silence. The half-completed peer has already
        /// been forgotten.
        case reciprocalPairingFailed
        /// The peer this link was re-pairing was forgotten while the network
        /// round trip was still in flight. Reporting either success or a
        /// pairing failure would misrepresent what happened — the user's own
        /// Forget is why nothing was added, not anything about the exchange.
        case cancelled
        /// Something answered with key material it could not prove it holds.
        case identityUnproven
        /// A record for this identity already exists and is pinned to a
        /// DIFFERENT key. The exchange is refused rather than applied: this
        /// is the shape an impersonation takes — a live pairing code
        /// redeemed while advertising an established peer's `serverId` —
        /// and it is also what a genuine key rotation looks like, which is
        /// why the way out is the user's own Forget, never an automatic
        /// re-key.
        case identityRebindRefused
        /// This Mac asked for a narrower token (`pairingScope`) and the far
        /// side's build does not grant one. Nothing was kept.
        case scopeUnsupported
    }

    public typealias MakeConnection = @MainActor (RemotePeer, @escaping @MainActor (RemotePeerConnection.Event) -> Void) -> any RemotePeerConnecting

    public private(set) var peers: [RemotePeer]
    public private(set) var states: [String: RemotePeerConnection.State] = [:]
    /// Called with a `RemoteDevice.id` when forgetting a peer, or narrowing
    /// one of its devices, should also cut its live inbound socket. `AppState` points this at
    /// `RemoteServer.disconnectDevice`, which is what makes `forget` sever a
    /// peer's access immediately: revoking the device record alone would leave
    /// an already-open socket authorized until it happened to close.
    @ObservationIgnored public var onRevokeDevice: (@MainActor (String) -> Void)?
    /// Called when the pairing with a peer ended: its link refused this Mac's
    /// confirmed token, or (`forgotten`) the user forgot it here.
    @ObservationIgnored public var onPeerRevoked: (@MainActor (_ serverId: String, _ name: String, _ forgotten: Bool) -> Void)?
    /// `FederatedPeerLinks` sink. Set by `FederatedSessionsProvider`.
    @ObservationIgnored public var onFederationEvent: (@MainActor (FederatedPeerLinkEvent) -> Void)?
    /// Peer console events, kept off the federation fan-out: they belong to
    /// one attachment on this Mac, never to ACP subscribers.
    @ObservationIgnored public var onConsoleEvent: (@MainActor (_ serverId: String, PeerConsoleEvent) -> Void)?
    public enum DeviceUpdate: Sendable {
        case connectionChanged
        case message(PeerDeviceEvent)
    }

    @ObservationIgnored private var deviceListeners: [String: [UUID: @MainActor (DeviceUpdate) -> Void]] = [:]
    /// Run endpoint forward events, kept off the federation fan-out like
    /// console events: they belong to this Mac's own forwards to that peer.
    @ObservationIgnored public var onPortForwardEvent: (@MainActor (_ serverId: String, PeerPortForwardEvent) -> Void)?
    /// Peer host-protocol messages, kept off the federation fan-out like
    /// console events: they answer this Mac's own host channel to that peer.
    @ObservationIgnored public var onHostMessage: (@MainActor (_ serverId: String, HostServerMessage) -> Void)?
    /// Host-protocol requests a peer sends back over this Mac's link to it,
    /// from a link that carries sessions. Set by whoever serves them before
    /// the links connect: only then do they offer to.
    @ObservationIgnored public var onPeerHostRequest: (@MainActor (_ peerId: String, HostClientMessage) -> Void)?
    /// Told when a peer's link may have gone up or down, or its record went.
    @ObservationIgnored public var onLinkChanged: (@MainActor (_ peerId: String) -> Void)?
    /// Optional features each peer advertised in its latest `hello`, by
    /// `serverId`. In memory only: every connection re-announces them.
    public private(set) var capabilities: [String: Set<String>] = [:]
    /// The release each online peer that is a headless host said it runs,
    /// by `serverId`, from its `hello`.
    public private(set) var hostVersions: [String: String] = [:]
    /// The latest ping round trip to each online peer, by `serverId`. Absent
    /// until the first ping comes back.
    public private(set) var roundTrips: [String: Duration] = [:]

    private let store: RemotePeerStore
    private let pairing: RemotePairingService
    private let pairer: RemotePeerPairer
    private let localIdentity: @MainActor () -> LocalIdentity
    private let makeConnection: MakeConnection
    private let now: () -> Date
    /// How long `addPeer` waits for A's reciprocal call to redeem our
    /// counter-code before giving up and reporting failure. Real wall-clock
    /// time — never `now()`, which tests freeze — so a confirmation that
    /// already landed resolves with no real wait, and one that never lands
    /// times out for real rather than spinning forever. Must cover the
    /// reciprocal pairer's own worst case: up to `RemoteHTTPResponder`'s
    /// 8-origin cap, each tried with `RemotePeerPairer`'s 4s per-origin
    /// timeout, i.e. up to 32s — a shorter window would report a
    /// legitimately-slow-but-working exchange as failed. 35s leaves a
    /// margin above that ceiling without making a genuinely dead exchange
    /// hang the UI far longer than the worst case that can still succeed.
    private let reciprocalConfirmationTimeout: TimeInterval
    /// Reciprocal confirmations that arrived before the local record they
    /// belong to existed, keyed by the counter-code they redeemed — NOT by
    /// `serverId`. A's reciprocal call competes with A's own reply to our
    /// original request — A schedules it right after redeeming our code,
    /// before A's HTTP response has even finished transmitting — so it can
    /// land on our `/pair` endpoint before our own `addPeer` has returned
    /// from the network call that will create this record. Without
    /// buffering, `handleInboundPeer`'s lookup finds nothing and silently
    /// drops the only confirmation this attempt will ever get.
    ///
    /// Keying by `serverId` alone is not enough: if an EARLIER attempt for
    /// the same peer sent its counter-code, got a reciprocal callback back
    /// (which buffers here), but then lost its OWN `/pair` reply to a
    /// network glitch, `addPeer` for that attempt returns early and never
    /// reaches `upsert` — leaving this entry unconsumed. A LATER, unrelated
    /// retry for the SAME peer, still well within any reasonable time
    /// window, would then wrongly adopt that stale entry as its own
    /// confirmation, even though ITS OWN reciprocal leg might still fail.
    /// Keying by the counter-code itself — a fresh, unique value `addPeer`
    /// mints for every attempt — means only the confirmation an attempt's
    /// own counter-code actually earns can ever satisfy it.
    ///
    /// `waitForReciprocalRedemption` consumes the entry for its OWN
    /// counter-code the moment one appears, applying it to the peer record
    /// directly. Entries older than `reciprocalConfirmationTimeout` are
    /// pruned whenever a new one arrives, so a confirmation that is never
    /// claimed by any attempt does not accumulate forever.
    @ObservationIgnored private var pendingReciprocalConfirmations: [String: (serverId: String, publicKey: String?, localDeviceId: String, receivedAt: Date)] = [:]
    /// Counter-codes for `addPeer` attempts that already gave up — reported
    /// failure or timed out waiting — keyed to when that happened. The far
    /// side's own retries run on their own schedule and have no way to know
    /// this attempt already ended, so its reciprocal call can still land
    /// afterward; checked before buffering in `handleInboundPeer` so a
    /// late-arriving one is checked for revocation the moment it lands
    /// rather than buffered with nothing left to ever claim or sweep it.
    /// Retained for `RemotePairingService.codeTTL`, not just
    /// `reciprocalConfirmationTimeout`: the far side can still redeem this
    /// counter-code for as long as it stays valid there, well after this
    /// attempt's own wait gave up.
    @ObservationIgnored private var endedCounterCodes: [String: Date] = [:]
    /// Bumped by `forget` for the identity it just removed. `addPeer` and
    /// `handleInboundPeer` each capture this count for their target
    /// identity before their own network round trip, then compare again
    /// right before `upsert` — if it changed, something happened to this
    /// identity while this attempt was in flight, so its own now-stale
    /// result must not clobber whatever the current, more current state is.
    /// This covers more than "the peer THIS attempt itself created was
    /// forgotten": two concurrent exchanges for the SAME previously-unknown
    /// identity (e.g. a doubled add, or a retried pair-back) can each
    /// observe "nothing exists yet" at their own start, so neither's own
    /// before/after existence check alone would ever catch one of them
    /// resurrecting a peer the OTHER sibling's success let the user forget.
    @ObservationIgnored private var forgetGenerationByServerId: [String: Int] = [:]
    /// The forget-generation for a redemption's identity, captured
    /// synchronously by `notePeerPairingArrived` at the moment a `/pair`
    /// redemption fires — before the `onPeerPaired` →
    /// `Task { @MainActor in ... }` hop that schedules `handleInboundPeer`
    /// introduces an arbitrary delay. Keyed by the device THIS redemption
    /// just minted — unique per attempt — rather than by `serverId`: two
    /// concurrent redemptions for the SAME identity would otherwise share
    /// one slot, and the later one's snapshot would silently overwrite the
    /// earlier one's, so a handler consuming an entry someone else wrote
    /// would compare against the wrong baseline and could miss its OWN
    /// exchange's peer having been forgotten out from under it. Consumed
    /// (and removed) the first time `handleInboundPeer` runs for that
    /// device.
    @ObservationIgnored private var startGenerationAtRedeem: [String: Int] = [:]

    private func forgetGeneration(for serverId: String) -> Int {
        forgetGenerationByServerId[serverId] ?? 0
    }
    /// The last real wall-clock time `forget` removed a peer for a given
    /// `serverId`. `addPeer` cannot snapshot a per-identity generation
    /// before its own network round trip the way `handleInboundPeer` can —
    /// it does not learn which identity it is even talking to until the
    /// reply names it — so it instead records when IT started and, once
    /// the identity is known, checks whether that identity was forgotten
    /// at or after that time. This also catches a peer created by a
    /// completely unrelated, concurrent INBOUND pairing for the same
    /// identity that this attempt could never have known about in advance.
    @ObservationIgnored private var lastForgottenAt: [String: Date] = [:]
    /// The counter-code of whichever attempt — `addPeer` or
    /// `handleInboundPeer`'s responder branch — most recently called
    /// `upsert` for a given `serverId`. Lets a timed-out attempt's rollback
    /// tell "am I still the last one to have upserted this row" apart from
    /// "did a sibling's own reciprocal confirmation merely update
    /// `localDeviceId` directly" (which never touches this map, since it
    /// bypasses `upsert` entirely) — a value-based comparison of the row
    /// itself cannot make that distinction when a genuinely different
    /// upsert happens to write the same values this attempt did.
    @ObservationIgnored private var lastUpsertOwnerByServerId: [String: String] = [:]
    /// The last known GENUINELY confirmed (or user-durable) state for a
    /// given identity — as opposed to `peers.first(where:)`, which can just
    /// as easily show another, still-uncommitted sibling attempt's own
    /// provisional write. `addPeer` captures this at publication,
    /// after its own round trip, specifically so that when its own
    /// reciprocal exchange fails, rolling back reaches all the way to the
    /// last state actually worth keeping — not merely "whatever the row
    /// happened to hold a moment ago" — even across a chain of several
    /// overlapping, ultimately-failed attempts for the same identity.
    /// Updated only by genuine confirmation or restoration, never by a
    /// bare provisional `upsert`; cleared by `forget` and
    /// `removeProvisionalPeer`.
    @ObservationIgnored private var durableStateByServerId: [String: RemotePeer] = [:]
    @ObservationIgnored private var connections: [String: any RemotePeerConnecting] = [:]
    @ObservationIgnored private var isActive = false
    private struct ApprovedInbound {
        let request: RemotePeerPairingRequest
        let localPeer: ApprovalPeer
        var previous: RemotePeer?
        var previousOwner: String?

        public init(request: RemotePeerPairingRequest, localPeer: ApprovalPeer, previous: RemotePeer? = nil, previousOwner: String? = nil) {
            self.request = request
            self.localPeer = localPeer
            self.previous = previous
            self.previousOwner = previousOwner
        }
    }
    @ObservationIgnored private var approvedInbound: [String: ApprovedInbound] = [:]
    private typealias PairingPredecessor = (peer: RemotePeer?, owner: String?)
    /// Inbound cancellation can invalidate a predecessor while outbound
    /// pairing awaits reciprocal confirmation.
    @ObservationIgnored private var outboundPredecessors: [String: PairingPredecessor] = [:]
    @ObservationIgnored private var approvedCounterCodes: Set<String> = []
    @ObservationIgnored private var provisionalOwners: Set<String> = []

    private func savePeers() {
        store.save(peers.compactMap { peer in
            isProvisional(peer.serverId) ? durableStateByServerId[peer.serverId] : peer
        })
    }

    private func isProvisional(_ serverId: String) -> Bool {
        lastUpsertOwnerByServerId[serverId].map { provisionalOwners.contains($0) } ?? false
    }

    public init(store: RemotePeerStore,
         pairing: RemotePairingService,
         pairer: RemotePeerPairer = .live,
         reciprocalConfirmationTimeout: TimeInterval = 35,
         localIdentity: @escaping @MainActor () -> LocalIdentity,
         makeConnection: MakeConnection? = nil,
         now: @escaping () -> Date = { Date() }) {
        self.store = store
        self.pairing = pairing
        self.pairer = pairer
        self.reciprocalConfirmationTimeout = reciprocalConfirmationTimeout
        self.localIdentity = localIdentity
        self.makeConnection = makeConnection ?? { peer, onEvent in
             // `expectedServerId` binds the link to the identity this record
             // was paired with: the socket's `hello` must report it or the
             // connection is refused, and the /health probe must report it
             // before a refused upgrade counts as "our token was revoked".
             // Without it, whatever answers a stored address decides both.
             // `expectedPublicKey` is what turns that from a string
             // comparison into proof: the socket has to sign this link's own
             // challenge with the key the record was pinned to at pairing
             // time. Nil only for records paired before that existed.
             RemotePeerConnection(
                 origins: peer.origins,
                 lastOrigin: peer.lastOrigin,
                 token: peer.token,
                 expectedServerId: peer.serverId,
                 expectedPublicKey: peer.publicKey,
                 config: .init(pingInterval: 10),
                 discoverOrigins: {
                     RemoteTailscale.discover(peer: peer, local: localIdentity())
                 }, onEvent: onEvent)
        }
        self.now = now
        self.peers = store.load()
        // `reduce`, not `Dictionary(uniqueKeysWithValues:)`: a corrupted
        // store with a duplicate `serverId` must not crash init.
        self.durableStateByServerId = self.peers.reduce(into: [:]) { $0[$1.serverId] = $1 }
        recordProvenKeysOfEarlierPairings()
    }

    /// Devices made before they recorded keys. A record holding both a token
    /// and a key paired two ways, and its key was proved by this Mac's own
    /// `/pair`, so the device that peer reaches this Mac with is proven too.
    /// An inbound-only record never proved a key, and stays unproven.
    private func recordProvenKeysOfEarlierPairings() {
        for peer in peers where !peer.token.isEmpty {
            guard let key = peer.publicKey, !key.isEmpty, let deviceId = peer.localDeviceId,
                  let device = pairing.device(id: deviceId), device.peerPublicKey == nil,
                  device.peerServerId == peer.serverId else { continue }
            pairing.recordPeerPublicKey(key, deviceId: deviceId)
        }
    }

    // MARK: - Pairing

    /// `localIdentity()`, with its origins capped to `RemotePairingLink.maxOrigins`.
    /// A Mac with more advertised addresses than that (several interfaces
    /// plus configured allowed hosts) would otherwise send an advertisement
    /// the receiving Mac rejects outright — it can never tell "too many
    /// legitimate addresses" apart from a hostile one, so it enforces the
    /// same bound on every advertisement it receives.
    private func boundedIdentity() -> LocalIdentity {
        let me = localIdentity()
        return LocalIdentity(serverId: me.serverId, name: me.name, icon: me.icon,
                             origins: Array(me.origins.prefix(RemotePairingLink.maxOrigins)),
                             publicKey: me.publicKey)
    }

    /// Signs a redeem of `code` as this Mac, when there is a key to sign
    /// with. Set by whoever owns the identity key.
    @ObservationIgnored public var signRedeem: (@MainActor (_ code: String, _ serverId: String) -> String?)?
    /// What the token this Mac asks for when it adds a peer may do. A headless
    /// host asks for `.delegation`: it never shows a peer view, and its tokens
    /// sit in a file its agents can read. Needs `signRedeem`, since a Mac
    /// grants a narrower token only to a redeemer that proved its key.
    @ObservationIgnored public var pairingScope: RemoteDeviceScope = .full

    /// This Mac's proof for redeeming `code` under `advertisement`. Only with
    /// an advertised key, since the responder checks the proof against it.
    private func redeemProof(code: String, advertisement: RemotePeerAdvertisement) -> String? {
        guard advertisement.publicKey != nil else { return nil }
        return signRedeem?(code, advertisement.serverId)
    }

    /// This Mac's advertisement, with the key a peer should pin us to.
    private func advertisement(counterCode: String?) -> RemotePeerAdvertisement {
        let me = boundedIdentity()
        return RemotePeerAdvertisement(
            serverId: me.serverId, name: me.name, icon: me.icon, origins: me.origins, counterCode: counterCode,
            publicKey: me.publicKey.isEmpty ? nil : me.publicKey)
    }

    /// Whether writing `publicKey` for `serverId` would re-key a record that
    /// is already bound to different key material.
    ///
    /// This is the gate the whole issue turns on. A redeem only ever proves
    /// the caller held a live pairing code; the peer STORE keys on
    /// `serverId`, so without this check a code holder advertising an
    /// established peer's identity would have its own token and origin
    /// replace that peer's, and this Mac's outbound link would then dial the
    /// claimant under the peer's name.
    ///
    /// Checked against the durable snapshot as well as the live row, so a
    /// sibling attempt's provisional write cannot be used as cover for a
    /// rebind. A record with nothing pinned yet is not protected by this —
    /// there is no key to contradict — which is exactly why such records are
    /// surfaced as unverified until the user re-pairs them.
    private func wouldRebindIdentity(serverId: String, publicKey: String?) -> Bool {
        let existing = peers.first(where: { $0.serverId == serverId }) ?? durableStateByServerId[serverId]
        guard let pinned = existing?.publicKey, !pinned.isEmpty else { return false }
        return publicKey != pinned
    }

    /// Pastes another Mac's pairing link: redeems its code there while
    /// offering a counter-code so that Mac pairs back with us.
    public func addPeer(link: String) async -> AddError? {
        guard let parts = RemotePairingLink.parse(link) else { return .invalidLink }
        return await addPeer(code: parts.code, origins: parts.origins)
    }

    /// The same exchange with the code and origins already separated — a
    /// discovered instance supplies its origins, the user types its code.
    public func addPeer(code: String, origins: [String]) async -> AddError? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !origins.isEmpty else { return .invalidLink }
        let scope = pairingScope == .full ? nil : pairingScope
        return await completePairing(origins: origins, expectedPeer: nil, localPeer: nil, tokenScope: scope) { ad in
            await self.pairer.pair(origins: origins, code: code, deviceName: ad.name, advertisement: ad,
                                   proof: self.redeemProof(code: code, advertisement: ad), scope: scope)
        }
    }

    public func addApprovedPeer(expectedPeer: ApprovalPeer, localPeer: ApprovalPeer? = nil,
                         shouldPublish: () -> Bool = { true },
                         redeem: (RemotePeerAdvertisement) async -> RemotePeerPairer.Outcome) async -> AddError? {
        let me = boundedIdentity()
        guard !me.publicKey.isEmpty, RemotePeerAdvertisement.isPlausiblePublicKey(me.publicKey),
              !expectedPeer.publicKey.isEmpty,
              localPeer.map({ $0.serverID == me.serverId && $0.publicKey == me.publicKey }) ?? true
        else { return .identityUnproven }
        guard !wouldRebindIdentity(serverId: expectedPeer.serverID, publicKey: expectedPeer.publicKey)
        else { return .identityRebindRefused }
        return await completePairing(origins: expectedPeer.origins, expectedPeer: expectedPeer,
                                     localPeer: localPeer, shouldPublish: shouldPublish, redeem: redeem)
    }

    private func completePairing(origins: [String], expectedPeer: ApprovalPeer?, localPeer: ApprovalPeer?,
                                 tokenScope: RemoteDeviceScope? = nil,
                                 shouldPublish: () -> Bool = { true },
                                 redeem: (RemotePeerAdvertisement) async -> RemotePeerPairer.Outcome) async -> AddError? {
        let me = localPeer.map { LocalIdentity(serverId: $0.serverID, name: $0.name, icon: $0.icon, origins: $0.origins,
                                               publicKey: $0.publicKey) }
            ?? boundedIdentity()
        // With no advertisable address the counter-code is unusable: the far
        // side's pair-back finds nothing to dial, gives up, and revokes the
        // device it just minted for us. Reporting success here and failing
        // moments later on "revoked" would blame the wrong machine, so refuse
        // before minting a code and point the user at their own settings.
        guard !me.origins.isEmpty else { return .noLocalAddress }
        // The far side's real identity is not known until the reply names
        // it, so unlike `handleInboundPeer` this cannot snapshot a
        // per-identity generation before the round trip below — there is
        // no identity yet to key it by. Recording when THIS attempt itself
        // started, compared against `lastForgottenAt` once the identity is
        // known, catches the same race anyway: a Forget landing while this
        // round trip is in flight, whether for a peer this same attempt
        // would have re-paired or one a completely unrelated, concurrent
        // INBOUND pairing created for the identity this reply turns out to
        // name.
        let startedAt = Date()
        let counterCode = expectedPeer == nil ? pairing.beginPairing() : pairing.beginApprovedPairing()
        defer { outboundPredecessors.removeValue(forKey: counterCode) }
        if expectedPeer != nil {
            approvedCounterCodes.insert(counterCode)
            provisionalOwners.insert(counterCode)
        }
        let advertisement = RemotePeerAdvertisement(serverId: me.serverId, name: me.name, icon: me.icon, origins: me.origins,
            counterCode: counterCode, publicKey: me.publicKey.isEmpty ? nil : me.publicKey,
            acceptsInboundOnly: expectedPeer == nil ? true : nil)
        let outcome = await redeem(advertisement)
        if Task.isCancelled { endAttempt(counterCode: counterCode)
        return .cancelled }
        switch outcome {
        case .paired(let token, let serverId, let name, let icon, let publicKey, let origin, let inboundOnly):
            if let expectedPeer, serverId != expectedPeer.serverID || publicKey != expectedPeer.publicKey {
                endAttempt(counterCode: counterCode)
                return .identityUnproven
            }
            // An origin is an address, never an identity. Standing in for a
            // missing `serverId` with one would key the record — and the
            // `/health` probe's expected id, and the device records `forget`
            // revokes — on a string no peer will ever report, so the record
            // could never be matched again or revoked. A reply with no usable
            // identity is not a peer we can hold, so refuse the add. Only the
            // display name falls back to the origin.
            guard let serverId, !serverId.isEmpty else {
                endAttempt(counterCode: counterCode)
                return .unreachable
            }
            // This identity was forgotten at or after this attempt's own
            // start: either the user forgot a peer this attempt would have
            // re-paired, or a peer a concurrent INBOUND pairing created for
            // it while this attempt's own round trip was in flight.
            // `previousState` below would find nothing and `upsert` would
            // happily recreate the peer from this now-unwanted reply,
            // silently undoing that Forget. Bail out before touching
            // `peers` at all; any reciprocal confirmation that still
            // arrives for this counter-code is caught by `endAttempt`'s
            // own orphan check, since no peer row exists for this identity
            // anymore.
            if let forgottenAt = lastForgottenAt[serverId], forgottenAt >= startedAt {
                endAttempt(counterCode: counterCode)
                return .cancelled
            }
            // Whoever answered proved a key, but not the one this identity's
            // record is already bound to. Refusing here — before any write —
            // is what stops one live pairing code from redirecting an
            // established peer's link.
            if wouldRebindIdentity(serverId: serverId, publicKey: publicKey) {
                endAttempt(counterCode: counterCode)
                return .identityRebindRefused
            }
            // A headless host that cannot dial back answered without pairing
            // back, so no reciprocal confirmation is coming and this Mac
            // grants it nothing. Accepted only with the key the pairer proved,
            // never on a bare claim, and never for an approval, which always
            // pairs back.
            if inboundOnly {
                guard expectedPeer == nil, publicKey != nil else {
                    endAttempt(counterCode: counterCode)
                    return .identityUnproven
                }
                // Retired before the record exists, so nothing can still
                // redeem the counter-code into a grant the record then keeps.
                if let buffered = pendingReciprocalConfirmations.removeValue(forKey: counterCode) {
                    pairing.revoke(deviceId: buffered.localDeviceId)
                    onRevokeDevice?(buffered.localDeviceId)
                }
                pairing.cancelCode(counterCode)
                endAttempt(counterCode: counterCode)
                lastUpsertOwnerByServerId[serverId] = counterCode
                // No device was minted here, so an inbound-only record keeps
                // the one its peer reaches this Mac with.
                let previous = durableStateByServerId[serverId]
                upsert(serverId: serverId, name: name ?? origin, icon: icon, origins: origins,
                       lastOrigin: origin, token: token, publicKey: publicKey,
                       localDeviceId: previous?.isInboundOnly == true ? previous?.localDeviceId : nil,
                       tokenScope: tokenScope)
                durableStateByServerId[serverId] = peers.first { $0.serverId == serverId }
                return nil
            }
            // Snapshot the LAST GENUINELY DURABLE record for this identity,
            // if one exists — not `peers.first(where:)`, which could just as
            // easily show a still-uncommitted SIBLING attempt's own
            // provisional write in flight right now. If THIS attempt's own
            // reciprocal exchange fails, the previous relationship —
            // untouched by anything that happens here, and possibly still
            // entirely valid — must be restored rather than destroyed:
            // `redeemPeer` never revoked the OLD device this peer already
            // held, only a failed exchange from THIS attempt would revoke
            // the NEW one it just minted. Using the durable snapshot means
            // this reaches the true last-known-good state even across a
            // chain of several overlapping, ultimately-failed attempts,
            // rather than just undoing one sibling's edit into another's.
            let previousState = durableStateByServerId[serverId]
            let previousOwner = approvedInbound.values.first {
                $0.request.localDeviceId == previousState?.localDeviceId
            }?.request.counterCode
            outboundPredecessors[counterCode] = (previousState, previousOwner)
            lastUpsertOwnerByServerId[serverId] = counterCode
            upsert(serverId: serverId, name: name ?? origin, icon: icon, origins: origins,
                   lastOrigin: origin, token: token, publicKey: publicKey, localDeviceId: nil,
                   tokenScope: tokenScope)
            // `upsert` proves OUR call to A succeeded — nothing more. Our own
            // token is valid the instant A's HTTP reply arrives, so OUR
            // outbound link would come online just fine regardless of
            // whether A's reciprocal pair-back to US ever succeeds; watching
            // our own connection state proves nothing about A's leg of the
            // exchange. The only real proof is A's reciprocal call actually
            // landing on OUR /pair endpoint and being processed —
            // `handleInboundPeer`'s initiator branch, which records that by
            // writing `localDeviceId` on this very record. If A cannot reach
            // any of our origins, that call never arrives, and A's own
            // failure is invisible to us except by its absence: A revokes
            // the device it minted for us, but sends no error our way.
            guard let peer = peers.first(where: { $0.serverId == serverId }) else { return nil }
            if await waitForReciprocalRedemption(peerId: peer.id, counterCode: counterCode, ownFields: peer) {
                if shouldPublish() {
                    narrowEarlierDevices(peerId: peer.id)
                    if expectedPeer == nil, previousState?.isInboundOnly == true {
                        inheritAgentAccess(from: previousState, peerId: peer.id)
                    } else {
                        resetAgentAccess(serverId: serverId)
                    }
                    return nil
                }
                if lastUpsertOwnerByServerId[serverId] == counterCode {
                    let saved = outboundPredecessors[counterCode] ?? (peer: nil, owner: nil)
                    let predecessor = saved.owner == nil ? saved : validPredecessor(saved)
                    lastUpsertOwnerByServerId[serverId] = predecessor.owner
                    if let confirmed = peers.first(where: { $0.id == peer.id })?.localDeviceId {
                        pairing.revoke(deviceId: confirmed)
                        onRevokeDevice?(confirmed)
                    }
                    if let previous = predecessor.peer { restorePreviousState(previous, peerId: peer.id) }
                    else { removeProvisionalPeer(peerId: peer.id) }
                }
                endAttempt(counterCode: counterCode)
                return .cancelled
            }
            // The wait gave up without finding a match, but a confirmation
            // could still land in the buffer right at that boundary, or
            // arrive even later — the far side's own retries run on their
            // own schedule and have no way to know this attempt gave up.
            // A DIFFERENT, concurrent exchange for this same identity (an
            // inbound pairing, or another outbound attempt) could also have
            // upserted this same row while this attempt's own wait was
            // running; only roll back if THIS attempt is still the last one
            // to have upserted it, otherwise a newer exchange's genuine
            // success would be clobbered by this attempt's own, unrelated
            // timeout. Checked by ownership, not by comparing field values:
            // a SIBLING attempt's own reciprocal confirmation can also
            // update localDeviceId directly — bypassing `upsert` entirely —
            // completely independent of whichever attempt's upsert most
            // recently ran, so a value-based comparison could wrongly
            // treat a genuine, later upsert as a no-op when its written
            // values coincidentally match this attempt's own.
            if lastUpsertOwnerByServerId[serverId] == counterCode {
                let saved = outboundPredecessors[counterCode] ?? (peer: nil, owner: nil)
                // Only retained approvals own this cancellation chain. Keep
                // the existing restoration contract for older durable peers.
                let predecessor = saved.owner == nil ? saved : validPredecessor(saved)
                lastUpsertOwnerByServerId[serverId] = predecessor.owner
                if let previous = predecessor.peer {
                    restorePreviousState(previous, peerId: peer.id)
                } else {
                    // Not `forget`: this is this attempt's own automatic
                    // rollback, not a user-initiated cancellation, and a
                    // completely unrelated, concurrent INBOUND exchange for
                    // this same identity may still be awaiting its own
                    // pair-back. `forget` bumping the shared generation and
                    // revoking every device for the identity would fail
                    // that exchange's own generation check as collateral
                    // damage from a timeout it has nothing to do with.
                    removeProvisionalPeer(peerId: peer.id)
                }
            }
            endAttempt(counterCode: counterCode)
            return .reciprocalPairingFailed
        case .expiredCode:
            endAttempt(counterCode: counterCode)
            return .expiredCode
        case .originRejected:
            endAttempt(counterCode: counterCode)
            return .originRejected
        case .approvalExpired:
            endAttempt(counterCode: counterCode)
            return .approvalExpired
        case .approvalDisabled:
            endAttempt(counterCode: counterCode)
            return .approvalDisabled
        case .identityUnproven:
            endAttempt(counterCode: counterCode)
            return .identityUnproven
        case .identityRebindRefused:
            endAttempt(counterCode: counterCode)
            return .identityRebindRefused
        case .scopeUnsupported:
            // The far side may have redeemed the code and be pairing back
            // already. Nothing more may redeem it, and a device a pair-back
            // already made is revoked unless an earlier pairing still holds
            // the identity. The token it issued was dropped unheld.
            pairing.cancelCode(counterCode)
            endAttempt(counterCode: counterCode)
            return .scopeUnsupported
        case .unreachable:
            // Our own leg failing does not mean the peer's did: A's reply to
            // us can be lost on the wire after A already redeemed our
            // counter-code and paired back, authorizing a device with no
            // peer row this attempt will ever create to forget it by.
            endAttempt(counterCode: counterCode)
            return .unreachable
        }
    }

    /// An add that upgrades an inbound-only record gives the peer a new device
    /// here, in place of the one whose access someone already chose. The
    /// person adding the peer decided nothing about that access, so it carries
    /// over. The old device stays until `forget`, as for any re-pair: revoking
    /// it now could reach the peer as a refusal of the token it is only about
    /// to replace.
    private func inheritAgentAccess(from previous: RemotePeer?, peerId: String) {
        guard let previous, previous.isInboundOnly,
              let access = previous.localDeviceId.flatMap({ pairing.device(id: $0)?.agentAccess }),
              let deviceId = peers.first(where: { $0.id == peerId })?.localDeviceId else { return }
        _ = pairing.setAgentAccess(access, deviceId: deviceId)
    }

    /// Any other re-pair starts at off, on every device carrying the peer's
    /// identity: the tokens it replaces stay valid until `forget`, and the
    /// gate reads the device that authenticated, so a grant left on one of
    /// them would outlive what Settings shows.
    private func resetAgentAccess(serverId: String) {
        for device in pairing.devices where device.kind == .alasInstance && device.peerServerId == serverId {
            pairing.setAgentAccess(.off, deviceId: device.id)
        }
    }

    /// Marks an attempt's counter-code as over: drops a buffered confirmation
    /// for it if one already arrived (revoking its device only if orphaned —
    /// see `revokeIfOrphaned`), and remembers the code so that one arriving
    /// LATER — the far side's own retries run on their own schedule,
    /// independent of this attempt having given up — is checked the moment
    /// it lands in `handleInboundPeer` instead of being buffered with
    /// nothing left to ever claim or sweep it.
    private func endAttempt(counterCode: String) {
        if let buffered = pendingReciprocalConfirmations.removeValue(forKey: counterCode) {
            if approvedCounterCodes.contains(counterCode) {
                pairing.revoke(deviceId: buffered.localDeviceId)
                onRevokeDevice?(buffered.localDeviceId)
            } else {
                revokeIfOrphaned(serverId: buffered.serverId, localDeviceId: buffered.localDeviceId)
            }
        }
        if approvedCounterCodes.contains(counterCode), let deviceID = pairing.cancelCode(counterCode) {
            onRevokeDevice?(deviceID)
        }
        approvedCounterCodes.remove(counterCode)
        provisionalOwners.remove(counterCode)
        endedCounterCodes[counterCode] = Date()
    }

    /// Revokes a reciprocal device grant only when no peer row exists for its
    /// identity — the only case where nothing durable is left to reach or
    /// manage it through. A peer row for this identity — pre-existing, just
    /// restored after this attempt's own failure, or otherwise — means the
    /// far side may already depend on this exact credential (e.g. its own
    /// reciprocal leg succeeded even though THIS attempt's outbound leg
    /// separately failed), and the user can always revoke it later via
    /// `forget`, so it is left standing rather than destroyed based only on
    /// this attempt's own outcome.
    private func revokeIfOrphaned(serverId: String, localDeviceId: String) {
        guard !peers.contains(where: { $0.serverId == serverId }) else { return }
        pairing.revoke(deviceId: localDeviceId)
        onRevokeDevice?(localDeviceId)
    }

    /// Records, synchronously, the current forget-generation for `serverId`
    /// at the moment a `/pair` redemption fires — the earliest point this
    /// can be observed, on the same call stack as the redeem itself, before
    /// the `onPeerPaired` → `Task { @MainActor in ... }` hop that schedules
    /// `handleInboundPeer`'s own body introduces an arbitrary delay. A
    /// Forget (or a concurrent sibling exchange for this same identity
    /// completing first) landing in exactly that gap would otherwise go
    /// unnoticed by `handleInboundPeer`'s own in-body snapshot, which only
    /// sees the world as of whenever it happens to actually start running.
    /// Keyed by `localDeviceId`, not `serverId`: see `startGenerationAtRedeem`.
    public func notePeerPairingArrived(serverId: String, localDeviceId: String) {
        startGenerationAtRedeem[localDeviceId] = forgetGeneration(for: serverId)
    }

    /// The server saw another Mac redeem a code here. With a counter-code we
    /// are the responder and pair back; without one we are the initiator and
    /// only learn which local device record represents the peer.
    public func handleInboundPeer(_ request: RemotePeerPairingRequest) async {
        _ = await completeInboundPeer(request, approvalID: nil, localPeer: nil)
    }

    public func noteApprovedPeerPairingArrived(requestID: String, request: RemotePeerPairingRequest, localPeer: ApprovalPeer) {
        notePeerPairingArrived(serverId: request.peerServerId, localDeviceId: request.localDeviceId)
        approvedInbound[requestID] = ApprovedInbound(request: request, localPeer: localPeer,
                                                    previous: nil, previousOwner: nil)
    }

    public func handleInboundApprovedPeer(requestID: String) async -> Bool {
        guard let attempt = approvedInbound[requestID] else { return false }
        let succeeded = await completeInboundPeer(attempt.request, approvalID: requestID, localPeer: attempt.localPeer)
        if !succeeded { cancelApprovedPairing(requestID: requestID) }
        return succeeded
    }

    public func releaseApprovedPairing(requestID: String) {
        approvedInbound.removeValue(forKey: requestID)
    }

    public func cancelApprovedPairing(requestID: String) {
        guard let attempt = approvedInbound.removeValue(forKey: requestID) else { return }
        let request = attempt.request
        startGenerationAtRedeem.removeValue(forKey: request.localDeviceId)
        let predecessor = validPredecessor((attempt.previous, attempt.previousOwner))
        // A superseded attempt can be cancelled before its successor. Remove
        // it from every retained rollback link so no later cancellation revives it.
        for id in approvedInbound.keys where approvedInbound[id]?.previous?.localDeviceId == request.localDeviceId {
            approvedInbound[id]?.previous = predecessor.peer
            approvedInbound[id]?.previousOwner = predecessor.owner
        }
        for code in outboundPredecessors.keys where outboundPredecessors[code]?.peer?.localDeviceId == request.localDeviceId {
            outboundPredecessors[code] = predecessor
        }
        if durableStateByServerId[request.peerServerId]?.localDeviceId == request.localDeviceId {
            durableStateByServerId[request.peerServerId] = predecessor.peer
        }
        if lastUpsertOwnerByServerId[request.peerServerId] == request.counterCode,
           let peer = peers.first(where: { $0.serverId == request.peerServerId }),
           peer.localDeviceId == request.localDeviceId {
            lastUpsertOwnerByServerId[request.peerServerId] = predecessor.owner
            if let previous = predecessor.peer {
                // This attempt owns the confirmed device, so rollback restores the old one too.
                if let index = peers.firstIndex(where: { $0.id == peer.id }) { peers[index].localDeviceId = nil }
                restorePreviousState(previous, peerId: peer.id)
            } else { removeProvisionalPeer(peerId: peer.id) }
        }
        pairing.revoke(deviceId: request.localDeviceId)
        onRevokeDevice?(request.localDeviceId)
        savePeers()
    }

    private func validPredecessor(_ predecessor: PairingPredecessor) -> PairingPredecessor {
        var previous = predecessor.peer
        var owner = predecessor.owner
        // Direct device revocation may precede its coordinator callback. Walk
        // past any such revoked predecessor while its rollback record remains.
        while let deviceID = previous?.localDeviceId,
              !pairing.devices.contains(where: { $0.id == deviceID }) {
            guard let ancestor = approvedInbound.values.first(where: { $0.request.localDeviceId == deviceID })
            else { return (nil, nil) }
            previous = ancestor.previous
            owner = ancestor.previousOwner
        }
        return (previous, owner)
    }

    private func completeInboundPeer(_ request: RemotePeerPairingRequest, approvalID: String?,
                                      localPeer: ApprovalPeer?) async -> Bool {
        if request.inboundOnly {
            return recordInboundOnlyPeer(request, approvalID: approvalID)
        }
        if let counterCode = request.counterCode {
            // `startGenerationAtRedeem`, captured synchronously at
            // redemption time by `notePeerPairingArrived`, is authoritative
            // when present — it predates even the scheduling gap before
            // this function's own body started; capturing it here too is
            // only a fallback for callers (direct test invocations) that
            // skip that earlier hook. Consumed before any early return
            // below, so a refused exchange leaves no entry behind.
            let startGeneration = startGenerationAtRedeem.removeValue(forKey: request.localDeviceId)
                ?? forgetGeneration(for: request.peerServerId)
            // A redeem that claims an identity this Mac already holds a
            // pinned record for, with different key material, is refused
            // before the pair-back is even attempted: nothing this request
            // can go on to prove would make re-keying that record correct,
            // and the device it minted must not survive the refusal.
            if wouldRebindIdentity(serverId: request.peerServerId, publicKey: request.peerPublicKey) {
                pairing.revoke(deviceId: request.localDeviceId)
                onRevokeDevice?(request.localDeviceId)
                return false
            }
            let me = boundedIdentity()
            let advertisement = localPeer.map { RemotePeerAdvertisement(serverId: $0.serverID, name: $0.name, icon: $0.icon,
                origins: $0.origins, counterCode: nil, publicKey: $0.publicKey) } ?? advertisement(counterCode: nil)
            guard case .paired(let token, let repliedServerId, _, let repliedIcon, let repliedPublicKey, let origin, _) = await pairer.pair(
                origins: request.origins, code: counterCode, deviceName: localPeer?.name ?? me.name, advertisement: advertisement,
                proof: redeemProof(code: counterCode, advertisement: advertisement))
            else {
                // The peer already holds a token for this Mac: it was minted
                // before this branch ran. Returning empty-handed would leave it
                // standing access with no peer record to forget it by, so take
                // the inbound grant back and let the exchange start over.
                pairing.revoke(deviceId: request.localDeviceId)
                onRevokeDevice?(request.localDeviceId)
                return false
            }
            // The reply's own identity must confirm what the ORIGINAL /pair
            // request claimed. `request.origins` is attacker-controlled, so
            // a request claiming identity X but pointing this pair-back at
            // an endpoint that answers as Y would otherwise have Y's token
            // persisted under X — misdirecting every future connection to X
            // toward Y instead.
            guard let repliedServerId, !repliedServerId.isEmpty, repliedServerId == request.peerServerId else {
                pairing.revoke(deviceId: request.localDeviceId)
                onRevokeDevice?(request.localDeviceId)
                return false
            }
            // Same reasoning one level deeper: the advertised key is a claim
            // — public keys are public, so anyone can name someone else's —
            // while `repliedPublicKey` is one the pair-back's own challenge
            // PROVED. A request advertising one key whose endpoint then
            // proves another is not reconciled in either direction; it is
            // refused. And the proven key must not re-key an established
            // record either, re-checked here because the pair-back's round
            // trip gave a concurrent exchange time to pin one.
            guard request.peerPublicKey == nil || request.peerPublicKey == repliedPublicKey,
                  !wouldRebindIdentity(serverId: request.peerServerId, publicKey: repliedPublicKey) else {
                pairing.revoke(deviceId: request.localDeviceId)
                onRevokeDevice?(request.localDeviceId)
                return false
            }
            // The generation changed since this exchange started: either
            // the user forgot this peer (this SAME attempt's own, or a
            // concurrent sibling's — e.g. a doubled add, or a retried
            // pair-back, for the same previously-unknown identity) while
            // this Mac was still pairing back. `forget` already revoked
            // every device carrying this identity, `request.localDeviceId`
            // included — revoked again here is a harmless no-op — but
            // `upsert` would otherwise recreate the OUTBOUND side of the
            // relationship from this now-stale reply, undoing the user's
            // revocation just as surely as resurrecting the peer row
            // itself would.
            guard !Task.isCancelled, forgetGeneration(for: request.peerServerId) == startGeneration,
                  approvalID.map({ approvedInbound[$0] != nil }) ?? true else {
                pairing.revoke(deviceId: request.localDeviceId)
                onRevokeDevice?(request.localDeviceId)
                return false
            }
            if let approvalID {
                // Snapshot at publication, after the await: another pairing may
                // have established the durable relationship we are replacing.
                let previous = durableStateByServerId[request.peerServerId]
                let previousOwner = approvedInbound.values.first {
                    $0.request.localDeviceId == previous?.localDeviceId
                }?.request.counterCode
                approvedInbound[approvalID]?.previous = previous
                approvedInbound[approvalID]?.previousOwner = previousOwner
            }
            lastUpsertOwnerByServerId[request.peerServerId] = counterCode
            if approvalID != nil { pairing.commitApprovedPeer(deviceId: request.localDeviceId) }
            // The pair-back proved this key, so the device it pairs with is
            // that peer's, whatever its own redeem carried.
            if let repliedPublicKey { pairing.recordPeerPublicKey(repliedPublicKey, deviceId: request.localDeviceId) }
            upsert(serverId: request.peerServerId, name: request.peerName, icon: request.peerIcon ?? repliedIcon,
                   origins: request.origins,
                   lastOrigin: origin, token: token, publicKey: repliedPublicKey,
                   localDeviceId: request.localDeviceId)
            // This branch's own upsert always carries a real
            // `localDeviceId` — the responder's own reciprocal round trip
            // completing IS the confirmation, with no separate wait step —
            // so it's genuinely durable the moment it lands, not merely
            // provisional the way `addPeer`'s own initial upsert is.
            if let confirmed = peers.first(where: { $0.serverId == request.peerServerId }) {
                durableStateByServerId[request.peerServerId] = confirmed
                narrowEarlierDevices(peerId: confirmed.id)
            }
            resetAgentAccess(serverId: request.peerServerId)
        } else {
            // We are the initiator: this is A's reciprocal call redeeming
            // OUR counter-code. Always buffer it, keyed by that code, rather
            // than writing straight to a record even when a re-pair means
            // one already exists: writing directly raced `addPeer`'s own
            // `upsert`, which resets `localDeviceId` to nil the moment it
            // runs — a confirmation landing first was silently erased the
            // instant `upsert` executed, leaving `addPeer` to wait out the
            // full timeout despite the exchange having actually succeeded.
            // Matching by `serverId` alone also accepted ANY confirmation
            // for this peer, not just the one THIS attempt's own counter-code
            // earned. Buffering unconditionally means `waitForReciprocalRedemption`
            // is the only place that ever writes `localDeviceId`, and it only
            // ever claims the entry keyed to the exact attempt that is waiting.
            // The attempt that minted this code may have already given up —
            // reported failure, or timed out waiting — before this call
            // landed. Nothing is left to claim it into a peer relationship,
            // so it is checked for revocation immediately (see
            // `revokeIfOrphaned`) rather than buffered on the chance
            // something later happens to sweep it out.
            if endedCounterCodes.removeValue(forKey: request.redeemedCode) != nil {
                if approvedCounterCodes.contains(request.redeemedCode) {
                    pairing.revoke(deviceId: request.localDeviceId)
                    onRevokeDevice?(request.localDeviceId)
                } else { revokeIfOrphaned(serverId: request.peerServerId, localDeviceId: request.localDeviceId) }
                return false
            }
            let now = Date()
            // Sweep anything old enough that no attempt could still
            // plausibly claim it, so an entry nobody ever consumes does not
            // accumulate indefinitely. Each swept entry is a device this Mac
            // already authorized on the far side's say-so that no attempt
            // ever turned into a real peer relationship, so it is checked
            // for revocation rather than just dropped.
            for (_, stale) in pendingReciprocalConfirmations where now.timeIntervalSince(stale.receivedAt) > reciprocalConfirmationTimeout {
                revokeIfOrphaned(serverId: stale.serverId, localDeviceId: stale.localDeviceId)
            }
            pendingReciprocalConfirmations = pendingReciprocalConfirmations.filter {
                now.timeIntervalSince($0.value.receivedAt) <= reciprocalConfirmationTimeout
            }
            // Retained for the code's full redeemable lifetime, not just the
            // confirmation wait: `RemotePairingService.codeTTL` outlives
            // `reciprocalConfirmationTimeout`, so the far side can still
            // redeem this counter-code well after this attempt's own wait
            // gave up. Pruning on the shorter window let a redemption in
            // that gap fall through as an ordinary — not ended — arrival.
            endedCounterCodes = endedCounterCodes.filter {
                now.timeIntervalSince($0.value) <= RemotePairingService.codeTTL
            }
            pendingReciprocalConfirmations[request.redeemedCode] = (
                serverId: request.peerServerId, publicKey: request.peerPublicKey,
                localDeviceId: request.localDeviceId, receivedAt: now)
        }
        return true
    }

    /// Whether a peer may pair with this server inbound only: not when a
    /// record for its identity is pinned to a different key. Asked before the
    /// reply, so the peer hears the refusal instead of keeping a dead token.
    public func admitsInboundOnlyPeer(_ advertisement: RemotePeerAdvertisement) -> Bool {
        !wouldRebindIdentity(serverId: advertisement.serverId, publicKey: advertisement.publicKey)
    }

    /// A peer this server answered `inboundOnly`: no pair-back, so no token
    /// for it, and the record is never dialled. It exists so the peer can be
    /// listed and forgotten, which revokes the device it was just granted.
    /// Nothing here proved the peer's key, so none is pinned; a key an
    /// earlier pair-back proved stays, as `upsert` never clears one. An
    /// existing record keeps its token and addresses as they are: nothing
    /// here proved the caller answers at the origins it advertised, and the
    /// app sharing this profile would send that token to them.
    private func recordInboundOnlyPeer(_ request: RemotePeerPairingRequest, approvalID: String?) -> Bool {
        let startGeneration = startGenerationAtRedeem.removeValue(forKey: request.localDeviceId)
            ?? forgetGeneration(for: request.peerServerId)
        guard approvalID == nil, !Task.isCancelled,
              forgetGeneration(for: request.peerServerId) == startGeneration,
              !wouldRebindIdentity(serverId: request.peerServerId, publicKey: request.peerPublicKey) else {
            pairing.revoke(deviceId: request.localDeviceId)
            onRevokeDevice?(request.localDeviceId)
            return false
        }
        let existing = peers.first { $0.serverId == request.peerServerId }
        lastUpsertOwnerByServerId[request.peerServerId] = request.redeemedCode
        upsert(serverId: request.peerServerId, name: request.peerName, icon: request.peerIcon,
               origins: existing?.origins ?? request.origins,
               lastOrigin: existing?.lastOrigin, token: existing?.token ?? "", publicKey: nil,
               localDeviceId: request.localDeviceId)
        let recorded = peers.first { $0.serverId == request.peerServerId }
        durableStateByServerId[request.peerServerId] = recorded
        if let recorded { narrowEarlierDevices(peerId: recorded.id) }
        resetAgentAccess(serverId: request.peerServerId)
        return true
    }

    /// Once a pairing is durable, the device it gave the peer here caps the
    /// ones an earlier pairing left: a host that re-paired for delegation only
    /// keeps no full device. Those devices stay, lowered, because the peer's
    /// own attempt can still roll back to the token it held before. Their
    /// sockets are cut, so the peer reconnects under the scope it has now.
    private func narrowEarlierDevices(peerId: String) {
        guard let deviceId = peers.first(where: { $0.id == peerId })?.localDeviceId else { return }
        for narrowed in pairing.narrowOtherDevices(toScopeOf: deviceId) { onRevokeDevice?(narrowed) }
    }

    public func setSSHDestination(_ destination: String?, peerId: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return }
        peers[index].sshDestination = destination
        durableStateByServerId[peers[index].serverId] = peers[index]
        savePeers()
    }

    /// Sets the icon this Mac shows for `peerId`, or clears it back to the
    /// one the peer advertises, and tells the sidebar and this Mac's clients.
    public func setIconOverride(_ icon: PeerIcon?, peerId: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return }
        peers[index].iconOverride = icon
        durableStateByServerId[peers[index].serverId] = peers[index]
        savePeers()
        onFederationEvent?(.availabilityChanged(serverId: peers[index].serverId))
    }

    /// Stops or resumes dialling `peerId`. A disabled peer keeps its pairing
    /// but gets no link, so its sessions and worktrees leave this Mac.
    public func setDisabled(_ disabled: Bool, peerId: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerId }), peers[index].isDisabled != disabled else { return }
        peers[index].isDisabled = disabled
        durableStateByServerId[peers[index].serverId] = peers[index]
        savePeers()
        let peer = peers[index]
        if disabled {
            connections.removeValue(forKey: peerId)?.disconnect()
            states[peerId] = nil
            roundTrips[peer.serverId] = nil
            notifyDeviceListeners(.connectionChanged, serverId: peer.serverId)
            onFederationEvent?(.availabilityChanged(serverId: peer.serverId))
            onLinkChanged?(peerId)
        } else if isActive && !isProvisional(peer.serverId) {
            connect(peer)
        }
    }

    /// The peers as `alas-host peers list` shows them.
    public var summaries: [HostPeerSummary] {
        peers.map { peer in
            HostPeerSummary(
                id: peer.id, serverId: peer.serverId, name: peer.name, origins: peer.origins,
                agentAccess: agentAccess(of: peer, provenOnly: false),
                tokenScope: peer.isInboundOnly ? nil : peer.tokenScope ?? .full
            )
        }
    }

    /// What `peer`'s agents may do here: as its device here says, or, for a
    /// peer with none, as its record says, which is what a host that paired
    /// inbound-only delegates back under. Nil when there is nothing to
    /// allow: a device gone, or, with `provenOnly`, one that never proved its
    /// key, and a record with no device and no pinned key.
    public func agentAccess(of peer: RemotePeer, provenOnly: Bool = true) -> RemoteDeviceAgentAccess? {
        guard let deviceId = peer.localDeviceId else { return peer.isVerified ? peer.agentAccess ?? .off : nil }
        guard let device = pairing.device(id: deviceId), !provenOnly || PeerDelegationGate.isProven(device) else { return nil }
        return device.agentAccess
    }

    /// Sets the access of the inbound device `peerId` reaches this Mac with,
    /// and of every other device carrying its identity: a re-pair leaves the
    /// earlier ones with live tokens, and the gate reads whichever authenticated.
    /// A peer with no device here keeps it on its record instead, if that is
    /// pinned to a key: a host that paired inbound-only, whose requests come
    /// back over this Mac's link. False when there is neither, or when
    /// allowing anything on a device that never proved its identity, which
    /// the gate would refuse anyway. Turning access off always works.
    public func setAgentAccess(_ access: RemoteDeviceAgentAccess, peerId: String) -> Bool {
        guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return false }
        guard let deviceId = peers[index].localDeviceId else {
            guard peers[index].isVerified else { return false }
            peers[index].agentAccess = access == .off ? nil : access
            durableStateByServerId[peers[index].serverId] = peers[index]
            savePeers()
            return true
        }
        let peer = peers[index]
        guard access == .off || pairing.device(id: deviceId).map(PeerDelegationGate.isProven) == true,
              pairing.setAgentAccess(access, deviceId: deviceId) else { return false }
        for other in deviceIds(of: peer) where other != deviceId {
            pairing.setAgentAccess(access, deviceId: other)
        }
        return true
    }

    /// The devices carrying `peer`'s identity, and the one its record names,
    /// for a record written before a peer's device carried a `peerServerId`.
    private func deviceIds(of peer: RemotePeer) -> [String] {
        var ids = pairing.devices
            .filter { $0.kind == .alasInstance && $0.peerServerId == peer.serverId }
            .map(\.id)
        if let hint = peer.localDeviceId, !ids.contains(hint) { ids.append(hint) }
        return ids
    }

    public func forget(peerId: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return }
        let peer = peers.remove(at: index)
        connections[peerId]?.disconnect()
        connections[peerId] = nil
        notifyDeviceListeners(.connectionChanged, serverId: peer.serverId)
        states[peerId] = nil
        durableStateByServerId[peer.serverId] = nil
        // Bumped so any addPeer/handleInboundPeer exchange for this same
        // identity that is still in flight — including one that never
        // itself observed a peer existing, a concurrent sibling of
        // whichever attempt just created the row being forgotten here —
        // can tell its own result is now stale and must not upsert it back.
        forgetGenerationByServerId[peer.serverId, default: 0] += 1
        // Real wall-clock time — never `now()`, which tests freeze — so
        // `addPeer`'s own comparison against when it started is meaningful.
        lastForgottenAt[peer.serverId] = Date()
        // Revoke by the peer's identity rather than by the stored
        // `localDeviceId`. That id is a snapshot taken before an HTTP round
        // trip, and a peer redeem adds a device row without removing earlier
        // ones for the same `peerServerId` — so a peer that re-paired in the
        // meantime is represented by several devices, at most one of which
        // the record remembers, and revoking the remembered id alone would
        // leave live tokens behind. Sweeping the identity is also what makes
        // that additive redeem safe.
        for deviceId in deviceIds(of: peer) {
            pairing.revoke(deviceId: deviceId)
            onRevokeDevice?(deviceId)
        }
        savePeers()
        onPeerRevoked?(peer.serverId, peer.name, true)
        onFederationEvent?(.availabilityChanged(serverId: peer.serverId))
        onLinkChanged?(peer.id)
    }

    /// Waits for A's reciprocal call to redeem THIS attempt's own
    /// `counterCode`, regardless of whether it lands before or after this
    /// record was created: `handleInboundPeer` always buffers a no-counter-code
    /// confirmation keyed by the code it redeemed, and this is the only place
    /// that ever claims one and applies it to the peer record — so a
    /// confirmation can only ever satisfy the ONE attempt whose own
    /// counter-code it actually redeemed, never a different or earlier one
    /// for the same peer. Real wall-clock deadline — checked before sleeping,
    /// so a confirmation that already landed resolves with no real wait —
    /// and runs regardless of `isActive`: this depends only on the SERVER
    /// receiving A's reciprocal call, which has nothing to do with whether
    /// this manager's own outbound links are currently being dialed.
    ///
    /// `ownFields` is THIS attempt's own row, snapshotted immediately after
    /// its own `upsert` — reasserted here on success rather than only
    /// writing `localDeviceId` onto whatever the row currently holds, and
    /// ownership is reclaimed in the same step. A concurrent SIBLING
    /// attempt for the same identity can have upserted its own, different
    /// fields onto this same row in the meantime; without reasserting,
    /// this confirmation — proof THIS attempt's own exchange succeeded —
    /// would land on top of a sibling's fields instead of its own, and
    /// without reclaiming ownership, that sibling's own later timeout
    /// would still see itself as the row's owner and could roll back a
    /// confirmation that has nothing to do with it.
    private func waitForReciprocalRedemption(peerId: String, counterCode: String, ownFields: RemotePeer) async -> Bool {
        let deadline = Date().addingTimeInterval(reciprocalConfirmationTimeout)
        while true {
            // `Task.sleep` throws immediately on a cancelled task rather
            // than actually sleeping, and `try?` below discards that
            // signal — without this check, a cancelled attempt would
            // busy-spin this MainActor-isolated loop with no real delay
            // between iterations until the real-time deadline elapses,
            // freezing the UI for up to `reciprocalConfirmationTimeout`.
            if Task.isCancelled { return false }
            if let buffered = pendingReciprocalConfirmations.removeValue(forKey: counterCode) {
                guard let index = peers.firstIndex(where: { $0.id == peerId }) else {
                    // The peer was forgotten (e.g. the user clicked Forget)
                    // while this attempt was still waiting. There is no
                    // record left to apply this confirmation to, so treat it
                    // as a cancelled attempt rather than reporting success
                    // with nothing to show for it.
                    revokeIfOrphaned(serverId: buffered.serverId, localDeviceId: buffered.localDeviceId)
                    return false
                }
                // The confirmation must claim the SAME identity the
                // original reply established this record under. A peer
                // that claimed X in its reply but Y in the reciprocal
                // callback redeeming OUR counter-code has not proven it IS
                // X — it has only proven it somehow obtained our
                // counter-code. Accepting it would authorize a device
                // recorded under an identity `forget` never checks (it
                // sweeps by the record's STORED serverId), letting that
                // device survive indefinitely even after the user forgets
                // this peer.
                guard buffered.serverId == peers[index].serverId else {
                    pairing.revoke(deviceId: buffered.localDeviceId)
                    onRevokeDevice?(buffered.localDeviceId)
                    return false
                }
                // And it must name the same key the record is pinned to.
                // The callback's key is only a claim, so this proves
                // nothing on its own — the record's own key was proved by
                // this attempt's `/pair` exchange. What it catches is a
                // callback that agrees on the identity while naming
                // different key material, which cannot be the same Mac the
                // record was just pinned to.
                if let pinned = peers[index].publicKey, !pinned.isEmpty,
                   let claimed = buffered.publicKey, claimed != pinned {
                    pairing.revoke(deviceId: buffered.localDeviceId)
                    onRevokeDevice?(buffered.localDeviceId)
                    return false
                }
                var confirmed = ownFields
                confirmed.localDeviceId = buffered.localDeviceId
                // This attempt's own `/pair` proved the record's key, and the
                // callback redeemed the code minted for that attempt alone.
                if let pinned = confirmed.publicKey, !pinned.isEmpty {
                    pairing.recordPeerPublicKey(pinned, deviceId: buffered.localDeviceId)
                }
                peers[index] = confirmed
                lastUpsertOwnerByServerId[confirmed.serverId] = counterCode
                if approvedCounterCodes.contains(counterCode) {
                    pairing.commitApprovedPeer(deviceId: buffered.localDeviceId)
                    provisionalOwners.remove(counterCode)
                    approvedCounterCodes.remove(counterCode)
                }
                durableStateByServerId[confirmed.serverId] = confirmed
                savePeers()
                if isActive { connect(confirmed) }
                return true
            }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Reverts a failed re-pair back to the record as it stood before this
    /// attempt started, and reconnects using the RESTORED token — the new
    /// one this attempt minted is dead the moment A's failed reciprocal
    /// callback revoked it, so continuing to use it would just blip the
    /// link offline for no reason. Does not touch the peer's inbound device
    /// grants: the OLD one this restores may still be exactly what A is
    /// using to reach us, and revoking it would sever a relationship that
    /// this attempt never actually broke.
    ///
    /// The call site that reaches this always upserted with
    /// `localDeviceId: nil`, so if the CURRENT value is non-nil, a
    /// concurrent SIBLING attempt for this same identity must have set it
    /// directly (bypassing `upsert` entirely) the moment its own
    /// reciprocal confirmation arrived — independent of whether THIS
    /// attempt's own outbound leg succeeded. That value is preserved
    /// rather than reverted to `previous`'s own, older one, so a sibling's
    /// legitimate, more recent confirmation is never discarded.
    private func restorePreviousState(_ previous: RemotePeer, peerId: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return }
        var restored = previous
        if let confirmedSinceUpsert = peers[index].localDeviceId {
            restored.localDeviceId = confirmedSinceUpsert
        }
        peers[index] = restored
        durableStateByServerId[restored.serverId] = restored
        savePeers()
        if isActive { connect(restored) }
    }

    /// Undoes THIS attempt's own provisional `upsert` when no earlier
    /// relationship for this identity existed to restore instead. Unlike
    /// `forget`, this never bumps the shared forget generation, records no
    /// `lastForgottenAt`, and revokes no device beyond what `endAttempt`'s
    /// own orphan check already handles for THIS attempt's counter-code —
    /// those broader effects are user-Forget semantics that a purely local
    /// timeout has no standing to trigger.
    private func removeProvisionalPeer(peerId: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return }
        let peer = peers.remove(at: index)
        // `disconnect()` below fires `.stateChanged(.idle)` synchronously,
        // but by then `peer` is already gone from `peers` — the `.stateChanged`
        // handler's own lookup fails and skips its `onFederationEvent` call.
        // Same reasoning as `forget`'s own explicit call: fire it here,
        // unconditionally, from the value already captured above, so a
        // peer that reached federation (its verified link went `.online`
        // before this rollback ran) doesn't linger in
        // `FederatedSessionsProvider.activePeers` forever — with its cached
        // rows still exposed and its namespaced requests silently dropped
        // by `sendToPeer` once the peer is gone.
        connections[peerId]?.disconnect()
        connections[peerId] = nil
        states[peerId] = nil
        durableStateByServerId[peer.serverId] = nil
        savePeers()
        onFederationEvent?(.availabilityChanged(serverId: peer.serverId))
    }

    // MARK: - Links

    /// A known capability remains visible while the link reconnects. Traffic
    /// itself still requires the current authenticated HTTPS socket.
    public func supportsPeerDevices(serverId: String) -> Bool {
        capabilities[serverId]?.contains(PeerDeviceCapability.v1) == true
            && peers.contains { $0.serverId == serverId && Self.mayUsePeerDevices($0) }
            && !isProvisional(serverId)
    }

    public func verifiedDeviceOrigin(serverId: String) -> URL? {
        guard supportsPeerDevices(serverId: serverId), let peer = peers.first(where: { $0.serverId == serverId }),
              let connection = connections[peer.id] as? RemotePeerConnection else { return nil }
        return connection.verifiedHTTPSOrigin
    }

    public func sendPeerDevice(_ request: PeerDeviceRequest, serverId: String) {
        guard verifiedDeviceOrigin(serverId: serverId) != nil,
              let peer = peers.first(where: { $0.serverId == serverId }) else { return }
        connections[peer.id]?.send(.device(request))
    }

    public func observePeerDevices(serverId: String, receive: @escaping @MainActor (DeviceUpdate) -> Void) -> UUID {
        let observer = UUID()
        deviceListeners[serverId, default: [:]][observer] = receive
        return observer
    }

    public func removePeerDeviceObserver(_ observer: UUID, serverId: String) {
        deviceListeners[serverId]?[observer] = nil
        if deviceListeners[serverId]?.isEmpty == true { deviceListeners[serverId] = nil }
    }

    private func notifyDeviceListeners(_ update: DeviceUpdate, serverId: String) {
        guard let listeners = deviceListeners[serverId] else { return }
        for listener in listeners.values { listener(update) }
    }

    private static func mayUsePeerDevices(_ peer: RemotePeer) -> Bool {
        peer.isVerified && !peer.isInboundOnly && (peer.tokenScope ?? .full) == .full
    }

    public func connectAll() {
        isActive = true
        for peer in peers where connections[peer.id] == nil {
            connect(peer)
        }
    }

    public func disconnectAll() {
        isActive = false
        for connection in connections.values { connection.disconnect() }
        connections = [:]
        states = [:]
        roundTrips = [:]
        for peer in peers {
            onFederationEvent?(.availabilityChanged(serverId: peer.serverId))
            onLinkChanged?(peer.id)
        }
    }

    private func connect(_ peer: RemotePeer) {
        connections[peer.id]?.disconnect()
        connections[peer.id] = nil
        // Every path to a link comes through here, and this record has no
        // token to present, or the user turned it off.
        guard !peer.isInboundOnly, !peer.isDisabled else { return }
        let id = peer.id
        let connection = makeConnection(peer) { [weak self] event in self?.handle(event, peerId: id) }
        connections[id] = connection
        var acknowledged: [String] = []
        if onPeerHostRequest != nil, Self.mayServePeerHost(peer) {
            acknowledged.append(HostProtocolCapability.delegationReverseV1)
        }
        if Self.mayUsePeerDevices(peer) { acknowledged.append(PeerDeviceCapability.v1) }
        if !acknowledged.isEmpty { connection.acknowledge(acknowledged) }
        connection.connect()
    }

    private func handle(_ event: RemotePeerConnection.Event, peerId: String) {
        switch event {
        case .stateChanged(let state):
            let wasUnauthorized = states[peerId] == .unauthorized
            states[peerId] = state
            if let peer = peers.first(where: { $0.id == peerId }) {
                if state != .online { roundTrips[peer.serverId] = nil }
                // A token still being tried out says nothing about the pairing:
                // a failed re-pair revokes it and restores the confirmed one.
                if state == .unauthorized, !wasUnauthorized,
                   peer.token == durableStateByServerId[peer.serverId]?.token {
                    onPeerRevoked?(peer.serverId, peer.name, false)
                }
                onFederationEvent?(.availabilityChanged(serverId: peer.serverId))
                onLinkChanged?(peerId)
                notifyDeviceListeners(.connectionChanged, serverId: peer.serverId)
            }
        case .hello(_, let name, let icon, let protocolVersion, _, let advertised, let hostVersion, _):
            guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return }
            guard !isProvisional(peers[index].serverId) else { return }
            capabilities[peers[index].serverId] = Set(advertised)
            hostVersions[peers[index].serverId] = hostVersion
            // The identity is deliberately NOT adopted from the frame. It is
            // the key everything else hangs off — the link's expected id, the
            // `/health` check, and the device records `forget` revokes — so
            // letting the far side rewrite it would mean whoever answers the
            // origin decides who this record is. The connection this manager
            // builds is handed the record's `serverId` and refuses a socket
            // reporting a different one, so in practice the frame's id
            // already matches; ignoring it here is the backstop. Name, icon
            // and protocol version are cosmetic and safe to take from the peer.
            peers[index].protocolVersion = protocolVersion
            adoptHelloIdentity(name: name, icon: icon, peerId: peerId, force: true)
        case .originChanged(let origin):
            guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return }
            guard !isProvisional(peers[index].serverId) else { return }
            peers[index].lastOrigin = origin
            // Same reasoning as `.hello` above: a stale durable snapshot
            // restored after a later failed re-pair could prefer a dead
            // origin again over the one this connection just proved works.
            durableStateByServerId[peers[index].serverId] = peers[index]
            savePeers()
        case .roundTrip(let duration):
            guard let peer = peers.first(where: { $0.id == peerId }) else { return }
            roundTrips[peer.serverId] = duration
        case .message(let message):
            // Nothing may be consumed for a peer whose record is not bound
            // to verified key material: an unverified record is only as
            // strong as the address it was paired over, and session
            // aggregation means transcripts, prompts, diffs and permission
            // decisions. `carriesSessions(peerId:)` is that gate — a
            // verified record's link has already proved possession on this
            // very socket.
            guard carriesSessions(peerId: peerId),
                  let peer = peers.first(where: { $0.id == peerId }) else { return }
            if case .device(let event) = message {
                if verifiedDeviceOrigin(serverId: peer.serverId) != nil {
                    notifyDeviceListeners(.message(event), serverId: peer.serverId)
                }
                return
            }
            if case .hello(_, _, let name, let icon, _, _, let advertised, _) = message {
                // A peer re-sends hello when its name or icon changes, so
                // adopt them here too, as the first frame's `.hello` does,
                // and tell the sidebar and this Mac's own clients.
                if adoptHelloIdentity(name: name, icon: icon, peerId: peerId) {
                    onFederationEvent?(.availabilityChanged(serverId: peer.serverId))
                }
                // Policy can change while this authenticated control socket is up.
                let capability = PeerDeviceCapability.v1
                let hadDevices = capabilities[peer.serverId]?.contains(capability) == true
                if advertised.contains(capability) != hadDevices {
                    if hadDevices {
                        capabilities[peer.serverId]?.remove(capability)
                    } else {
                        capabilities[peer.serverId, default: []].insert(capability)
                    }
                    notifyDeviceListeners(.connectionChanged, serverId: peer.serverId)
                }
            }
            if case .console(let event) = message {
                onConsoleEvent?(peer.serverId, event)
                return
            }
            if case .portForward(let event) = message {
                onPortForwardEvent?(peer.serverId, event)
                return
            }
            if case .host(let message) = message {
                onHostMessage?(peer.serverId, message)
                return
            }
            if case .peerHost(let request) = message {
                onPeerHostRequest?(peerId, request)
                return
            }
            onFederationEvent?(.message(serverId: peer.serverId, message))
        }
    }

    /// Whether real session data may cross this peer's link.
    ///
    /// False for a record paired before identity verification shipped: such
    /// a record has nothing pinned, so nobody proved anything to open its
    /// link. The user's way out is to forget the peer and pair again, which
    /// pins the key and flips this to true.
    public func carriesSessions(peerId: String) -> Bool {
        guard let peer = peers.first(where: { $0.id == peerId }) else { return false }
        return !isProvisional(peer.serverId) && peer.isVerified && states[peerId] == .online
    }

    /// Peers that paired here inbound-only and proved their key doing so, with
    /// the device each reaches this Mac with. This Mac can reach them only
    /// over that device's own link.
    public var provenInboundOnlyPeers: [(peer: RemotePeer, deviceId: String)] {
        peers.compactMap { peer in
            guard peer.isInboundOnly, let deviceId = peer.localDeviceId, let device = pairing.device(id: deviceId),
                  PeerDelegationGate.isProven(device), device.peerServerId == peer.serverId else { return nil }
            return (peer, deviceId)
        }
    }

    /// A record whose peer may send requests back over this Mac's link: one
    /// pinned to a key, which each socket proves, with no device here,
    /// which is what a host that paired inbound-only leaves.
    private static func mayServePeerHost(_ peer: RemotePeer) -> Bool {
        peer.isVerified && peer.localDeviceId == nil
    }

    /// The record of a peer whose requests sent back over its link are
    /// served now: one `mayServePeerHost` allows, online and proven on this
    /// very socket.
    public func servesPeerHost(peerId: String) -> RemotePeer? {
        guard carriesSessions(peerId: peerId), let peer = peers.first(where: { $0.id == peerId }),
              Self.mayServePeerHost(peer) else { return nil }
        return peer
    }

    /// Takes the name and icon a confirmed link's hello reports. An older
    /// build sends no icon; that must not erase the one we know. Saves only
    /// when something changed, unless `force`, as the first hello of a link
    /// does after updating other fields. True when the name or icon changed.
    ///
    /// Also refreshes `durableStateByServerId`: a peer only gets hellos once
    /// it's an active, confirmed link, so this row IS the current durable
    /// truth. Without this, a LATER re-pair attempt that fails would roll
    /// back to whatever name this snapshot last had.
    @discardableResult
    private func adoptHelloIdentity(name: String, icon: PeerIcon?, peerId: String, force: Bool = false) -> Bool {
        guard let index = peers.firstIndex(where: { $0.id == peerId }) else { return false }
        let before = peers[index]
        peers[index].name = name
        if let icon { peers[index].icon = icon }
        let changed = peers[index] != before
        guard force || changed else { return false }
        durableStateByServerId[peers[index].serverId] = peers[index]
        savePeers()
        return changed
    }

    private func upsert(serverId: String, name: String, icon: PeerIcon?, origins: [String], lastOrigin: String?,
                        token: String, publicKey: String?, localDeviceId: String?,
                        tokenScope: RemoteDeviceScope? = nil) {
        // `localDeviceId` is resolved to exactly what the caller passed —
        // including `nil` from `addPeer`'s own call site, which must
        // actually CLEAR a re-paired record's old value: preserving it would
        // let a stale confirmation from a PREVIOUS attempt satisfy this
        // one's wait trivially, before this attempt's own reciprocal
        // exchange has had any chance to run. (A confirmation buffered
        // before this record existed is claimed separately, by
        // `waitForReciprocalRedemption`, keyed to the specific attempt that
        // earned it — not applied here.)
        let peer: RemotePeer
        if let index = peers.firstIndex(where: { $0.serverId == serverId }) {
            // The fresh advertisement goes first — it is already bounded to
            // `RemotePairingLink.maxOrigins` upstream and always includes
            // `lastOrigin`, the address this very exchange just confirmed
            // works — and only the remaining capacity is backfilled with
            // addresses from the PREVIOUS record, oldest fallbacks trimmed
            // first. Without an overall cap, repeated re-pairs across
            // network changes could accumulate an unbounded list even
            // though each individual advertisement is capped, and
            // `RemotePeerConnection` dials every one of them sequentially,
            // each with its own timeout, before ever reaching a current
            // address if the preferred one stops answering.
            var merged = origins
            for origin in peers[index].origins where !merged.contains(origin) && merged.count < RemotePairingLink.maxOrigins {
                merged.append(origin)
            }
            peers[index].name = name
            if let icon { peers[index].icon = icon }
            peers[index].origins = merged
            peers[index].lastOrigin = lastOrigin
            peers[index].token = token
            // Callers reach here only past `wouldRebindIdentity`, so this
            // either re-asserts the same key or upgrades a record that had
            // none — a pre-verification record the user just re-paired.
            // Never cleared by a peer that stopped advertising a key: an
            // established binding must not be droppable by the far side.
            if let publicKey, !publicKey.isEmpty { peers[index].publicKey = publicKey }
            peers[index].localDeviceId = localDeviceId
            peers[index].tokenScope = tokenScope
            // A pairing is a new consent, as a new device's is.
            peers[index].agentAccess = nil
            peers[index].isDisabled = false
            peer = peers[index]
        } else {
            peer = RemotePeer(id: UUID().uuidString, serverId: serverId, name: name, icon: icon, origins: origins,
                              lastOrigin: lastOrigin, token: token, publicKey: publicKey,
                              protocolVersion: nil,
                              localDeviceId: localDeviceId, addedAt: now(), tokenScope: tokenScope)
            peers.append(peer)
        }
        savePeers()
        if isActive && !isProvisional(peer.serverId) { connect(peer) }
    }
}

extension RemotePeerManager: FederatedPeerLinks {
    public var sessionCarryingPeers: [FederatedPeerInfo] {
        peers.filter { carriesSessions(peerId: $0.id) }
            .map { FederatedPeerInfo(serverId: $0.serverId, name: $0.name) }
    }

    public func peerSupports(_ capability: String, serverId: String) -> Bool {
        capabilities[serverId]?.contains(capability) == true
    }

    public func sendToPeer(_ message: RemoteClientMessage, serverId: String) {
        guard let peer = peers.first(where: { $0.serverId == serverId }),
              carriesSessions(peerId: peer.id) else { return }
        connections[peer.id]?.send(message)
    }

    /// What `hello` says about this Mac's peers. Every record with a token is
    /// listed, in store order, so a client can show a peer that exists but is
    /// not reachable; only `"online"` means its sessions come through here.
    /// An inbound-only record is left out: this Mac can never reach that peer.
    public var helloPeers: [RemoteHelloPeer] {
        peers.filter { !$0.isInboundOnly }.map { peer in
            RemoteHelloPeer(serverId: peer.serverId, name: peer.name, state: helloState(for: peer), icon: peer.displayIcon)
        }
    }

    private func helloState(for peer: RemotePeer) -> String {
        switch states[peer.id] ?? .idle {
        case .online: return peer.isVerified ? "online" : "unverified"
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .offline: return "offline"
        case .unauthorized: return "unauthorized"
        case .incompatible: return "incompatible"
        case .identityMismatch: return "identityMismatch"
        case .identityUnproven: return "identityUnproven"
        }
    }
}
