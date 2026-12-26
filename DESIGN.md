# vigil

For agents. vigil is a post-deploy verifier for iOS and Android apps and Swift servers: after every deploy it answers
"did this release break anything", and hands each answer to a coding agent as a unit of work. Its one reader is an agent
in a Claude Code session the developer opens, which pulls through the tools, `vigil status` first; vigil tells no person
anything by itself.

server/SPEC.md is the server's design: the concepts and their names, the API, the data, the rules and why each is what
it is. This file holds what is beside vigil's own server: how an app and a server of a project's are set up to send what
the rules read, and what the platforms were seen to do. A constant's value, a route or a flag is read in code, never
here; when this file and the code disagree, the code is right and this file is the bug.

No SDK, service or wire format of Sentry's is used, in an app, in CI or here (the open-source code symbolication is
ported from is in THIRD_PARTY_NOTICES.md).

## An app's setup

An agent configuring an app follows this; `vigil-admin project create` prints the calls with the project's key.

- The app starts vigil's SDK once, first thing at launch. It takes the SDK at a tag of this repository
  (`v<major>.<minor>.<patch>`, one tag for both platforms), fetched by git and pinned in the app's repository:
  `sdk/android`, a Gradle source dependency `vigil:vigil-sdk:<tag>` (how is in its build.gradle), and
  the product `VigilSDK` of the Swift package `vigil`, by this repository's git URL alone. An app's Package.resolved then
  pins vigil and nothing more.
- The release step runs in the job that builds a release, from the checkout it was built from: each symbol file, then
  the release (`e2e/android/release.sh` is a whole one). `version` and `build` are what the SDK reads from the build; a
  second spelling is a release nothing reports. Its `service` is the platform's, `ios` or `android`, as each app's
  SDK sends under its platform's name.
- The release step registers the release with the commits the build holds, its own first: the commit is what reported
  data cannot carry, and fixes are matched by it. A release that was never registered is no deploy, whoever runs it, and
  no verdict judges it. A shallow checkout leaves the range unknown.
- An error the app caught and cannot recover from is logged at `error` (or `fatal`): a request that failed for good, a
  purchase or a save that did not go through, a response it could not decode. vigil groups it by where it was logged and
  gives an agent a finding of it, as of a crash, which its fix closes by bringing its rate down; a condition the app
  handles as designed (the user offline, a cancel) is logged under `error`, a line alone, or it opens findings no fix can close. The message names what
  failed and why, never an id or the user's data: the title quotes its first line, and the group is the site's whatever
  the message.
- A logger of the app's own that calls `Vigil.log` makes every error its own site unless it passes the caller's
  site on. In Swift it takes `fileID: String = #fileID, function: String = #function, line: Int = #line` and forwards
  the three to `Vigil.log`. In Kotlin the site is the caller's stack, the logger's frame first, so nothing is
  forwarded: the logger and its caller are both frames of the site.
- A piece of work the user waits on (a purchase, a sign-in, a sync) is a `Vigil.operation(name)`, ended once on every
  path, a thrown one too: one never ended is a failure at the next launch. Its name is a fixed word, never an id or a
  path, as each name is counted apart. Each request it makes carries its `traceparent` as a header, so a server's lines and spans of that request are its trace.
- How an operation ended is said by who has to act. `ok` is that the user got what they asked for; `refused`
  that a rule said no and the user knows it (no stock, a wrong password, a declined card); `failed` that the app, or a
  service it needs, could not (no answer, one that does not decode, a full disk). A refusal called a failure is a fault
  that no fix ends; a failure called a refusal is a fault that nobody sees. The last two take a word, as `ok` may where it has kinds: a constant of an enum of the
  app's that is a `Vigil.Word` (in Swift an enum of Strings, by its raw values), as each word is counted apart, never an id or an exception's text, which is logged as a
  line.
- An app that lets its user write to support calls `Vigil.sendLines()` as it opens the mail, and writes
  `Vigil.installID` (`installId` in Kotlin) into the mail: the lines on the device are sent then alone, but for the few before a problem, and
  the id is what they are found by. Beside the button that opens the mail it shows the sentence that README.md gives.
- vigil takes the platform's report as correct and runs nothing beside it, and it reaches as far back as the
  platform's own reporting: a collector of its own for an older system is not one a project this size keeps stable.

### Android

- Symbol files: `app/build/outputs/mapping/release/mapping.txt`, and each unstripped library under
  `app/build/intermediates/merged_native_libs/release/`, for an app that has any.
- An app adds nothing to its manifest for vigil: the SDK's own (sdk/android/src/main/AndroidManifest.xml) asks for the
  permission `android.permission.INTERNET`, which the build merges into the app's. An app that made no request before
  has that permission from then on.
