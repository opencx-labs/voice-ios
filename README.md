# OpenCXVoice

Voice calling for OpenCX in iOS apps. iOS 15 or later is required.

This is an opt-in preview. Your organization needs access enabled and a compatible OpenCX backend deployment. Public availability requires a published version tag.

Once a release is available, add `https://github.com/opencx-labs/voice-ios` in Xcode's package dependencies and select the corresponding version. Add the `OpenCXVoice` product to your app.

Include `NSMicrophoneUsageDescription` in your app settings. Your authenticated server creates the call credentials; never put your OpenCX API key in the app.

See the [integration guide](https://docs.open.cx/phone/voice-sdk) for authentication, call controls, and lifecycle requirements.

## Agent phone

`OpenCXAgentPhone` puts a teammate's phone inside your own app: it places and answers calls on your OpenCX numbers. It requires the organization's "Allow agents to call from your apps" setting.

Your server, with a `phone:write` API key, creates a call (`POST /phone/agent-calls`) or accepts a ringing one (`POST /phone/agent-calls/accept`, after the `phone_call.ringing` webhook) for one agent, and passes the returned credentials to that agent's app unchanged. The app calls `connect(_:)`; an outbound call starts ringing only once the agent's microphone is live. For an accepted call, `connect(_:)` keeps retrying for up to about two minutes while the caller is not in the call yet. If `connect(_:)` fails, it cancels only an outbound call that was never dialed; it never hangs up an answered caller.

During the call, the app can mute, switch to the speaker, send keypad tones (`sendDigits`), transfer to a number or a teammate (`transferToNumber`, `startTransfer` then `completeTransfer` or `cancelTransfer`), add teammates or numbers, and hang up with `end()`. During a warm transfer the caller waits without hearing either agent, and the keypad is unavailable. Mute applies to whichever room the agent is talking in and stays as they last chose when they return to the caller.

To ring the agent in your app while it is open, your server requests presence credentials (`POST /phone/agent-calls/presence` with `{ "agentId": … }`, `phone:write`) and passes them to the app, which calls `goOnline(_:)`. The app keeps the agent ringable until `goOffline()` or `dispose()`; calls that ring them reach your server as `phone_call.ringing`. If the credentials expire or are revoked, or the agent is no longer in the organization, the agent goes offline and `onError` receives `AgentPhoneError.presenceEnded`: fetch new credentials and call `goOnline(_:)` again.

Licensed under MIT. See [LICENSE](LICENSE).
