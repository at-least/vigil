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
  handles as designed (the user offline, a cancel) is logged under `error` (on iOS under the service's threshold, `error` unless
  `vigil-admin service set` sets another), a line alone, or it opens findings no fix can close. The message names what
  failed and why, never an id or the user's data: the title quotes its first line, and the group is the site's whatever
  the message.
- A logger of the app's own that calls `Vigil.log` makes every error its own site unless it passes the caller's
  site on. In Swift it takes `fileID: String = #fileID, function: String = #function, line: Int = #line` and forwards
  the three to `Vigil.log`. In Kotlin the site is the caller's stack, the logger's frame first, so nothing is
  forwarded: the logger and its caller are both frames of the site.
- A piece of work the user waits on (a purchase, a sign-in, a sync) is a `Vigil.operation(name)`, ended once on every
  path, a thrown one too: one never ended is a failure at the next launch. Its name is a fixed word, never an id or a
  path, as each name is counted apart. Each request it makes carries its `traceparent` as a header, on iOS its
  `tracestate` too, so a server's lines and spans of that request are its trace.
- How an operation ended is said by who has to act. On Android `ok` is that the user got what they asked for; `refused`
  that a rule said no and the user knows it (no stock, a wrong password, a declined card); `failed` that the app, or a
  service it needs, could not (no answer, one that does not decode, a full disk). A refusal called a failure is a fault
  that no fix ends; a failure called a refusal is a fault that nobody sees. The last two take a word, as `ok` may where it has kinds: a constant of an enum of the
  app's that is a `Vigil.Word`, as each word is counted apart, never an id or an exception's text, which is logged as a
  line. On iOS an operation ends with `ok` or `failed(reason)`.
- On Android an app that lets its user write to support calls `Vigil.sendLines()` as it opens the mail, and writes
  `Vigil.installId` into the mail: the lines on the device are sent then alone, but for the few before a problem, and
  the id is what they are found by.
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
- The process ends by a graceful stop: `runService()` returns at a SIGTERM, and `Vigil.run` then sends what is left. One
  that calls `exit` loses the last seconds, and so does one that is killed first: the deploy step or the service manager
  waits longer than the server's own stop and `Vigil.stopTimeout` together.
- A request to another server of the project carries its trace where its client is handed one: AsyncHTTPClient takes the
  process's tracer when its configuration is made, so its clients are made after the bootstrap.
- `key` comes from the server's environment, never from its code: any holder can write the project's server records.
  `service` is the server's name in the project, one for all its processes. `version` is the commit the binary was built
  from. `environment` is `.production` for the deployed server alone; what a `.debug` one sends is judged by nothing.
- The deploy step registers the release before the new processes start, as `vigil-admin project create` prints it: with
  `service` and `version` as the configuration has them, and no build. An unregistered release still makes its deploy at
  its first production record or settings call, but names no commits, so no finding of it has suspects and no fix is
  matched.
- What is logged at `error` or above, and a request answered with a status of 500 or more, are problems, sent whatever
  the rate, as an app's errors are: a caller's mistake (a 400, a 404) is logged below the service's threshold. An
  error's group is the site of its logger call, so a helper that logs for others takes `file: String = #fileID,
  function: String = #function, line: UInt = #line` and passes them on.
- Of a request its span sends the path, the user agent, the method, the status and the sizes, as the middleware records
  them. Its query string and its caller's address and port are left out whatever records them on a span, by name:
  OpenTelemetry's attributes of them, and the headers that proxies and content networks write a caller's address in,
  both listed in sdk/swift-server/Sources/VigilServer/Request.swift; so are the connection strings of a database and of
  a broker, for the password in them, and an answer's headers that hold a URL among other things, listed there too. Of a
  URL under one of the names listed there, the headers `referer` and `location` among them, the query, the fragment and a
  user and password before the host are cut. An attribute of any other name is sent as it is, a URL with
  its query too, and so is any other header the server has its middleware record, but for the three of the next point.
- The headers `authorization`, `cookie` and `set-cookie`, of a request and of an answer, are never sent, also where the
  server has a middleware record them, as each may hold what signs its user in: neither on a span nor among the headers
  that `LogRequestsMiddleware` writes. Every other header it has that middleware write is sent whole, `x-forwarded-for`
  and `referer` too. A key of the server's own metadata is its own word, one named `cookie` too, and is sent, but for
  `hb.request.headers`, the key that middleware writes under: a value there that is no dictionary of names and values is
  left out whole.
- Of a call the server makes, the server called, its port and the URL, cut after its path, are sent, and with them a
  secret that stands in the path. The path of a request, the words of an error and the name a span is given are sent as
  they are, so the server puts no user's data in them.
- A message's changing values stand in its metadata, not in its text, and no user's data in either, as both are sent as
  they are, but for what `LogRequestsMiddleware` logs: the URI is cut after its path, and the headers go without the
  three above; a span's name is a fixed word or a route's pattern (`/items/{id}`, as Hummingbird's middleware names
  one), as each name is counted apart.
- A request's operation is named by its method and its route's pattern, `GET /items/{id}`: the SDK puts the method
  before the name the framework gives, unless that says it already. Each method that IANA registers for HTTP makes an
  operation of its own of a route; any other is `HTTP` there, as a caller can make one up (`PURGE /x` is `HTTP /x`). A
  time budget names the operation whole: `vigil-admin service set <project> <service> --budget "GET /items/{id}=200"`, and
  `--no-budget "GET /items/{id}"` takes it away again.
