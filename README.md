# DecisionFoundationModels

Decision models, in Foundation Models.

A decision model doesn't write text. It reads something and answers typed
questions about it, with a probability for every allowed answer, in one
forward pass. That makes it fast, cheap and calibrated where a chat model
would be slow, costly and guessing. This package brings decision models into
the Foundation Models framework as a first-class `LanguageModel`.
`SystemOneLanguageModel` speaks the
[System One API](https://docs.typesafe.ai/api/system-one) as TypeSafe
documents it, for Jev and the other servers that implement it, and it's
tested live against Clef on [oMLX](https://github.com/jundot/omlx).

The questions are a `@Generable` type, and the answers come back in it, typed:

```swift
import DecisionFoundationModels
import FoundationModels

@Generable
struct Triage {
    @Guide(description: "Is the customer asking for their money back?")
    var refund: Probability
    @Guide(description: "Which team should handle the ticket?")
    var team: Choice<Team>
    @Guide(description: "How upset is the customer?")
    var mood: Score<Mood>
}

let model = SystemOneLanguageModel(
    name: "clef-oQ4e",
    url: URL(string: "http://my-mac.local:8000/v1")!,
    apiKey: apiKey, // read from the Keychain
    server: .omlx
)
let session = LanguageModelSession(model: model)
let triage = try await session.respond(to: ticket, generating: Triage.self).content

if triage.refund > 0.8, triage.team.value == .billing { … }
```

When a decision isn't clear, a `CascadeLanguageModel` hands it to a model that
thinks it through.

Built at Moon.

## The package

Swift package at the repo root; product `DecisionFoundationModels`; iOS, macOS
and visionOS 27+; no dependencies. It uses only the framework's public
`LanguageModel` and `LanguageModelExecutor` protocols, and holds
`SystemOneLanguageModel`, the decision types, and `CascadeLanguageModel`.

## How a decision maps onto Foundation Models

| Foundation Models | System One |
|---|---|
| The `@Generable` type you ask for | The questions: one per decision property, keyed by its path (`company.studio`) |
| A property's `@Guide` description | That question's instructions |
| The prompt | The state, the thing being decided about. Text stays text, a `Generable` value becomes its JSON object with its fields named, and a prompt of several parts becomes an array |
| The session's instructions | A frame for every question, put before each one's instructions |
| An `Outcome` enum's cases and criteria | A choice's options, or a score's levels |
| A `Proposition`'s `whenTrue` and `whenFalse` | A noul's criteria |
| The answers | The content of the response, in the shape of your type |

Each response decides about the latest prompt alone. Earlier prompts and
responses aren't part of the state, so one session can screen a thousand
listings without carrying the first into the last. To decide about a
conversation, put the conversation in the prompt.

Instructions are repeated in every question. Keep long material, like a
description of who you're screening for, in the prompt, where it's read once.

## The decision types

- **`Probability`** answers a yes-or-no question: `value` is the probability
  of yes. It compares with numbers (`triage.refund > 0.8`).
- **`Probability.Of<Definition>`** is the same, with what yes and no mean
  spelled out by a `Proposition`.
- **`Choice<Option>`** picks one of an `Outcome` enum's cases. `value` is the
  likeliest, and `choice[.billing]` is any option's probability.
- **`Score<Level>`** places the answer on an ordered scale, levels declared
  lowest first. `value` is the expected level, which can fall between levels,
  and `mostLikely` is the likeliest.

```swift
enum Team: String, Outcome {
    case billing, technical, account

    var criterion: String {
        switch self {
        case .billing: "Charges, refunds, invoices and plans"
        case .technical: "Bugs, outages and anything that won't load"
        case .account: "Signing in, passwords and profile changes"
        }
    }
}

enum CanWorkThere: Proposition {
    static let whenTrue = "It's in one of her cities, or remote from one."
    static let whenFalse = "It's somewhere she can't work."
}
```

`Bool` and string-enum properties work too, so a `@Generable` type written for
a chat model can be asked as it is. They get the likelier answer, and the
probability is lost. Use the decision types when you want it.

The decision types are ordinary `Generable` types, so a generative model can
answer them as well: the on-device model, or a chat model through
OMLXFoundationModels, writes the numbers down. If a generative model's numbers
don't add up to 1, they're taken as weights and scaled so they do. A decision
model's are kept exactly as it reported them. All four types are `Codable`,
as their probabilities.

## Servers

`server: .standard`, the default, sends the System One API as TypeSafe
defines it. `server: .omlx` adds what oMLX supports beyond it:

- **No silent truncation.** oMLX cuts a state too long for Clef down to fit,
  unless asked not to. With `.omlx` it's asked not to, so a state that's too
  long throws `LanguageModelError.contextSizeExceeded` with the token counts.
- **Images**, for models with a vision tower. Attachments in the prompt are
  turned upright and sent as JPEGs, and the model declares `.vision`.
- **Prewarming** sends a small request that loads the model, so the first
  real one doesn't wait for it. With `.standard`, prewarming does nothing:
  a hosted server's requests cost money, and it keeps its models loaded.

## What it won't do

It doesn't invent an answer. A request for text (`respond(to:)` without a
type) throws `RequestError.schemaRequired`. A property a decision model can't
answer, like a `String` or an array, throws `RequestError.unsupportedSchema`
naming it, before anything is sent. An answer the server left out, or one that
doesn't fit its question, throws `RequestError.invalidAnswer`. Nothing is
filled in.

It doesn't pass on a server's `confidence`, because servers compute it
differently. Clef reports the top probability; TypeSafe documents a measure of
how concentrated the distribution is. The decision types carry the
probabilities, which mean the same thing everywhere. A server's own figures
are in the response's metadata:

```swift
if case .response(let response)? = session.transcript.last {
    let answers = response.metadata[SystemOneLanguageModel.MetadataKey.answers]
}
```

`MetadataKey.questions` holds the questions as they were sent, which is the
quickest way to see what a schema became.

Errors map onto the framework's where they mean the same thing: a state too
long for the model is `contextSizeExceeded`, and a server that's busy (429, 503
or 529) is `rateLimited`, with the time from `Retry-After`. Anything else is a
`ServerError` with the server's own message. That includes errors oMLX sends
in the body of a reply it has already started, to keep a long request's
connection open.

