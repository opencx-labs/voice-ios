import XCTest
@testable import OpenCXVoice

private let callId = "0d6b7f0e-1d5c-4b1e-9d8a-1f0b6c2a9e11"
private let transferId = "4f2c1d0e-9b8a-4c7d-8e6f-5a4b3c2d1e0f"
private let presenceId = "5b1e2d3c-4a5f-4e6d-8c7b-9a0f1e2d3c4b"
private let presencePath = "https://api.example.com/phone/agent-calls/presence/\(presenceId)"
private let credentials = VoiceCredentials(
    callId: callId, sessionId: "8a5c2b7d-3e4f-4a1b-9c8d-7e6f5a4b3c21",
    controlToken: "agent-control", expiresAt: "2099-01-01T00:00:00.000Z")

private struct Recorded: Sendable {
    let method: String
    let path: String
    let body: [String: String]
    let authorization: String?
}
/// Shared between the HTTP stub (background threads) and the media fake (main actor).
private final class Log: @unchecked Sendable {
    static let shared = Log()
    private let lock = NSLock()
    private var _requests: [Recorded] = []
    private var _order: [String] = []
    private var _presenceRefusedAfter = Int.max
    private var _presenceRefusal = 403
    private var _connectReplies: [(status: Int, json: String)] = []
    var requests: [Recorded] { lock.withLock { _requests } }
    var order: [String] { lock.withLock { _order } }
    /// Presence requests after this many are refused with 403, as when the server revokes presence.
    var presenceRefusedAfter: Int {
        get { lock.withLock { _presenceRefusedAfter } }
        set { lock.withLock { _presenceRefusedAfter = newValue } }
    }
    /// The status a refused presence request gets.
    var presenceRefusal: Int {
        get { lock.withLock { _presenceRefusal } }
        set { lock.withLock { _presenceRefusal = newValue } }
    }
    /// Replies for the next `/connect` requests, in order; afterwards they succeed.
    var connectReplies: [(status: Int, json: String)] {
        get { lock.withLock { _connectReplies } }
        set { lock.withLock { _connectReplies = newValue } }
    }
    func nextConnectReply() -> (status: Int, json: String)? {
        lock.withLock { _connectReplies.isEmpty ? nil : _connectReplies.removeFirst() }
    }
    /// Records the request and returns how many presence requests came before it.
    @discardableResult
    func record(_ request: Recorded) -> Int {
        lock.withLock {
            let earlierPresence = _requests.filter { $0.path == presencePath }.count
            _requests.append(request); _order.append("\(request.method) \(request.path)")
            return earlierPresence
        }
    }
    func note(_ event: String) { lock.withLock { _order.append(event) } }
    func reset() { lock.withLock { _requests = []; _order = []; _presenceRefusedAfter = .max; _presenceRefusal = 403; _connectReplies = [] } }
}

