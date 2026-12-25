import Domain
import Foundation
import Hummingbird
import Tools

/// MCP's protocol versions, newest first: initialize answers the client's when it is one of these.
let mcpVersions = ["2025-11-25", "2025-06-18"]

/// A JSON-RPC id, a whole number or a string, answered as it came.
enum RPCID: Codable, Equatable {
  case number(Int64)
  case text(String)

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let number = try? container.decode(Int64.self) {
      self = .number(number)
    } else if let text = try? container.decode(String.self) {
      self = .text(text)
    } else {
      // of either type, so the error names neither, as one of the last type tried would
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "no whole number and no string")
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .number(let number): try container.encode(number)
    case .text(let text): try container.encode(text)
    }
  }
}

/// A request's id, left out in a notification.
struct RPCRequestID: Decodable {
  var id: RPCID?
}

/// A request's method, read apart from its id, so a method that does not read is answered with the request's id.
struct RPCRequestMethod: Decodable {
  var method: String?
}

/// The methods answered.
enum RPCMethod: String, CaseIterable {
  case initialize
  case ping
  case toolsList = "tools/list"
  case toolsCall = "tools/call"
}

/// JSON-RPC's code of a body that is not JSON, or that was not read as such.
private let parseError = -32_700

struct RPCError: Error, Encodable {
  var code: Int
  var message: String
}

/// A request that calls no tool for a fault of its body: its id, nil where that did not read, and the error it is answered.
struct RPCRefusal: Error {
  var id: RPCID?
  var error: RPCError
}

/// A key read from a JSON object's own keys.
struct AnyKey: CodingKey {
  var stringValue: String
  var intValue: Int? { nil }

  init(stringValue: String) {
    self.stringValue = stringValue
  }

  init?(intValue: Int) {
    nil
  }
}

/// Any JSON, of which it looks at no part: what does not read as this is none, or `readCallersJSON` gives it no decoder.
private struct AnyJSON: Decodable {}

/// What a refusal of a body that cannot be read shows for a request.
private let oneRequest = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#

/// tools/call's arguments: each value as text, a number as it was written, in key order.
struct CallArguments: Decodable {
  var arguments: Arguments

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: AnyKey.self)
    var all: [Arguments.Argument] = []
    for key in container.allKeys.sorted(by: { $0.stringValue < $1.stringValue }) {
      all.append(.init(name: key.stringValue, value: try Self.text(container, key)))
    }
    arguments = Arguments(all)
  }

  /// A Bool as true or false; a number through Decimal, which keeps the digits of each Int64 and of a fraction, up to 38;
  /// text as it is.
  static func text(_ container: KeyedDecodingContainer<AnyKey>, _ key: AnyKey) throws -> String {
    if let flag = try? container.decode(Bool.self, forKey: key) {
      return String(flag)
    }
    if let number = try? container.decode(Decimal.self, forKey: key) {
      return "\(number)"
    }
    if let text = try? container.decode(String.self, forKey: key) {
      return text
    }
    // of any of the three, so the error names none, as one of the last type tried would
    throw DecodingError.dataCorruptedError(
      forKey: key, in: container, debugDescription: "no string, no number and no Bool")
  }
}

struct ToolsCallParameters: Decodable {
  struct Parameters: Decodable {
    var name: String
    var arguments: CallArguments?
  }
  var params: Parameters
}

extension Routes {
  /// Streamable HTTP with one JSON answer per request; no SSE stream. A request refused for its body is answered in
  /// JSON-RPC, as a client may show its model no other answer, and is a line of the journal as every refusal is.
  func mcp(_ request: Request, on connection: CallersConnection, token: APIToken) async throws
    -> Response
  {
    do {
      return try await withBody(
        of: request, on: connection, upTo: agentCallLimitBytes, owner: .keyed,
        pastLimit: "an MCP request is at most \(agentCallLimitBytes) bytes"
      ) {
        try await answerRPC($0, token: token)
      }
    } catch let refusal as RPCRefusal {
      return await refuse(request, refusal, token: token)
    } catch let refusal as APIError where refusal.status == .badRequest {
      return await refuse(
        request,
        RPCRefusal(
          id: nil, error: RPCError(code: parseError, message: "parse error: \(refusal.detail)")),
        token: token)
    }
  }

  private func refuse(_ request: Request, _ refusal: RPCRefusal, token: APIToken) async -> Response
  {
    await refused(
      request,
      APIError(
        status: .badRequest, code: .invalid, detail: refusal.error.message,
        token: token.name.rawValue))
    return jsonResponse(
      .ok, encoded(RPCReply<Empty>(id: refusal.id, result: .failure(refusal.error))))
  }

