import Foundation
import AVFoundation
import os
internal import LiveKit

/// Agent phone errors; the customer-calling `VoiceError` is unchanged.
public enum AgentPhoneError: Error {
    /// The call or presence credentials expired.
    case expired
    /// Keypad input other than 0-9, * and #.
    case invalidDigits
    /// The caller is parked during a warm transfer.
    case onHold
    /// A warm transfer is already in progress.
    case transferInProgress
    /// No warm transfer is in progress.
    case noTransfer
    /// The server stopped accepting this app's presence (expired, revoked, switched off, or the agent left the organization); the agent is offline.
    case presenceEnded
}

/// connecting: joining, or waiting for the call to start. ringing: the dialed number is ringing.
public enum AgentPhoneState: String, Sendable {
    case idle, connecting, ringing, connected, reconnecting, ended
}
/// Audio activity on a live call, each 0...1.
public struct VoiceLevels: Sendable, Equatable {
    /// This agent's microphone.
    public let local: Double
    /// The loudest other participant.
    public let remote: Double
}
/// A teammate who is online and can take a transfer.
public struct AgentPhoneTransferTarget: Sendable, Equatable {
    public let userId: Int
    public let name: String?
}
/// A pending ring started with `addTeammate` or `addPhoneNumber`.
public struct AgentPhoneInvite: Sendable, Equatable {
    public let inviteId: String
    public let ringExpiresAt: Date
}
/// Keeps an agent ringable in this app. Your server gets them from
/// `POST /phone/agent-calls/presence` and passes them to the app unchanged.
public struct AgentPresenceCredentials: Codable, Sendable {
    public let presenceId: String
    public let presenceToken: String
    public let expiresAt: String
    public init(presenceId: String, presenceToken: String, expiresAt: String) {
        self.presenceId = presenceId; self.presenceToken = presenceToken; self.expiresAt = expiresAt
    }
}
/// Who is on the call, and who is still being rung.
public struct AgentPhoneParticipants: Sendable, Decodable {
    public struct Participant: Sendable, Decodable {
        /// Pass to `removeParticipant`.
        public let identity: String
        public let role: String
        /// Teammate name or phone number.
        public let label: String
        public let userId: Int?
        public let isHost: Bool
        public let isMuted: Bool
        enum CodingKeys: String, CodingKey {
            case identity, role, label, userId = "user_id", isHost = "is_host", isMuted = "is_muted"
        }
    }
    public struct PendingInvite: Sendable, Decodable {
        /// Pass to `cancelInvite`.
        public let inviteId: String
        public let kind: String
        public let label: String
        public let userId: Int?
        enum CodingKeys: String, CodingKey {
            case inviteId = "invite_id", kind, label, userId = "user_id"
        }
    }
    public let participants: [Participant]
    public let pendingInvites: [PendingInvite]
    enum CodingKeys: String, CodingKey { case participants, pendingInvites = "pending_invites" }
}

/// One media connection (the call, or the private warm-transfer room).
@MainActor
protocol AgentPhoneLeg: AnyObject {
    func connect(url: String, token: String) async throws
    /// Publishes the microphone on first enable; later calls mute and unmute it.
    func setMicrophone(enabled: Bool) async throws
    func setRemoteAudioMuted(_ muted: Bool)
    func publishDtmf(code: UInt32, digit: String) async throws
    func disconnect() async
    func levels() -> VoiceLevels
}
@MainActor
protocol AgentPhoneMedia {
    func requestMicrophoneAccess() async -> Bool
    func makeLeg(onReconnecting: @escaping @MainActor () -> Void,
                 onDisconnected: @escaping @MainActor () -> Void) -> AgentPhoneLeg
}

/// A teammate's phone inside your own app: places and answers calls on your
/// OpenCX numbers. Your server creates (`POST /phone/agent-calls`) or accepts
/// (`POST /phone/agent-calls/accept`) a call for one agent with an API key and
/// passes the returned credentials to that agent's app, unchanged.
///
/// All callbacks run on the main actor. Keep the instance alive for the duration of the call.
@MainActor
public final class OpenCXAgentPhone {
    public private(set) var state: AgentPhoneState = .idle {
        didSet { if state != oldValue { onStateChanged?(state) } }
    }
    public var onStateChanged: ((AgentPhoneState) -> Void)?
    /// Receives `VoiceError` or `AgentPhoneError`.
    public var onError: ((Error) -> Void)?
    /// Called about every 80 ms while a call is live.
    public var onLevels: ((VoiceLevels) -> Void)?
    public var sessionId: String? { active?.credentials.sessionId }
    /// Whether this app is keeping the agent ringable.
    public var online: Bool { presence != nil }