- An app adds nothing to its build for the map id its crashes are retraced by: R8 names each build itself (seen with R8
  9.4.14). A uuid a Gradle task writes into an asset was rejected for that. R8 rules with `-renamesourcefileattribute` remove the map id, and
  the app's Java crashes then find no mapping.
- A process has one state summary (`setProcessStateSummary`), where the SDK plants the release: an app that sets its
  own loses the release of its exit records.

### iOS

- Symbol files: `DEBUG_INFORMATION_FORMAT = dwarf-with-dsym` for Release, and each file under the archive's
  `dSYMs/*.dSYM/Contents/Resources/DWARF/`. A vendor's binary framework may ship no dSYM, and is found at a crash only.
- The name of the app's build configuration decides whether its launches count: the doc comment of `Vigil`
  (sdk/swift) says which names do.
- MetricKit needs a device: a simulator delivers no payload (what was measured is in server/SPEC.md section 2).

## A server's setup

An agent configuring a server in Swift follows this; `vigil-admin key create <project> --kind server` makes its key, and
`vigil-admin key list <project>` prints it beside the `Vigil.Configuration` that reads it from the environment.
server/Sources/TracedServer/Main.swift is a whole one, with Hummingbird, which vigil's own tests run.

- The server takes `VigilServer` by this repository's git URL at the apps' SDK tag, with the package trait `Server`, which
  is off by default. It is built by Swift 6.2 or later, which the root Package.swift asks for; its own Package.swift may
  be of tools version 6.1, and of no older one, which names no trait. That holds the package among its `dependencies:`
  and the product among its target's, `<version>` being the tag's without its `v`:

  ```swift
  .package(url: "https://github.com/at-least/vigil", exact: "<version>", traits: ["Server"])
  .product(name: "VigilServer", package: "vigil")
  ```

  To build on a Mac too it has `platforms: [.macOS(.v15)]`, or a later one: without the line SwiftPM builds it for an
  older macOS than `VigilServer`'s and refuses that. Linux reads no such line.
  A build without the trait stops at an error that gives the first line; a trait's name written wrongly is refused as the
  packages are resolved. A trait is one for a whole Package.swift and all it takes: one that holds an app and a server
  together pins every package of the server's for the app too, so an app that is to pin vigil alone has a package or an
  Xcode project of its own.
- `Vigil.run` is given the whole of the server's life, at its entry. Inside it, before anything logs or makes a span:
  `LoggingSystem.bootstrap` with a `MultiplexLogHandler` of the handler the server logs to already and
  `vigil.logHandler`, and `InstrumentationSystem.bootstrap(vigil.tracer)`. The first is `Logging`'s and the second
  `Tracing`'s, so the server's target takes those too, `.product(name: "Logging", package: "swift-log")` and
  `.product(name: "Tracing", package: "swift-distributed-tracing")`, and its Package.swift names both packages, each at
  the version the root Package.swift gives or a later one of the same major version. Each of the two bootstraps is done
  once in a process, so a server that has the first call already changes it and adds none, and one that has another
  tracer gives it up. What makes the spans is the framework's own middleware, `TracingMiddleware` of Hummingbird, added
  first; a piece of work inside a request that is worth its own count and time is a `withSpan`. A server that forgot a
  bootstrap builds and serves, and `vigil status` says of it that no batch ever arrived, as of one with no traffic:
  where nothing was recorded, a line on its standard error names the missing call, a minute after the start and as
  `Vigil.run` ends.
- The one place in which the server sends its statements to its database runs each by `try await vigil.database("orders.byAccount") { … }`, so vigil tells the
  time in the database from the rest and names the statements that took most: the name is a fixed word for the statement, and never
  holds a value of it. A server with statements in many places gets one such place first. A call to another
  service by AsyncHTTPClient is counted by itself, by the host it asks.
