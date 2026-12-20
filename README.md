# Reallm

The Swift SDK for [Reallm](https://reallm.dev). Chat with LLMs from an Apple app without shipping a provider key: the app proves itself with App Attest, gets a short-lived token, and chats through Reallm, which holds your provider keys and routes to your providers (OpenRouter, OpenAI, Anthropic and others), with fallback.

Docs: [docs.reallm.dev](https://docs.reallm.dev). Console: [console.reallm.dev](https://console.reallm.dev).

## Requirements

- Swift 6, Xcode 26.4 or later.
- iOS 15, macOS 12, tvOS 15, watchOS 8. `LiveReply` needs iOS 17.
- The optional `ReallmApple` library (Apple's own models, below) needs Xcode 27.

## Install

In Xcode, choose **File › Add Package Dependencies…**, enter `https://github.com/Reallm-dev/reallm-swift`, and add the `Reallm` library to your app (and `ReallmApple` if you want Apple's models). In a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Reallm-dev/reallm-swift.git", from: "1.0.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "Reallm", package: "reallm-swift")]),
]
```

Xcode asks you to trust the package's macros the first time; on the command line, pass `-skipMacroValidation` to `xcodebuild`.

## Set up

In the console, add a provider and your app, and create an app key (the [quickstart](https://docs.reallm.dev/quickstart/) walks through it). Then, once at launch:

```swift
import Reallm

Reallm.configure(appKey: "my-project-Ab12Cd34Ef")
```

The app key ships in your app and isn't a secret. `configure` talks to `https://api.reallm.dev` unless you pass `baseURL:`.

In the Simulator or on a Mac, where App Attest isn't available, set `REALLM_DEVELOPER_TOKEN` in your Xcode scheme to a developer token from the console.

## Chat

```swift
let reply = try await Chat(messages: [.user("Hi")], model: "alias-smart").invoke()
print(reply.output)
```

`model` is a model id, or `alias-<slug>` for an alias set up in the console. `Chat` also takes `effort` (one scale for every provider), `provider` (pin a provider kind), `retries`, and `openRouter` (OpenRouter's provider routing).

## Tools

Mark a function `@Tool` and pass `$name`. The doc comment tells the model what it does and what each parameter means.

```swift
/// Current weather for a city.
/// - Parameters:
///   - city: The city to look up.
///   - unit: Celsius or Fahrenheit.
@Tool
func getWeather(city: String, unit: TempUnit = .celsius) async throws -> String {
    try await weatherService.summary(for: city, in: unit)
}

@Structured
enum TempUnit: String { case celsius, fahrenheit }

let reply = try await Chat(messages: messages, model: "alias-smart", tools: [$getWeather]).invoke()
```

The SDK runs the loop: it asks the model, runs the tools it calls (at the same time, when it calls several), sends their results back, and asks again until the model answers. A tool that throws doesn't end the chat; the model is told what went wrong. `maxToolRounds` (10 by default) stops a model that never stops calling tools.

- **Parameters** can be `String`, numbers, `Bool`, `Date`, arrays and optionals of those, or `@Structured` types. A parameter with a default may be left out by the model.
- **Return** a `String`, nothing, any `Encodable` (sent as JSON), or `ToolOutput(text:images:)`.
- **On a method**, `self.$search` is a tool that uses the object, such as a view model or a database, whose state the model never sees. The type must be `Sendable`, an actor, or `@MainActor`.
- **What a tool on an actor or the main actor returns** must be `Sendable`, since it crosses to the SDK's task. A default value is evaluated outside the actor too, so it can't read the actor's own state; give such a parameter an optional type and read the state inside the function.
- **`toolChoice`** (`.required`, `.tool($getWeather)`) asks the model to call a tool first. Some Claude models take this as a strong instruction, not a guarantee.
- **Without the macro**, build a `Tool(name:description:parameters:call:)` with a JSON schema and a function that takes the arguments as JSON.

## Conversations

A reply's own messages (the assistant's turns, the tools' results, and the model's reasoning) come back in `reply.messages`. Add them to your list unchanged, so the model keeps its earlier thinking on the next turn:

```swift
var messages: [Message] = [.system("You're a stylist."), .user("What should I wear in Kyiv?")]
let reply = try await Chat(messages: messages, model: "alias-smart", tools: [$getWeather]).invoke()
messages += reply.messages
messages.append(.user("And tomorrow?"))
```

`Message` is `Codable`, so you can save the list and restore it later. Keep it append-only: editing or removing earlier messages costs some models their earlier thinking.

## Prompts

Keep your system prompt on the server instead of in the app, where it can be read out of the binary. Write it in the Reallm console as a Prompt, with `{{name}}` where your app's input goes, and start a conversation from it:

```swift
var messages: [Message] = [
    .prompt("tarot-reading", input: ["name": "Anna", "card": "Death"]),
    .user("What does it mean?"),
]
let reply = try await Chat(messages: messages).invoke()
messages += reply.messages
```

- **No model.** The Prompt names the alias it runs on, so `model` can be left out. Without a model or a `.prompt` first, `invoke()` throws `ReallmError.modelRequired`.
- **Input** is any `Encodable` value: a dictionary or your own struct.
- **The version.** Each reply's messages carry the Prompt version they ran (`reply.promptVersion`). Keep them in the list, and the conversation stays on that version after you publish a new one; new conversations get the new one. To ask for a version yourself, pass `version:`.
- **Saving.** A list that starts with `.prompt` is `Codable` like any other.

## Streaming

```swift
for try await event in chat.stream() {
    switch event {
    case .thinking(let text): …        // The model's reasoning, as it's written.
    case .text(let text): …            // The answer, as it's written.
    case .toolStarted(let call): …     // A tool is running.
    case .toolFinished(let call): …    // With its output, or what went wrong.
    case .roundFinished(let messages): … // Everything the reply added so far.
    case .done(let reply): …           // The whole reply, with reply.messages.
    }
}

for try await piece in chat.stream().text { … }  // Only the answer's text.
```

For SwiftUI (iOS 17), `LiveReply` collects a streamed reply for a view:

```swift
@State private var reply = LiveReply()

var body: some View {
    ForEach(Array(reply.parts.enumerated()), id: \.offset) { _, part in PartView(part) }
    if !reply.runningTools.isEmpty { ProgressView() }
    Button("Ask") { reply.start(chat) }
}
```

Creating a `LiveReply` does nothing; `start` sends the chat, and `messages` holds what it added, even if it fails or is cancelled.

## Structured replies

```swift
@Structured
struct Outfit {
    /// What to wear on top.
    let top: String
    let umbrella: Bool
}

let outfit = try await chat.invoke(as: Outfit.self)
```

The schema comes from the declaration; tools run first if the chat has any.

## Apple's models

Add the `ReallmApple` library to run Apple's own models through the same `Chat`: the on-device model (iOS, macOS and visionOS 26.4 and later; free and offline) and Private Cloud Compute (OS 27 and later; needs Apple's entitlement, with a daily limit per person). They run on the device; your server never sees the request.

```swift
import ReallmApple

let reply = try await Chat(messages: messages, model: Reallm.Apple.onDevice.or("alias-smart")).invoke()
```

`or(_:)` picks Apple's model when it can run right now, and your model otherwise. `Reallm.Apple.onDevice.availability` says why not: OS too old, device not eligible, Apple Intelligence off, not ready yet, or (Private Cloud Compute) the daily limit reached. Tools, `@Structured` replies, streaming and `LiveReply` work as with any model; Prompts and forced tool calls don't, and throw `ReallmError.unsupportedByAppleModel`.

With `Reallm.configure`, each run is reported to your console's Logs and Usage, free and without the messages. `Reallm.Apple.reportsRuns = false` turns that off.

## Errors

The SDK throws `ReallmError` (`rejected`, `replyFailed`, `toolRoundsExceeded`, `modelRequired`, `appleModelUnavailable`, …), `URLError` for network failures, and `DecodingError` when a structured reply doesn't match. A failure after a tool has already run is `ChatInterrupted`, carrying `messages` so far: add them to your list instead of running the tools again. They're always a valid history: a call that never ran (past `maxToolRounds`) gets a failed result. A stream that breaks partway always throws; it never looks finished.

## License

MIT. See [LICENSE](LICENSE).