    private let baseURL: String
    private let session: URLSession
    private let media: AgentPhoneMedia
    private let presenceRefreshNanoseconds: UInt64
    private var active: AgentCall?
    private var presence: Presence?
    private static let logger = Logger(subsystem: "cx.open.voice", category: "OpenCXAgentPhone")

    private final class Presence {
        let credentials: AgentPresenceCredentials
        var refresh: Task<Void, Never>?
        init(credentials: AgentPresenceCredentials) { self.credentials = credentials }
    }

    private final class Consult {
        let leg: AgentPhoneLeg
        let transferId: String
        init(leg: AgentPhoneLeg, transferId: String) { self.leg = leg; self.transferId = transferId }
    }
    private final class AgentCall {
        let credentials: VoiceCredentials
        var call: AgentPhoneLeg?
        /// The private room where the agent talks to a warm-transfer target.
        var consult: Consult?
        var stopped = false
        /// The agent's mute choice; applies to whichever room they are talking in.
        var muted = false
        var polling: Task<Void, Never>?
        var levels: Task<Void, Never>?
        init(credentials: VoiceCredentials) { self.credentials = credentials }
    }
    private enum ServerState: String, Decodable { case waiting, ringing, connected, ended }
    private struct CallStatus: Decodable { let state: ServerState }
    private struct TransferStarted: Decodable { let transferId: String }
    private struct TransferTargets: Decodable {
        struct Agent: Decodable { let user_id: Int; let name: String? }
        let agents: [Agent]
    }
    private struct Invite: Decodable { let inviteId: String; let ringExpiresAt: Double }
    private struct ConnectRefusal: Decodable { let error: String }
    /// How a hang-up treats the caller: `end` hangs up; `ifNotAnswered` cancels
    /// only an outbound reservation that was never dialed.
    private enum HangUp { case end, ifNotAnswered }
    /// The server keeps an accepted call joinable for two minutes; stay inside that.
    private static let connectRetryWindow: TimeInterval = 110
    private static let connectRetryNanoseconds: UInt64 = 1_000_000_000
    private static let keypadKeys = Set("0123456789*#")
    private static let pathSegmentAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    public convenience init(apiURL: String = "https://api.open.cx", session: URLSession = .shared) throws {
        try self.init(apiURL: apiURL, session: session, media: LiveKitAgentMedia())
    }
    /// Presence lapses a minute after the last refresh; the default refreshes well inside that.
    init(apiURL: String, session: URLSession, media: AgentPhoneMedia,
         presenceRefreshNanoseconds: UInt64 = 20_000_000_000) throws {
        var base = try voiceAPIURL(apiURL).absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        self.baseURL = base; self.session = session; self.media = media
        self.presenceRefreshNanoseconds = presenceRefreshNanoseconds
    }

