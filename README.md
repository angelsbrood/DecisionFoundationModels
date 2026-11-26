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

```swift
.package(url: "https://github.com/angelsbrood/decisionfoundationmodels", from: "0.1.0"),
```

## How a decision maps onto Foundation Models

| Foundation Models | System One |
|---|---|
| The `@Generable` type you ask for | The questions: one per decision property, keyed by its path (`company.studio`) |
| A property's `@Guide` description | That question's instructions |
| The prompt | The state, the thing being decided about. Text stays text, a `Generable` value becomes its JSON object with its fields named, and a prompt of several parts becomes an array |
| The session's instructions | A frame for every question, put before each one's instructions; or part of the state, read once (see below) |
| An `Outcome` enum's cases and criteria | A choice's options, or a score's levels |
| A `Proposition`'s `whenTrue` and `whenFalse` | A noul's criteria |
| The answers | The content of the response, in the shape of your type |

Each response decides about the latest prompt alone. Earlier prompts and
responses aren't part of the state, so one session can screen a thousand
listings without carrying the first into the last. To decide about a
conversation, put the conversation in the prompt.

Instructions are repeated in every question, which suits a sentence or two.
Long material, like a description of who you're screening for, belongs in the
state, where it's read once. Put it in the prompt, or have the model place the
instructions there:

```swift
let model = SystemOneLanguageModel(
    name: "clef-oQ4e", url: server, apiKey: apiKey, server: .omlx,
    instructionsPlacement: .state(key: "candidate", promptKey: "listing")
)
// The state is {"candidate": <the instructions>, "listing": <the prompt>}.
// A Generable prompt's own fields go beside "candidate".
```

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
answers, and the deliberation model is asked only when the intuition's answer
calls for it.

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

### In the intuition's place, or a part of its own

As above, the deliberation model answers the same type, and its answer is the
response. That suits a larger model of the same kind, like `clef-oQ4e` after
`clef-flash-oQ4e`.

When the second model should say something the first can't, name the type it
answers with `deliberating:`, and give the response type an optional property
of that type. The intuition answers the rest of the type, the deliberation
model answers only that property, and the response holds both. A decision
model's probabilities stay what they were, beside a reasoning model's
decision and the sentence that explains it:

```swift
@Generable enum Call { case apply, pass, unsure }

@Generable struct SecondOpinion {
    @Guide(description: "One or two sentences naming the deciding factor.")
    var assessment: String
    var decision: Call
}

@Generable struct Screening {
    @Guide(description: "Should she apply for the job in `listing`?")
    var apply: Probability
    @Guide(description: "Is it the kind of work she wants?")
    var field: Probability
    @Guide(description: "A second look, when the first isn't clear.")
    var secondOpinion: SecondOpinion?
}

let cascade = CascadeLanguageModel(
    intuition: clef, instructions: Instructions(brief),
    deliberation: inkling, instructions: Instructions(candidate),
    deliberating: SecondOpinion.self,
    escalating: .when(Screening.self) { (0.1..<0.4).contains($0.apply.value) }
)
```

The property's guide frames the question for the deliberation model. For a
schema built at run time, name the part as its `DynamicGenerationSchema` is
named: `deliberating: "SecondOpinion"`.

### Instructions for each model

Each model can have instructions of its own, read in place of the
conversation's. The two models are often best told different things: a
decision model reads its whole input on every request, so it wants a short
brief, which `instructionsPlacement: .state(…)` puts in the state; a chat model
caches the start of its requests, so it can read everything. Without their own,
both read the conversation's.

### When to escalate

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
- **`a || b`** and **`a && b`** combine rules.
- **`rule.sampled(0.1)`** escalates a fixed tenth of what `rule` escalates:
  the same tenth every time, drawn by a stable hash of a key you pass with the
  request, so raising the rate only adds to the sample. It's how to audit what
  the intuition turns down:

```swift
let uncertain = Escalation.when(Screening.self) { (0.1..<0.4).contains($0.apply.value) }
let screenedOut = Escalation.when(Screening.self) { $0.apply < 0.1 }
let rule = uncertain || screenedOut.sampled(0.1)

let response = try await session.respond(
    to: listing, generating: Screening.self,
    metadata: [Escalation.RequestKey.sampleKey: "audit:\(listingID)"]
)
```

Without a key, the prompt's text is drawn. The hash is 64-bit FNV-1a, finished
with MurmurHash3's `fmix64`, and its top 53 bits are the draw, so the same
sample can be drawn anywhere.

A rule is a pure function of an answer, and `escalates(_:)` applies it to one
you kept. Keep the intuition's answers, and where each one goes can be worked
out again after a threshold moves, without asking a model anything. A decision
model's answers, kept as the server sent them (its response's
`MetadataKey.answers`), become content again with
`SystemOneLanguageModel.content(of:answers:)`.

### Deferring and resuming

A request can ask for the intuition alone, and a later one can take its
answer back and ask only the deliberation model. Over a batch, that keeps each
model busy, and loaded, for its whole turn, instead of the two trading places:

```swift
// Every listing, from the intuition.
let first = try await session.respond(
    to: listing, generating: Screening.self,
    metadata: [Escalation.RequestKey.deferring: true]
)
// The response's metadata says whether the rule escalated it:
// Escalation.MetadataKey.deferred.

// Later, the ones it escalated, from the deliberation model.
let second = try await session.respond(
    to: listing, generating: Screening.self,
    metadata: [Escalation.RequestKey.intuition: first.rawContent]
)
```

Resuming applies the rule again, so a kept answer the rule no longer escalates
comes back as it was, without a model being asked.

### What comes back

The response's metadata says whether the cascade escalated
(`Escalation.MetadataKey.escalated`). The response's own metadata is the
metadata of the model whose answer the response is, and the other model's is
kept beside it. When the deliberation model answered in the intuition's place,
the intuition's answer is kept too:

```swift
if case .response(let response)? = session.transcript.last,
   let intuition = response.metadata[Escalation.MetadataKey.intuition] {
    let first = try Screening(intuition)
}
```

The response's usage counts every token both models read or wrote. The
intuition's answer arrives whole, once the cascade knows it's kept; the
deliberation model's streams as it's written, into the response. A session
shows a model's reasoning together with the answer it led to, not as it's
thought, so a long think shows as a wait.

Either side can be any `LanguageModel` that answers its type: two decision
models, a small one before a large one, or two generative models writing text.
Both see the whole conversation. Neither can call tools, and an error from
either is the cascade's: it doesn't answer with the other model instead.

The cascades above use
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