  private func answerRPC(_ body: Data, token: APIToken) async throws -> Response {
    let shape =
      #"a request is one JSON object of "jsonrpc": "2.0", an "id" that is a whole number or a string, and a "method", "#
      + "one of " + RPCMethod.allCases.map(\.rawValue).joined(separator: ", ")
    // before a part of it is read: a body that is no JSON has no id to answer
    _ = try readCallersJSON(AnyJSON.self, of: body) { why in
      RPCRefusal(
        id: nil,
        error: RPCError(
          code: parseError,
          message:
            "parse error: \(why), so it is not read: send one JSON-RPC request, as \(oneRequest), \(howJSONIsRead)"
        ))
    }
    func invalid(_ why: String, id: RPCID?) -> RPCRefusal {
      RPCRefusal(
        id: id,
        error: RPCError(
          code: -32_600, message: "invalid request: \(why): \(shape), \(howJSONIsRead)"))
    }
    let id = try readCallersJSON(RPCRequestID.self, of: body) { invalid($0, id: nil) }.id
    let named = try readCallersJSON(RPCRequestMethod.self, of: body) { invalid($0, id: id) }.method
    guard let named else {
      // no notification either: one names its method too
      throw RPCRefusal(
        id: id,
        error: RPCError(code: -32_600, message: "invalid request: method is missing: \(shape)"))
    }
    guard let id else {
      return Response(status: .accepted)
    }
    guard let method = RPCMethod(rawValue: named) else {
      throw RPCRefusal(
        id: id,
        error: RPCError(
          code: -32_601,
          message: "method not found: \(shownArgument(named)): the methods answered are "
            + RPCMethod.allCases.map(\.rawValue).joined(separator: ", ")))
    }
    switch method {
    case .initialize:
      struct Initialize: Decodable {
        struct Parameters: Decodable {
          var protocolVersion: String?
        }
        var params: Parameters?
      }
      let asked = try readCallersJSON(Initialize.self, of: body) { why in
        RPCRefusal(
          id: id,
          error: RPCError(
            code: -32_602,
            message:
              #"initialize: \#(why): params is {"protocolVersion": the version the client speaks, a "#
              + #"string as "\#(mcpVersions[0])"}, \#(howJSONIsRead)"#))
      }.params?.protocolVersion
      return rpc(
        id,
        result: InitializeResult(
          protocolVersion: mcpVersions.first { $0 == asked } ?? mcpVersions[0],
          serverInfo: .init(name: "vigil", version: version), instructions: instructions))
    case .ping:
      return rpc(id, result: Empty())
    case .toolsList:
      return rpc(id, result: ToolsList(tools: tools.map(ToolsList.Entry.init)))
    case .toolsCall:
      let call = try readCallersJSON(ToolsCallParameters.self, of: body) { why in
        RPCRefusal(
          id: id,
          error: RPCError(
            code: -32_602,
            message:
              #"tools/call: \#(why): params is {"name": a tool tools/list names, "arguments": an "#
              + "object whose each value is a string, a number, true or false}, \(howJSONIsRead)"))
      }
      guard let tool = tool(named: call.params.name) else {
        throw RPCRefusal(
          id: id,
          error: RPCError(
            code: -32_602,
            message: "no tool is named \(shownArgument(call.params.name)): tools/list names them"))
      }
      let answer = await self.call(
        tool, call.params.arguments?.arguments ?? Arguments([]), token: token)
      return rpc(
        id,
        result: CallResult(
          content: [.init(text: String(decoding: answer.body, as: UTF8.self))],
          isError: !(200..<300).contains(Int(answer.status.code))))
    }
  }

  func rpc(_ id: RPCID?, result: some Encodable) -> Response {
    jsonResponse(.ok, encoded(RPCReply(id: id, result: .success(result))))
  }
}

/// A JSON-RPC answer: its id, null when the request's could not be read, and a result or an error.
struct RPCReply<Answer: Encodable>: Encodable {
  var id: RPCID?
  var result: Result<Answer, RPCError>

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: AnyKey.self)
    try container.encode("2.0", forKey: AnyKey(stringValue: "jsonrpc"))
    try container.encode(id, forKey: AnyKey(stringValue: "id"))
    switch result {
    case .success(let answer): try container.encode(answer, forKey: AnyKey(stringValue: "result"))
    case .failure(let error): try container.encode(error, forKey: AnyKey(stringValue: "error"))
    }
  }
}

struct Empty: Encodable {}

struct InitializeResult: Encodable {
  struct Capabilities: Encodable {
    var tools = Empty()
  }
  struct ServerInfo: Encodable {
    var name: String
    var version: String
  }
  var protocolVersion: String
  var capabilities = Capabilities()
  var serverInfo: ServerInfo
  var instructions: String
}

struct ToolsList: Encodable {
  struct Entry: Encodable {
    struct Schema: Encodable {
      var type = "object"
      var properties: Properties
      var required: [String]
    }
    /// The parameters by name, in the table's order.
    struct Properties: Encodable {
      var parameters: [Parameter]

      func encode(to encoder: any Encoder) throws {
        struct Property: Encodable {
          var type: String
          var description: String
          /// The words it takes and no other, where it takes some alone.
          var words: [String]?
          /// The least and the most of a count.
          var minimum: Int?
          var maximum: Int?

          enum CodingKeys: String, CodingKey {
            case type, description, minimum, maximum
            case words = "enum"
          }
        }
        var container = encoder.container(keyedBy: AnyKey.self)
        for parameter in parameters {
          let type =
            switch parameter.kind {
            case .text, .searched, .prose, .time, .choice: "string"
            case .integer, .count: "integer"
            case .flag: "boolean"
            }
          var property = Property(type: type, description: parameter.help)
          switch parameter.kind {
          case .choice(let words): property.words = words
          case .count(let range):
            (property.minimum, property.maximum) = (range.lowerBound, range.upperBound)
          case .text, .searched, .prose, .integer, .time, .flag: break
          }
          try container.encode(
            property,
            forKey: AnyKey(stringValue: parameter.name))
        }
      }
    }
    var name: String
    var description: String
    var inputSchema: Schema

    init(_ tool: Tool) {
      name = tool.name.rawValue
      description = tool.description
      inputSchema = Schema(
        properties: Properties(parameters: tool.parameters),
        required: tool.parameters.filter(\.isRequired).map(\.name))
    }
  }
  var tools: [Entry]
}

struct CallResult: Encodable {
  struct Content: Encodable {
    var type = "text"
    var text: String
  }
  var content: [Content]
  var isError: Bool
}