    /// Makes the agent ringable while this app is open, with presence
    /// credentials from your server (`POST /phone/agent-calls/presence`).
    /// Calls that ring the agent reach your server as `phone_call.ringing`.
    /// If the server later stops accepting the credentials, the agent goes
    /// offline and `onError` receives `.presenceEnded`.
    public func goOnline(_ credentials: AgentPresenceCredentials) async throws {
        guard UUID(uuidString: credentials.presenceId) != nil, !credentials.presenceToken.isEmpty else {
            throw VoiceError.invalidCredentials
        }
        guard try Self.expiry(credentials.expiresAt) > Date() else { throw AgentPhoneError.expired }
        await goOffline()
        do { try await presenceRequest(credentials, "PUT") } catch { throw normalizeError(error) }
        let presence = Presence(credentials: credentials)
        let interval = presenceRefreshNanoseconds
        presence.refresh = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
                guard let self else { return }
                await self.refreshPresence(presence)
            }
        }
        self.presence = presence
    }
    /// Stops ringing this agent in this app; their open inbox tabs keep ringing.
    public func goOffline() async {
        guard let presence else { return }
        self.presence = nil
        presence.refresh?.cancel()
        // Run outside a canceled task: going offline is reached from the refresh task itself.
        await Task { @MainActor in
            do { try await presenceRequest(presence.credentials, "DELETE") } catch {
                // Presence lapses on its own a minute after the last refresh.
                Self.logger.error("Going offline failed: \(String(describing: error), privacy: .public)")
            }
        }.value
    }

    /// Joins the call with the agent's microphone. An outbound call starts
    /// ringing only now; an accepted call connects to the caller, retrying
    /// while the caller is not in the call yet. If joining fails, an answered
    /// caller stays on the line.
    public func connect(_ credentials: VoiceCredentials) async throws {
        guard active == nil else { throw VoiceError.alreadyStarted }
        try Self.validate(credentials)
        let call = AgentCall(credentials: credentials)
        active = call; state = .connecting
        do {
            guard await media.requestMicrophoneAccess() else { throw VoiceError.microphoneDenied }
            guard !call.stopped else { return }
            let leg = media.makeLeg(
                onReconnecting: { [weak self, weak call] in
                    guard let self, let call, !call.stopped else { return }
                    self.state = .reconnecting
                },
                onDisconnected: { [weak self, weak call] in
                    guard let self, let call, !call.stopped else { return }
                    Task { do { try await self.stop(call) } catch { self.onError?(self.normalizeError(error)) } }
                })
            call.call = leg
            try await join(call, leg: leg, room: "call")
            guard !call.stopped else { return }
            call.levels = Task { [weak self] in await self?.emitLevels(call) }
            try await startCall(call)
            guard !call.stopped else { return }
            call.polling = Task { [weak self] in await self?.poll(call) }
        } catch {
            // An answered caller stays on the line: the server cancels only an outbound
            // reservation that was never dialed, and ends an abandoned answer on its own.
            do { try await stop(call, hangUp: .ifNotAnswered) } catch { onError?(normalizeError(error)) }
            onError?(normalizeError(error))
            throw normalizeError(error)
        }
    }

    /// Mutes the agent in the room they are talking in: the caller's, or the private transfer room.
    public func setMuted(_ muted: Bool) async throws {
        let call = try requireActive()
        guard let leg = call.consult?.leg ?? call.call else { throw VoiceError.notStarted }
        do {
            try await leg.setMicrophone(enabled: !muted)
            call.muted = muted
        } catch { throw normalizeError(error) }
    }
    public func setSpeakerEnabled(_ enabled: Bool) throws {
        #if os(iOS)
        do { try AVAudioSession.sharedInstance().overrideOutputAudioPort(enabled ? .speaker : .none) } catch { throw normalizeError(error) }
        #endif
    }

    /// Sends keypad tones to the other side (an IVR, an extension) and records them on the session.
    public func sendDigits(_ digits: String) async throws {
        let call = try requireActive()
        guard !digits.isEmpty, digits.allSatisfy({ Self.keypadKeys.contains($0) }) else { throw AgentPhoneError.invalidDigits }
        guard call.consult == nil else { throw AgentPhoneError.onHold }
        do {
            for key in digits.map(String.init) {
                try await call.call?.publishDtmf(code: Self.dtmfCode(key), digit: key)
                _ = try await control(call, "POST", "/keypad", body: Self.json(["key": key]))
            }
        } catch { throw normalizeError(error) }
    }

    /// Hands the caller to a phone number; this agent leaves the call.
    public func transferToNumber(toPhoneNumber: String, fromPhoneNumber: String) async throws {
        let call = try requireActive()
        do {
            _ = try await control(call, "POST", "/transfer/phone",
                                  body: Self.json(["toPhoneNumber": toPhoneNumber, "fromPhoneNumber": fromPhoneNumber]))
            try await stop(call)
        } catch { throw normalizeError(error) }
    }
    /// Teammates who are online and can take a transfer.
    public func listTransferTargets() async throws -> [AgentPhoneTransferTarget] {
        let call = try requireActive()
        do {
            let targets = try JSONDecoder().decode(TransferTargets.self, from: await control(call, "GET", "/transfer/agents"))
            return targets.agents.map { AgentPhoneTransferTarget(userId: $0.user_id, name: $0.name) }
        } catch { throw normalizeError(error) }
    }
    /// Warm transfer: rings the teammate and moves this agent into a private
    /// room to brief them. The caller waits, without hearing either of you,
    /// until you complete or cancel the transfer. Returns the transfer id.
    @discardableResult
    public func startTransfer(toUserId: Int, notes: String? = nil) async throws -> String {
        let call = try requireActive()
        guard call.consult == nil else { throw AgentPhoneError.transferInProgress }
        struct Body: Encodable { let toUserId: Int; let notes: String? }
        do {
            let started = try JSONDecoder().decode(TransferStarted.self, from: await control(
                call, "POST", "/transfer/agent", body: Self.json(Body(toUserId: toUserId, notes: notes))))
            let consult = Consult(leg: media.makeLeg(onReconnecting: {}, onDisconnected: {}), transferId: started.transferId)
            call.consult = consult
            try await call.call?.setMicrophone(enabled: false)
            call.call?.setRemoteAudioMuted(true)
            try await join(call, leg: consult.leg, room: "consult")
            if call.muted { try await consult.leg.setMicrophone(enabled: false) }
            return started.transferId
        } catch { throw normalizeError(error) }
    }
    /// The teammate takes over the caller; this agent leaves the call.
    public func completeTransfer() async throws {
        let call = try requireActive()
        guard let consult = call.consult else { throw AgentPhoneError.noTransfer }
        do {
            _ = try await control(call, "POST", "/transfer/\(Self.segment(consult.transferId))/complete")
            try await stop(call)
        } catch { throw normalizeError(error) }
    }
    /// Returns this agent to the caller.
    public func cancelTransfer() async throws {
        let call = try requireActive()
        guard let consult = call.consult else { throw AgentPhoneError.noTransfer }
        do {
            _ = try await control(call, "POST", "/transfer/\(Self.segment(consult.transferId))/cancel")
            call.consult = nil
            await consult.leg.disconnect()
            // Back with the caller, as muted or unmuted as the agent last chose.
            if !call.muted { try await call.call?.setMicrophone(enabled: true) }
            call.call?.setRemoteAudioMuted(false)
        } catch { throw normalizeError(error) }
    }

    public func listParticipants() async throws -> AgentPhoneParticipants {
        let call = try requireActive()
        do { return try JSONDecoder().decode(AgentPhoneParticipants.self, from: await control(call, "GET", "/participants")) }
        catch { throw normalizeError(error) }
    }
    /// Rings a teammate into the call.
    public func addTeammate(userId: Int) async throws -> AgentPhoneInvite {
        struct Body: Encodable { let userId: Int }
        return try await invite("/participants/users", body: Self.json(Body(userId: userId)))
    }
    /// Dials a phone number into the call with a verified caller ID.
    public func addPhoneNumber(toPhoneNumber: String, fromPhoneNumber: String) async throws -> AgentPhoneInvite {
        try await invite("/participants/phone", body: Self.json(["toPhoneNumber": toPhoneNumber, "fromPhoneNumber": fromPhoneNumber]))
    }
    public func cancelInvite(_ inviteId: String) async throws {
        let call = try requireActive()
        do { _ = try await control(call, "DELETE", "/participants/invites/\(Self.segment(inviteId))") }
        catch { throw normalizeError(error) }
    }
    /// Removes a participant this agent added.
    public func removeParticipant(_ identity: String) async throws {
        let call = try requireActive()
        do { _ = try await control(call, "DELETE", "/participants/\(Self.segment(identity))") }
        catch { throw normalizeError(error) }
    }

    /// Hangs up, as the inbox's End button does.
    public func end() async throws {
        do { if let call = active { try await stop(call) } } catch {
            onError?(normalizeError(error))
            throw normalizeError(error)
        }
    }
    /// Goes offline, hangs up, and drops every callback.
    public func dispose() async throws {
        defer { onStateChanged = nil; onError = nil; onLevels = nil }
        await goOffline()
        try await end()
    }

    private func refreshPresence(_ presence: Presence) async {
        do { try await presenceRequest(presence.credentials, "PUT") } catch {
            // Expired, revoked, or switched off: stop, and let the app ask for new credentials.
            guard !Task.isCancelled, self.presence === presence,
                  case VoiceError.requestFailed(let status)? = error as? VoiceError, [401, 403, 404].contains(status) else { return }
            await goOffline()
            onError?(AgentPhoneError.presenceEnded)
        }
    }
    private func presenceRequest(_ credentials: AgentPresenceCredentials, _ method: String) async throws {
        guard let url = URL(string: "\(baseURL)/phone/agent-calls/presence/\(Self.segment(credentials.presenceId))") else {
            throw VoiceError.invalidCredentials
        }
        _ = try await voiceControlRequest(session: session, url: url, controlToken: credentials.presenceToken, method: method)
    }

    private func invite(_ path: String, body: Data) async throws -> AgentPhoneInvite {
        let call = try requireActive()
        do {
            let invite = try JSONDecoder().decode(Invite.self, from: await control(call, "POST", path, body: body))
            return AgentPhoneInvite(inviteId: invite.inviteId, ringExpiresAt: Date(timeIntervalSince1970: invite.ringExpiresAt / 1000))
        } catch { throw normalizeError(error) }
    }
    private func requireActive() throws -> AgentCall {
        guard let call = active, !call.stopped else { throw VoiceError.notStarted }
        return call
    }
    /// Connects one room and publishes the microphone into it.
    private func join(_ call: AgentCall, leg: AgentPhoneLeg, room: String) async throws {
        let connection = try JSONDecoder().decode(AudioConnection.self, from: await control(
            call, "POST", "/connection", body: Self.json(["room": room])))
        guard !call.stopped else { return }
        guard URL(string: connection.serverUrl)?.scheme == "wss", !connection.participantToken.isEmpty else { throw VoiceError.invalidCredentials }
        try await leg.connect(url: connection.serverUrl, token: connection.participantToken)
        guard !call.stopped else { return }
        try await leg.setMicrophone(enabled: true)
    }
    private func poll(_ call: AgentCall) async {
        var failures = 0
        while !call.stopped && !Task.isCancelled {
            do {
                let status = try JSONDecoder().decode(CallStatus.self, from: await control(call, "GET"))
                guard !call.stopped else { return }
                failures = 0
                switch status.state {
                case .ended:
                    do { try await stop(call) } catch { onError?(normalizeError(error)) }
                    return
                case .waiting: state = .connecting
                case .ringing: state = .ringing
                case .connected: state = .connected
                }
            } catch {
                guard !call.stopped && !Task.isCancelled else { return }
                failures += 1
                if failures >= 3 {
                    onError?(normalizeError(error))
                    do { try await stop(call) } catch { onError?(normalizeError(error)) }
                    return
                }
            }
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
        }
    }
    private func emitLevels(_ call: AgentCall) async {
        while !call.stopped && !Task.isCancelled {
            if let onLevels, let leg = call.consult?.leg ?? call.call { onLevels(leg.levels()) }
            do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return }
        }
    }
    /// Starts the call once this app is in the room with a live microphone. An
    /// accepted call can be joined before the caller's leg shows; the server
    /// says so, and the SDK retries until the join window closes.
    private func startCall(_ call: AgentCall) async throws {
        guard let url = URL(string: "\(baseURL)/phone/agent-calls/\(call.credentials.callId)/connect") else { throw VoiceError.invalidCredentials }
        let deadline = Date().addingTimeInterval(Self.connectRetryWindow)
        while true {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("Bearer \(call.credentials.controlToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) { return }
            let retryable = status == 409
                && (try? JSONDecoder().decode(ConnectRefusal.self, from: data))?.error == "CALLER_NOT_CONNECTED"
            guard retryable, Date() < deadline, !call.stopped else { throw VoiceError.requestFailed(status) }
            try await Task.sleep(nanoseconds: Self.connectRetryNanoseconds)
            if call.stopped { return }
        }
    }
    private func control(_ call: AgentCall, _ method: String, _ path: String = "", body: Data? = nil) async throws -> Data {
        guard let url = URL(string: "\(baseURL)/phone/agent-calls/\(call.credentials.callId)\(path)") else { throw VoiceError.invalidCredentials }
        return try await voiceControlRequest(session: session, url: url, controlToken: call.credentials.controlToken,
                                             method: method, body: body)
    }
    private func stop(_ call: AgentCall, hangUp: HangUp = .end) async throws {
        guard !call.stopped else { return }
        call.stopped = true; call.polling?.cancel(); call.levels?.cancel()
        if active === call { active = nil; state = .ended }
        // Run cleanup outside a canceled task so hang-up still reaches the server after local teardown.
        try await Task { @MainActor in
            await call.consult?.leg.disconnect()
            await call.call?.disconnect()
            _ = try await control(call, "DELETE", hangUp == .end ? "" : "?ifNotAnswered=true")
        }.value
    }
    private func normalizeError(_ error: Error) -> Error {
        if error is VoiceError || error is AgentPhoneError { return error }
        return VoiceError.callFailed
    }

    static func dtmfCode(_ key: String) -> UInt32 {
        switch key {
        case "*": return 10
        case "#": return 11
        default: return UInt32(key) ?? 0
        }
    }
    private static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? ""
    }
    private static func json(_ value: some Encodable) throws -> Data { try JSONEncoder().encode(value) }
    private static func validate(_ credentials: VoiceCredentials) throws {
        guard UUID(uuidString: credentials.callId) != nil, UUID(uuidString: credentials.sessionId) != nil,
              !credentials.controlToken.isEmpty else { throw VoiceError.invalidCredentials }
        guard try expiry(credentials.expiresAt) > Date() else { throw AgentPhoneError.expired }
    }
    private static func expiry(_ value: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallback = ISO8601DateFormatter()
        guard let date = formatter.date(from: value) ?? fallback.date(from: value) else { throw VoiceError.invalidCredentials }
        return date
    }
}