## Schemas built at run time

When the questions come from a file rather than from code, build the schema
with `DynamicGenerationSchema` and read the answers back with the same types:

```swift
let screening = DynamicGenerationSchema(
    name: "Screening",
    properties: questions.map { question in
        DynamicGenerationSchema.Property(
            name: question.id,
            description: question.text,
            schema: .probability(named: question.id)
        )
    }
)
let schema = try GenerationSchema(root: screening, dependencies: [])
let content = try await session.respond(to: listing, schema: schema).content
let apply = try content.value(Probability.self, forProperty: "apply")
```

`.choice(named:options:)` and `.score(named:levels:)` do the same for the other
types.

## Cascades

A decision model answers at once. A reasoning model thinks first, and takes
far longer. `CascadeLanguageModel` puts the two together: the intuition
answers, and the deliberation model answers the same type only when the
intuition's answer calls for it.

```swift
let cascade = CascadeLanguageModel(
    intuition: SystemOneLanguageModel(name: "clef-oQ4e", url: server, apiKey: apiKey, server: .omlx),
    deliberation: OMLXLanguageModel(
        name: "Inkling-2-Mini-oQ4e-mtp", url: server, apiKey: apiKey,
        structuredOutput: .afterReasoning
    )
)
let session = LanguageModelSession(model: cascade, instructions: brief)
let screening = try await session.respond(to: listing, generating: Screening.self).content
```

An `Escalation` says when to ask the deliberation model:

- **`.unsure(below: 0.7)`**, the default, escalates when the likeliest answer
  to any `Probability`, `Choice` or `Score` has a probability below the
  threshold, so a yes-or-no between 0.3 and 0.7 goes on. `Bool` and enum
  properties carry no probability, and don't count. 0.7 is a place to start;
  tune it against answers you've checked.
- **`.when(Screening.self) { … }`** decides from the answer, typed.
- **`.when { content in … }`** decides from the generated content, for schemas
  built at run time, or text.
- **`.always`** asks both, to compare them.

The response is the answering model's, with its reasoning. Its metadata says
whether the cascade escalated, and when it did, keeps what the intuition
answered and its metadata:

```swift
if case .response(let response)? = session.transcript.last,
   let intuition = response.metadata[Escalation.MetadataKey.intuition] {
    let first = try Screening(intuition)
}
```

The response's usage counts every token both models read or wrote. The
intuition's answer arrives whole, once the cascade knows it's the one to keep;
the deliberation model's streams as it's written. A session shows a model's
reasoning together with the answer it led to, not as it's thought, so a long
think shows as a wait.

Either side can be any `LanguageModel` that answers the type: two decision
models, a small one before a large one, or two generative models writing text.
Both see the whole conversation. Neither can call tools, and an error from
either is the cascade's: it doesn't answer with the other model instead.

The cascade above uses
[OMLXFoundationModels](https://github.com/angelsbrood/OMLXFoundationModels)
for the reasoning model; this package doesn't depend on it. Its
`.afterReasoning` lets a reasoning model think before it answers a type.
Under a grammar, Inkling 2 doesn't think at all.

## Keys

An API key passed to `SystemOneLanguageModel` is for development against your
own server. Keep it in the Keychain, and never put it in source, an
Info.plist, an `.xcconfig` or a bundled resource. An app you distribute
shouldn't hold a key at all; route its requests through a backend of your own.

## Tests

Open `Package.swift` in Xcode and choose Product › Test, or run `swift test`.
The tests run against a mock server, plus a scripted generative model for the
types' other half and for cascades. Live tests run against a real server when
`SYSTEMONE_TEST_ENDPOINT` is set:

```
SYSTEMONE_TEST_ENDPOINT=http://127.0.0.1:8000/v1 SYSTEMONE_TEST_API_KEY=<key> swift test --filter Live
```

`SYSTEMONE_TEST_MODEL` defaults to `clef-oQ4e`, and `SYSTEMONE_TEST_SERVER` to
`omlx`. The live cascade asks `SYSTEMONE_TEST_INTUITION_MODEL`, by default
`clef-flash-oQ4e`, before the test model. To keep the key out of your scheme, set
`SYSTEMONE_TEST_KEYCHAIN_SERVICE` to a Keychain item's service instead; its
account is the endpoint's `host:port`.

## License

Apache License 2.0; see `LICENSE.txt`.
