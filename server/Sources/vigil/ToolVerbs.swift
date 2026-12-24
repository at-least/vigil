import AgentAnswers
import Domain
import Foundation
import Outbound
import Tools
import VigilWire

/// Runs `vigil <tool> --<parameter> <value> …`: the request the table makes, sent to VIGIL_URL. Prints the
/// answer and exits 0, or prints the refusal and exits 2 for the call's mistake (a 4xx), 1 for the server's.
func runTool(_ tool: Tool, _ arguments: [String], settings: Settings) async -> Int32 {
  if arguments == ["--help"] || arguments == ["-h"] {
    print(usage(of: tool))
    return 0
  }
  let given: Arguments
  switch parse(arguments, for: tool) {
  case .success(let parsed): given = parsed
  case .failure(let mistake):
    FileHandle.standardError.write(
      Data("vigil \(tool.name.rawValue): \(mistake.words)\n\n\(usage(of: tool))\n".utf8))
    return 2
  }
  let base: String
  do throws(Mistake) {
    base = try settings.requireVigilURL()
  } catch {
    FileHandle.standardError.write(Data("vigil: \(error.words)\n".utf8))
    return 2
  }
  guard let token = settings.vigilToken else {
    FileHandle.standardError.write(
      Data(
        "vigil: VIGIL_TOKEN is required: an agent token (vigil-admin token create <name>)\n"
          .utf8))
    return 2
  }
  var url = URLComponents(string: base + tool.path)
  // a verb's arguments are its body, so a long text is refused in the tool table's words and not by a URL's length
  var body: Data?
  if tool.method == .post {
    do {
      body = try OneRPCWire.json(
        of: given, nameOfTheWhole: "the arguments of \(tool.name.rawValue)")
    } catch {
      // each value is a text, and `parse` refused each name that is no key
      fatalError("not written as JSON: \(error)")
    }
  } else {
    url?.queryItems = given.all.isEmpty ? nil : given.queryItems
  }
  guard let target = url?.url else {
    FileHandle.standardError.write(
      Data("vigil: VIGIL_URL is \(base), and \(base)\(tool.path) is not a URL\n".utf8))
    return 2
  }
  let response: OutboundResponse
  do {
    response = try await send(
      OutboundRequest(
        method: tool.method == .post ? .post : .get, url: target,
        headers: [(name: "Authorization", value: "Bearer \(token)")], body: body))
  } catch {
    FileHandle.standardError.write(Data("vigil: \(error)\n".utf8))
    return 1
  }
  if (300..<400).contains(response.status) {
    FileHandle.standardError.write(
      Data(
        ("vigil: \(withoutQuery(target.absoluteString)) answered \(response.status), a redirect to "
          + "\(response.header("Location").map { shownBack(withoutQuery($0)) } ?? "another address"), which is not "
          + "followed: set VIGIL_URL to "
          + "the address vigil itself answers at\n").utf8))
    return 1
  }
  FileHandle.standardOutput.write(response.body + Data("\n".utf8))
  switch response.status {
  case 200..<300: return 0
  case 400..<500: return 2
  default: return 1
  }
}

/// What was given or answered as the CLI's own words say it back, which a terminal shows: quoted and cut as an answer does
/// a client's text, with nothing the terminal would act on.
func shownBack(_ text: String) -> String {
  withoutActingCharacters(quoted(text, atMost: maxFieldBytes))
}

/// `--name value`, `--name=value`, and `--flag` for a flag; a name the tool does not take is sent on, for the server
/// to refuse in the one error shape.
func parse(_ arguments: [String], for tool: Tool) -> Result<Arguments, Mistake> {
  var parsed: [Arguments.Argument] = []
  var rest = arguments[...]
  while let word = rest.popFirst() {
    guard word.hasPrefix("--"), word.count > 2 else {
      return .failure(
        Mistake(
          words: "\(shownBack(word)) is not --<parameter>: the tool takes no positional argument"))
    }
    let name = String(word.dropFirst(2))
    // by scalars, as a value may begin with a combining mark
    let scalars = name.unicodeScalars
    if let equals = scalars.firstIndex(of: "=") {
      parsed.append(
        .init(
          name: String(scalars[..<equals]), value: String(scalars[scalars.index(after: equals)...]))
      )
    } else if tool.parameter(named: name)?.kind == .flag {
      parsed.append(.init(name: name, value: "true"))
    } else if let value = rest.popFirst() {
      parsed.append(.init(name: name, value: value))
    } else {
      return .failure(Mistake(words: "\(shownBack(word)) takes a value"))
    }
  }
  // a verb's names are the keys of its body, and `OneRPCWire.json` writes none that this refuses; before two are compared
  for argument in parsed {
    let name = shownBack("--" + argument.name)
    if let why = OneRPCWire.whyCostly(text: argument.name, nameOfTheWhole: "the name \(name)") {
      return .failure(Mistake(words: "\(why), which no parameter's has"))
    }
  }
  // a verb's body is a JSON object, which would hold one of the two in silence
  for (index, argument) in parsed.enumerated()
  where parsed[..<index].contains(where: { $0.name == argument.name }) {
    return .failure(
      Mistake(words: "\(shownBack("--" + argument.name)) is given twice: give it once"))
  }
  return .success(Arguments(parsed))
}

func usage(of tool: Tool) -> String {
  var lines = [
    "usage: vigil \(tool.name.rawValue)"
      + tool.parameters.map { parameter in
        let word =
          parameter.kind == .flag
          ? "--\(parameter.name)" : "--\(parameter.name) <\(parameter.name)>"
        return parameter.isRequired ? " \(word)" : " [\(word)]"
      }.joined()
  ]
  lines.append("")
  lines.append(tool.description)
  for parameter in tool.parameters {
    // a flag takes no value here, and MCP's boolean two
    let taken = parameter.kind == .flag ? "" : parameter.taken
    lines.append(
      "  --\(parameter.name)  \(parameter.help)\(taken)\(parameter.isRequired ? " (required)" : "")"
    )
  }
  return lines.joined(separator: "\n")
}