@MainActor
struct LiveKitAgentMedia: AgentPhoneMedia {
    func requestMicrophoneAccess() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }
    func makeLeg(onReconnecting: @escaping @MainActor () -> Void,
                 onDisconnected: @escaping @MainActor () -> Void) -> AgentPhoneLeg {
        LiveKitAgentLeg(onReconnecting: onReconnecting, onDisconnected: onDisconnected)
    }
}

@MainActor
final class LiveKitAgentLeg: AgentPhoneLeg {
    private final class Delegate: NSObject, RoomDelegate {
        let onConnectionState: @Sendable (ConnectionState) -> Void
        let onSubscribed: @Sendable () -> Void
        init(onConnectionState: @escaping @Sendable (ConnectionState) -> Void, onSubscribed: @escaping @Sendable () -> Void) {
            self.onConnectionState = onConnectionState; self.onSubscribed = onSubscribed
        }
        nonisolated func room(_ room: Room, didUpdateConnectionState state: ConnectionState, from oldState: ConnectionState) {
            onConnectionState(state)
        }
        nonisolated func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
            onSubscribed()
        }
    }
    private let room = Room()
    private let onReconnecting: @MainActor () -> Void
    private let onDisconnected: @MainActor () -> Void
    private var remoteMuted = false
    private lazy var delegate = Delegate(
        onConnectionState: { [weak self] state in
            Task { @MainActor [weak self] in
                if state == .reconnecting { self?.onReconnecting() }
                if state == .disconnected { self?.onDisconnected() }
            }
        },
        onSubscribed: { [weak self] in Task { @MainActor [weak self] in self?.applyRemoteVolume() } })

    init(onReconnecting: @escaping @MainActor () -> Void, onDisconnected: @escaping @MainActor () -> Void) {
        self.onReconnecting = onReconnecting; self.onDisconnected = onDisconnected
        room.add(delegate: delegate)
    }
    func connect(url: String, token: String) async throws { try await room.connect(url: url, token: token) }
    func setMicrophone(enabled: Bool) async throws { try await room.localParticipant.setMicrophone(enabled: enabled) }
    func setRemoteAudioMuted(_ muted: Bool) { remoteMuted = muted; applyRemoteVolume() }
    func publishDtmf(code: UInt32, digit: String) async throws { try await room.localParticipant.publishDtmf(code: code, digit: digit) }
    func disconnect() async {
        room.remove(delegate: delegate)
        await room.disconnect()
    }
    func levels() -> VoiceLevels {
        let remote = room.remoteParticipants.values.map(\.audioLevel).max() ?? 0
        return VoiceLevels(local: Self.unit(room.localParticipant.audioLevel), remote: Self.unit(remote))
    }
    private func applyRemoteVolume() {
        for participant in room.remoteParticipants.values {
            for publication in participant.audioTracks {
                (publication.track as? RemoteAudioTrack)?.volume = remoteMuted ? 0 : 1
            }
        }
    }
    private static func unit(_ value: Float) -> Double { value.isFinite ? min(1, max(0, Double(value))) : 0 }
}