/// The OpenCX API boundary.
private final class StubAPI: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url?.absoluteString ?? ""
        let path = url.replacingOccurrences(of: "https://api.example.com/phone/agent-calls/\(callId)", with: "")
        let earlierPresence = Log.shared.record(Recorded(method: request.httpMethod ?? "GET", path: path, body: Self.body(of: request),
                                                         authorization: request.value(forHTTPHeaderField: "Authorization")))
        var status = path == presencePath && earlierPresence >= Log.shared.presenceRefusedAfter ? Log.shared.presenceRefusal : 200
        var json: String
        if path == "/connect", let reply = Log.shared.nextConnectReply() { status = reply.status; json = reply.json }
        else if path == "/connection" { json = #"{"serverUrl":"wss://voice.example.com","participantToken":"media"}"# }
        else if path == "/transfer/agent" { json = #"{"transferId":"\#(transferId)","ringExpiresAt":1}"# }
        else if path == "/transfer/agents" { json = #"{"agents":[{"user_id":42,"name":"Sam","avatar_url":null,"current_chat_count":0}]}"# }
        else { json = #"{"state":"ringing","success":true}"# }
        let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil, headerFields: nil)
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    private static func body(of request: URLRequest) -> [String: String] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object.mapValues { "\($0)" }
    }
}

/// The media boundary.
@MainActor
private final class FakeLeg: AgentPhoneLeg {
    var microphoneEnabled: [Bool] = []
    var remoteMuted: [Bool] = []
    var dtmf: [(UInt32, String)] = []
    var disconnected = false
    func connect(url: String, token: String) async throws {}
    func setMicrophone(enabled: Bool) async throws {
        if microphoneEnabled.isEmpty { Log.shared.note("publish") }
        microphoneEnabled.append(enabled)
    }
    func setRemoteAudioMuted(_ muted: Bool) { remoteMuted.append(muted) }
    func publishDtmf(code: UInt32, digit: String) async throws { dtmf.append((code, digit)) }
    func disconnect() async { disconnected = true }
    func levels() -> VoiceLevels { VoiceLevels(local: 0, remote: 0) }
}
@MainActor
private final class FakeMedia: AgentPhoneMedia {
    var legs: [FakeLeg] = []
    func requestMicrophoneAccess() async -> Bool { true }
    func makeLeg(onReconnecting: @escaping @MainActor () -> Void,
                 onDisconnected: @escaping @MainActor () -> Void) -> AgentPhoneLeg {
        let leg = FakeLeg(); legs.append(leg); return leg
    }
}

@MainActor
final class OpenCXAgentPhoneTests: XCTestCase {
    private var media = FakeMedia()
    private var phones: [OpenCXAgentPhone] = []

    override func setUp() async throws {
        Log.shared.reset()
        media = FakeMedia()
    }
    override func tearDown() async throws {
        for phone in phones { try? await phone.dispose() }
        phones = []
    }
    private func phone(presenceRefreshNanoseconds: UInt64 = 20_000_000_000) throws -> OpenCXAgentPhone {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubAPI.self]
        let phone = try OpenCXAgentPhone(apiURL: "https://api.example.com", session: URLSession(configuration: configuration), media: media,
                                         presenceRefreshNanoseconds: presenceRefreshNanoseconds)
        phones.append(phone)
        return phone
    }

    func testPublishesTheMicrophoneBeforeAskingTheServerToDialWithOnlyTheCallsControlToken() async throws {
        let agent = try phone()
        let ringing = expectation(description: "ringing")
        agent.onStateChanged = { if $0 == .ringing { ringing.fulfill() } }
        try await agent.connect(credentials)
        XCTAssertEqual(Array(Log.shared.order.prefix(3)), ["POST /connection", "publish", "POST /connect"])
        XCTAssertEqual(Log.shared.requests.first { $0.path == "/connect" }?.authorization, "Bearer agent-control")
        await fulfillment(of: [ringing], timeout: 2)
        XCTAssertEqual(agent.state, .ringing)
    }

    func testSendsKeypadTonesWithStandardCodesAndRecordsEachKeyAndRejectsOtherInputBeforeSending() async throws {
        let agent = try phone()
        try await agent.connect(credentials)
        try await agent.sendDigits("1*#")
        let leg = try XCTUnwrap(media.legs.first)
        XCTAssertEqual(leg.dtmf.map(\.0), [1, 10, 11])
        XCTAssertEqual(leg.dtmf.map(\.1), ["1", "*", "#"])
        XCTAssertEqual(Log.shared.requests.filter { $0.path == "/keypad" }.map(\.body), [["key": "1"], ["key": "*"], ["key": "#"]])
        do {
            try await agent.sendDigits("12a")
            XCTFail("Invalid keypad input must be rejected")
        } catch AgentPhoneError.invalidDigits {}
        XCTAssertEqual(leg.dtmf.count, 3)
        XCTAssertEqual(Log.shared.requests.filter { $0.path == "/keypad" }.count, 3)
    }

    func testParksTheCallerInAWarmTransferAndReturnsToThemOnCancel() async throws {
        let agent = try phone()
        try await agent.connect(credentials)
        let targets = try await agent.listTransferTargets()
        XCTAssertEqual(targets, [AgentPhoneTransferTarget(userId: 42, name: "Sam")])
        let started = try await agent.startTransfer(toUserId: 42)
        XCTAssertEqual(started, transferId)
        XCTAssertEqual(media.legs.count, 2)
        XCTAssertEqual(Log.shared.requests.filter { $0.path == "/connection" }.map(\.body), [["room": "call"], ["room": "consult"]])
        let call = media.legs[0], consult = media.legs[1]
        XCTAssertEqual(call.microphoneEnabled, [true, false])
        XCTAssertEqual(call.remoteMuted, [true])
        XCTAssertEqual(consult.microphoneEnabled, [true])
        // The keypad would reach the waiting caller.
        do {
            try await agent.sendDigits("1")
            XCTFail("Keypad must be refused during a warm transfer")
        } catch AgentPhoneError.onHold {}
        XCTAssertTrue(call.dtmf.isEmpty)

        try await agent.cancelTransfer()
        XCTAssertTrue(consult.disconnected)
        XCTAssertFalse(call.disconnected)
        XCTAssertEqual(call.microphoneEnabled, [true, false, true])
        XCTAssertEqual(call.remoteMuted, [true, false])
        XCTAssertTrue(Log.shared.requests.contains { $0.method == "POST" && $0.path == "/transfer/\(transferId)/cancel" })
    }

    func testHangsUpOnTheServerEvenThoughTheLocalCallIsAlreadyTornDown() async throws {
        let agent = try phone()
        try await agent.connect(credentials)
        try await agent.end()
        XCTAssertEqual(agent.state, .ended)
        XCTAssertTrue(media.legs[0].disconnected)
        XCTAssertEqual(Log.shared.requests.filter { $0.method == "DELETE" }.map(\.path), [""])
    }

    func testKeepsTheAgentsMuteChoiceOnTheLegTheyTalkInAndBackWithTheCaller() async throws {
        let agent = try phone()
        try await agent.connect(credentials)
        try await agent.setMuted(true)
        try await agent.startTransfer(toUserId: 42)
        let call = media.legs[0], consult = media.legs[1]
        // Muted before the transfer: the teammate does not hear them either.
        XCTAssertEqual(consult.microphoneEnabled, [true, false])
        try await agent.setMuted(false)
        XCTAssertEqual(consult.microphoneEnabled, [true, false, true])
        XCTAssertEqual(call.microphoneEnabled, [true, false, false])
        try await agent.setMuted(true)
        try await agent.cancelTransfer()
        // Back with the caller, still muted as last chosen.
        XCTAssertEqual(call.microphoneEnabled, [true, false, false])
        XCTAssertEqual(call.remoteMuted, [true, false])
    }

    func testStaysRingableWhileOnlineAndStopsWhenPresenceIsRevoked() async throws {
        let interval: UInt64 = 100_000_000
        let agent = try phone(presenceRefreshNanoseconds: interval)
        let ended = expectation(description: "presence ended")
        var errors: [Error] = []
        agent.onError = { errors.append($0); if case AgentPhoneError.presenceEnded? = $0 as? AgentPhoneError { ended.fulfill() } }
        // Three refreshes succeed, then the server revokes presence.
        Log.shared.presenceRefusedAfter = 3
        try await agent.goOnline(AgentPresenceCredentials(presenceId: presenceId, presenceToken: "presence",
                                                          expiresAt: "2099-01-01T00:00:00.000Z"))
        XCTAssertTrue(agent.online)
        XCTAssertEqual(Log.shared.requests.filter { $0.path == presencePath }.map(\.method), ["PUT"])
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertFalse(agent.online)
        XCTAssertEqual(errors.count, 1)
        try await Task.sleep(nanoseconds: interval * 5)
        // One refused refresh, then offline: no further refreshes.
        let presence = Log.shared.requests.filter { $0.path == presencePath }
        XCTAssertEqual(presence.map(\.method), ["PUT", "PUT", "PUT", "PUT", "DELETE"])
        XCTAssertEqual(Set(presence.compactMap(\.authorization)), ["Bearer presence"])
    }

    func testRetriesConnectWhileAnAcceptedCallsCallerIsNotInTheRoomYetWithoutHangingUp() async throws {
        Log.shared.connectReplies = Array(repeating: (409, #"{"error":"CALLER_NOT_CONNECTED"}"#), count: 2)
        let agent = try phone()
        let live = expectation(description: "live")
        agent.onStateChanged = { if $0 == .ringing { live.fulfill() } }
        try await agent.connect(credentials)
        XCTAssertEqual(Log.shared.requests.filter { $0.path == "/connect" }.count, 3)
        XCTAssertFalse(Log.shared.requests.contains { $0.method == "DELETE" })
        await fulfillment(of: [live], timeout: 2)
        XCTAssertFalse(media.legs[0].disconnected)
    }

    func testAfterAFailedConnectOnlyCancelsAReservationAndNeverHangsUpAnAnsweredCaller() async throws {
        Log.shared.connectReplies = [(422, "{}")]
        let agent = try phone()
        do {
            try await agent.connect(credentials)
            XCTFail("A refused connect must fail")
        } catch VoiceError.requestFailed(let status) { XCTAssertEqual(status, 422) }
        XCTAssertEqual(Log.shared.requests.filter { $0.method == "DELETE" }.map(\.path), ["?ifNotAnswered=true"])
        XCTAssertEqual(agent.state, .ended)
        XCTAssertTrue(media.legs[0].disconnected)
    }

    func testGoesOfflineWhenTheTeammateIsNoLongerInTheOrganization() async throws {
        let agent = try phone(presenceRefreshNanoseconds: 100_000_000)
        let ended = expectation(description: "presence ended")
        var errors: [Error] = []
        agent.onError = { errors.append($0); if case AgentPhoneError.presenceEnded? = $0 as? AgentPhoneError { ended.fulfill() } }
        Log.shared.presenceRefusedAfter = 1
        Log.shared.presenceRefusal = 404
        try await agent.goOnline(AgentPresenceCredentials(presenceId: presenceId, presenceToken: "presence",
                                                          expiresAt: "2099-01-01T00:00:00.000Z"))
        XCTAssertTrue(agent.online)
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertFalse(agent.online)
        XCTAssertEqual(errors.count, 1)
    }
}
