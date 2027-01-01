import AppIntents
import Foundation
import UIKit

/// Where a Siri or Shortcuts action hands over to the app. One can run as the system launches
/// the app, before the plugin exists, so it waits here. Main thread only.
enum SystemEntries {
  private static var held: [[String: String]] = []
  private static var deliver: (([String: String]) -> Void)?

  static func attach(_ handler: @escaping ([String: String]) -> Void) {
    deliver = handler
    held.forEach(handler)
    held.removeAll()
  }

  static func send(_ entry: [String: String]) {
    if let deliver {
      deliver(entry)
    } else {
      held.append(entry)
    }
  }
}

// autodisable5: "问 dsh" no longer opens the app. It asks the already-running
// local engine over its existing HTTP RPC (the same session/create +
// session/prompt + session/page the Dart client uses, packages/dsh_client)
// and returns the reply text for Shortcuts to show or speak. The engine is a
// local service inside this app: if the app was killed or the engine was
// never started, iOS gives a background intent only a short window and a
// cold engine start (plus Dart-side auto-start settings) cannot be relied on
// inside it, so that case returns a clear prompt instead of pretending.
// Voice input and new conversation still open the app, as before.

@available(iOS 16.0, *)
struct AskDshIntent: AppIntent {
  static var title: LocalizedStringResource = "问 dsh"
  static var description = IntentDescription(
    "不打开 App，直接问本机已启动的 dsh 引擎，并返回回复文本。引擎未启动时会提示先打开 DSH Go 启动引擎。")
  static var openAppWhenRun = false

  @Parameter(title: "问题", requestValueDialog: "想问 dsh 什么？")
  var text: String

  static var parameterSummary: some ParameterSummary {
    Summary("问 dsh \(\.$text)")
  }

  func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
    let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty else {
      return .result(value: "", dialog: "没有听到问题。")
    }
    // Keep the process alive a little longer while waiting for the reply.
    let background = await MainActor.run {
      UIApplication.shared.beginBackgroundTask(withName: "dsh.shortcut.ask") {}
    }
    defer {
      if background != .invalid {
        Task { @MainActor in UIApplication.shared.endBackgroundTask(background) }
      }
    }
    let reply = await ShortcutAsk.ask(question)
    // Dialog (Siri speech) stays short; the returned value carries more.
    let spoken = reply.count > 600 ? String(reply.prefix(600)) + "……完整回复在快捷指令结果里。" : reply
    return .result(value: reply, dialog: "\(spoken)")
  }
}

/// Minimal client for the local engine's existing RPC. Login exchanges the
/// launch token for the dsh-auth cookie (GET /?token=…, 303), then unary
/// calls POST /api/<endpoint> with the client-request envelope — exactly the
/// Dart carrier's wire format, no new protocol.
private enum ShortcutAsk {
  static func ask(_ question: String) async -> String {
    // Wait briefly for a starting engine / Flutter registration, then give up
    // with a clear prompt rather than hanging the shortcut.
    var endpoint: (origin: String, token: String)?
    for _ in 0..<20 {
      if let live = EngineChannel.shared?.shortcutEndpoint() {
        endpoint = live
        break
      }
      try? await Task.sleep(nanoseconds: 1_000_000_000)
    }
    guard let endpoint else {
      return "dsh 引擎还没启动。先打开 DSH Go 启动本机引擎，再用快捷指令问我。"
    }
    let client = Client(origin: endpoint.origin)
    do {
      try await client.login(token: endpoint.token)
      let created = try await client.rpc("session/create", ["request": [String: Any]()])
      guard let sessionId = (created as? [String: Any])?["sessionId"] as? String, !sessionId.isEmpty else {
        return "dsh 没能新建会话，打开 App 看一下引擎状态。"
      }
      _ = try await client.rpc("session/prompt", [
        "request": [
          "requestId": UUID().uuidString.lowercased(),
          "sessionId": sessionId,
          "mode": "queue",
          "content": [["type": "text", "text": question]],
          "clientTimeZone": TimeZone.current.identifier,
        ]
      ])
      return await client.waitReply(sessionId: sessionId)
    } catch {
      return "问 dsh 失败：\(error.localizedDescription)。确认引擎还在运行后重试。"
    }
  }

  private final class Client: NSObject, URLSessionTaskDelegate {
    private let origin: String
    private var cookie: String?
    private lazy var session: URLSession = {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.httpCookieStorage = nil
      configuration.httpShouldSetCookies = false
      configuration.connectionProxyDictionary = [:]
      configuration.timeoutIntervalForRequest = 15
      return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    init(origin: String) { self.origin = origin; super.init() }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }

    func login(token: String) async throws {
      var allowed = CharacterSet.alphanumerics
      allowed.insert(charactersIn: "-_")
      guard let encoded = token.addingPercentEncoding(withAllowedCharacters: allowed),
        let url = URL(string: origin + "/?token=" + encoded)
      else { throw Failure("引擎地址无效") }
      let (_, response) = try await session.data(for: URLRequest(url: url))
      guard let http = response as? HTTPURLResponse, http.statusCode == 303,
        let header = http.value(forHTTPHeaderField: "Set-Cookie"),
        let match = header.range(of: #"dsh-auth-[A-Za-z0-9_-]+=[A-Za-z0-9_.-]+"#, options: .regularExpression)
      else { throw Failure("引擎登录失败") }
      cookie = String(header[match])
    }

    /// One unary RPC; returns the `value` of an ok result.
    func rpc(_ endpoint: String, _ args: [String: Any]) async throws -> Any? {
      guard let url = URL(string: origin + "/api/" + endpoint), let cookie else {
        throw Failure("引擎未登录")
      }
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.setValue(cookie, forHTTPHeaderField: "Cookie")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: [
        "type": "client-request",
        "rpcId": UUID().uuidString.lowercased(),
        "method": endpoint,
        "payload": ["args": args],
      ])
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, http.statusCode == 200,
        let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let result = envelope["result"] as? [String: Any]
      else { throw Failure("引擎无响应") }
      if result["ok"] as? Bool == true { return result["value"] }
      let message = (result["error"] as? [String: Any])?["message"] as? String
      throw Failure(message ?? "引擎拒绝了请求")
    }

    /// Poll the session log until the turn ends (bounded: a shortcut cannot
    /// wait forever; a long turn keeps running in the app).
    func waitReply(sessionId: String) async -> String {
      let deadline = Date().addingTimeInterval(110)
      while Date() < deadline {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard let projections = try? await rpc("session/projections", ["request": ["sessionId": sessionId]]),
          let asOfSeq = (projections as? [String: Any])?["asOfSeq"] as? Int, asOfSeq >= 0,
          let page = try? await rpc("session/page", [
            "request": [
              "address": ["kind": "session", "sessionId": sessionId],
              "throughSeq": asOfSeq,
              "maxMessages": 50,
            ]
          ]),
          let records = (page as? [String: Any])?["records"] as? [[String: Any]]
        else { continue }
        var texts: [String] = []
        var ended: [String: Any]?
        for record in records {
          guard let event = record["event"] as? [String: Any] else { continue }
          switch event["type"] as? String {
          case "assistant/message":
            let message = (event["data"] as? [String: Any])?["message"] as? [String: Any]
            let parts = message?["content"] as? [[String: Any]] ?? []
            let text = parts.filter { $0["type"] as? String == "text" }
              .compactMap { $0["text"] as? String }.joined()
            if !text.isEmpty { texts.append(text) }
          case "turn/end":
            ended = (event["data"] as? [String: Any])?["reason"] as? [String: Any]
          default:
            break
          }
        }
        if let ended {
          let reply = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
          if !reply.isEmpty {
            return reply.count > 8000 ? String(reply.prefix(8000)) + "\n……（回复过长，已截断，完整内容在 App 会话里）" : reply
          }
          if ended["kind"] as? String == "error" {
            return "dsh 这一轮出错了，打开 App 的会话看详情。"
          }
          return "dsh 没有返回文本，打开 App 的会话看详情。"
        }
      }
      return "问题已发送，dsh 还在处理。稍后打开 App 的会话看回复。"
    }
  }

  private struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }
}

@available(iOS 16.0, *)
struct VoiceInputIntent: AppIntent {
  static var title: LocalizedStringResource = "Voice Input"
  static var description = IntentDescription("Opens a new conversation and starts dictating.")
  static var openAppWhenRun = true

  @MainActor
  func perform() async throws -> some IntentResult {
    SystemEntries.send(["kind": "voice"])
    return .result()
  }
}

@available(iOS 16.0, *)
struct NewChatIntent: AppIntent {
  static var title: LocalizedStringResource = "New Conversation"
  static var description = IntentDescription("Opens a new conversation.")
  static var openAppWhenRun = true

  @MainActor
  func perform() async throws -> some IntentResult {
    SystemEntries.send(["kind": "new"])
    return .result()
  }
}

/// What Siri and the Shortcuts app offer without any setup. A free-text message can't be part
/// of a spoken phrase, so Siri asks for it after "Ask DSH Go" / "问 DSH Go".
@available(iOS 16.0, *)
struct DshShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: AskDshIntent(),
      phrases: [
        "Ask \(.applicationName)", "Ask \(.applicationName) something",
        "问 \(.applicationName)", "用 \(.applicationName) 提问",
      ],
      shortTitle: "问 dsh",
      systemImageName: "bubble.left")
    AppShortcut(
      intent: VoiceInputIntent(),
      phrases: ["Talk to \(.applicationName)", "Voice input in \(.applicationName)"],
      shortTitle: "Voice Input",
      systemImageName: "mic")
    AppShortcut(
      intent: NewChatIntent(),
      phrases: ["New conversation in \(.applicationName)"],
      shortTitle: "New Conversation",
      systemImageName: "square.and.pencil")
  }
}