- **A flow** is a piece of the server's business whose end somebody waits for, or a job: signing in, linking a phone, placing an order,
  taking a payment, the night's sweep. It is what a person would say went wrong, where a request is how they asked: one that only reads is none, as its request says all of it. Each is
  declared once and its every run goes through `vigil.flow`, which counts how it ended and writes the server's own log line of it:

  ```swift
  enum LinkPhone: Flow {
    static let name = "link_phone"
    // `thrown` is the end of an error that a helper throws
    static let rule = FlowRule<Self>(faults: [.codeUsed], thrown: { $0 is Throttled ? .refused(.throttled) : nil })
    enum Result: String, Word { case linked, mergeOffered = "merge_offered" }
    enum Refusal: String, Word { case codeWrong = "code_wrong", codeUsed = "code_used", throttled }
    enum Failure: String, Word { case database }
  }

  return try await vigil.flow(LinkPhone.self, by: .device(deviceID), logger: logger) {
    try await enforceThrottle(phone)
    guard let account = try await take(code) else { return .refused(.codeWrong, response) }
    return .ok(.linked, linked(account))
  }
  ```

  - **How it ended.** `ok`: who asked got what they asked for. `refused`: a rule said no, as a wrong code or a sold-out shelf is; it is no
    error, and one caller refused again and again is a problem all the same. `failed`: the server, or a service it needs, could not.
    A mistake of the server's own that a rule answers (a code used before it was sent) is `refused` with a word among the `faults` of the flow's rule.
  - **A word** is a case of an enum and says which rule or which part: one for each thing that would be mended by itself, a few and not tens. It
    never holds a value. An error with no word is a failure told by its type, so the rule's `thrown` names the refusals that helpers throw, and a failure where which one it was decides what is done.
  - **`part`** is the kind of the flow that is worth its own count, an enum too: a way to sign in, a way to pay. **`detail`** is a short text that no
    count needs: a country, another service's code. **`subject`** is what the run is about, an order's or a job's number, the same text
    in each flow of it: by it `followedBy` joins an order that was paid to one that was sent.
  - **`by`** is who asked: `.device` with the id an app keeps for its install, `.browser` with a site's mark, `.hash` with a keyed hash of an account's
    number. It is never a phone number, a mail address or a name, nor a hash of one that has no key, which is found by trying each. An empty id, as of a header
    that was left empty, is no caller, and so is one longer than any real one. A job has `by: nil`.
  - **`rule`** says what of the flow's runs is a problem, by the labels of `FlowRule`; a flow with nothing to say of that writes `FlowRule<Self>()`.
    Its `longestSilence` is for a flow that never rests that long while all is well, a nightly job's a little over a day: `.seconds(90_000)`.
  - A flow's log line is not logged again beside it: a failed run's error that is to have its lines before it is an `error` of the logger where it is caught.
- `vigil.request(id: …)` puts the id that the server's own log has of a request on all that vigil has of it, so an agent finds the rest of its lines there: a
  middleware behind `TracingMiddleware` calls it, with Hummingbird's `context.id`. `vigil.request(by: …)` puts who asked on the request's row, where it is known, by the same rules as a flow's `by`.
- A server's own tests, and one started without a vigil, have `Vigil.sendingNothing` in the place of the value that `Vigil.run` gives: its flows run
  and write their log lines, and nothing is sent.
- The process ends by a graceful stop: `runService()` returns at a SIGTERM, and `Vigil.run` then sends what is left. One
  that calls `exit` loses the last seconds, and so does one that is killed first: the deploy step or the service manager
  waits longer than the server's own stop and `Vigil.stopTimeout` together.
- A request to another server of the project carries its trace where its client is handed one: AsyncHTTPClient takes the
  process's tracer when its configuration is made, so its clients are made after the bootstrap.
- `key` comes from the server's environment, never from its code: any holder can write the project's server records.
  `service` is the server's name in the project, one for all its processes. `version` is the commit the binary was built
  from. `environment` is `.production` for the deployed server alone; what a `.debug` one sends is judged by nothing.
- The deploy step registers the release before the new processes start, as `vigil-admin project create` prints it: with
  `service` and `version` as the configuration has them, and no build. An unregistered release names no commits, so nothing found of it has suspects and no fix is
  matched.
- Every request is sent, with how it ended: `ok`, `refused` by a 4xx, `failed` by a 5xx or by an error with no answer. A log line at `warning` or above is
  an error, sent with the lines of its request before it, whatever their level, so what leads to an error is logged at `info` or `debug`, and
  what is no error (a caller's mistake, a retry that will do) at no more than `notice`: vigil would show it as one. Every other line
  stays in the server's own log. A logger's level is below what is to be kept for an error: what it does not take, vigil never sees. An
  error's group is the site of its logger call, so a helper that logs for others takes `file: String = #fileID,
  function: String = #function, line: UInt = #line` and passes them on.
- A message's changing values stand in its metadata, not in its text, and no person's data in either. What is plainly a mail address or a phone
  number is masked in both, which mends the plainest mistake and no other: a name or a street goes as it is. Of what
  `LogRequestsMiddleware` logs the URI is cut after its path, and the headers `authorization`, `cookie` and `set-cookie` are left out, as each may hold what signs a
  user in. Every other header it is told to write is sent whole, `x-forwarded-for` and `referer` too. A key of the server's
  own metadata is its own word, one named `cookie` too, and is sent.
- Of a span its name goes, how it ended, how long it took and the type of its error: none of its attributes, whatever the middleware records, and none of the error's words. A
  span's name is a fixed word or a route's pattern (`/items/{id}`, as Hummingbird's middleware names
  one), as each name is counted apart.
- A request's operation is named by its method and its route's pattern, `GET /items/{id}`: the SDK puts the method
  before the name the framework gives, unless that says it already. Each method that IANA registers for HTTP makes an
  operation of its own of a route; any other is `HTTP` there, as a caller can make one up (`PURGE /x` is `HTTP /x`).
