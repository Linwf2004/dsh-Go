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
//
// autodisable8: on device the session was created and the message sat in the
// inbox showing 未发送 with 本轮已中断 — admitted, never executed. The wire
// format was not wrong (login/create/prompt all match dsh_client, and the
// inbox item proves admission). What the shortcut never did, and every
// in-app send does: open session/follow for the session (chat watches with
// activate:true plus an interaction lease; automatic diagnostics watches
// before prompting; projections/page are explicitly non-activating reads),
// and count as a running local turn (Dart only reports listed/open
// sessions, so the lifecycle push said computePermission=denied for the
// whole shortcut turn). On top of that the background task's expiration
// handler was empty, so when the ~30s budget ran out mid-wait iOS killed
// the process instead of suspending it — engine dead, turn crash-closed
// (interrupted), prompt left in the inbox. This version: claims the turn,
// opens an activating follow and holds it for the turn, verifies delivery
// (queue rpcId / user message / turn start) with one idempotent re-prompt,
// ends the background task in its expiration handler, caps the wait at the
// remaining background budget, and logs every step as
// "[dsh-app] autodisable8 siri …" instead of swallowing poll errors.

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
    let budget = BackgroundBudget()
    await MainActor.run { budget.begin() }
    defer { Task { @MainActor in budget.end() } }
    let reply = await ShortcutAsk.ask(question, budget: budget)
    // Dialog (Siri speech) stays short; the returned value carries more.
    let spoken = reply.count > 600 ? String(reply.prefix(600)) + "……完整回复在快捷指令结果里。" : reply
    return .result(value: reply, dialog: "\(spoken)")
  }
}

/// The background-task budget for one shortcut run. The expiration handler
/// must end the task: an empty handler lets iOS kill the process (and the
/// in-process engine with it) when the budget runs out.
private final class BackgroundBudget: @unchecked Sendable {
  private let lock = NSLock()
  private var task = UIBackgroundTaskIdentifier.invalid
  private var expiredFlag = false

  var expired: Bool { lock.lock(); defer { lock.unlock() }; return expiredFlag }

  /// Main thread only.
  func begin() {
    task = UIApplication.shared.beginBackgroundTask(withName: "dsh.shortcut.ask") { [weak self] in
      self?.expire()
    }
    let remaining = UIApplication.shared.backgroundTimeRemaining
    ShortcutAsk.log("background task=\(task == .invalid ? "invalid" : "begun") remaining=\(remaining > 3600 ? "foreground" : "\(Int(remaining))s")")
  }

  private func expire() {
    lock.lock(); expiredFlag = true; lock.unlock()
    ShortcutAsk.log("background budget expired, ending task (turn keeps its inbox state)")
    end()
  }

  /// Main thread only (the expiration handler runs there too).
  func end() {
    lock.lock()
    let current = task
    task = .invalid
    lock.unlock()
    if current != .invalid { UIApplication.shared.endBackgroundTask(current) }
  }

  /// Seconds we may still wait: the 110s shortcut cap, or the remaining
  /// background budget minus a margin to return the result, whichever ends
  /// first. A foreground app reports an effectively infinite remainder.
  func waitSeconds() -> TimeInterval {
    let remaining = UIApplication.shared.backgroundTimeRemaining
    if remaining > 3600 { return 110 }
    return max(5, min(110, remaining - 3))
  }
}

/// Minimal client for the local engine's existing RPC. Login exchanges the
/// launch token for the dsh-auth cookie (GET /?token=…, 303), then unary
/// calls POST /api/<endpoint> with the client-request envelope — exactly the
/// Dart carrier's wire format, no new protocol.
private enum ShortcutAsk {
  static func log(_ line: String) {
    NSLog("[dsh-app] autodisable8 siri %@", line)
    EngineChannel.shared?.shortcutLog(line)
  }

  static func ask(_ question: String, budget: BackgroundBudget) async -> String {
    log("start questionChars=\(question.count)")
    // Wait briefly for a starting engine / Flutter registration, then give up
    // with a clear prompt rather than hanging the shortcut.
    var endpoint: (origin: String, token: String, workspace: String)?
    for attempt in 0..<20 {
      if let live = EngineChannel.shared?.shortcutEndpoint() {
        endpoint = live
        if attempt > 0 { log("endpoint ready after \(attempt)s") }
        break
      }
      try? await Task.sleep(nanoseconds: 1_000_000_000)
    }
    guard let endpoint else {
      log("no live endpoint after 20s (engine not running or app not registered)")
      return "dsh 引擎还没启动。先打开 DSH Go 启动本机引擎，再用快捷指令问我。"
    }
    if let lifecycle = EngineChannel.shared?.shortcutLifecycle() {
      log("lifecycle foreground=\(lifecycle.foreground) continued=\(lifecycle.continued)")
    }
    let client = Client(origin: endpoint.origin)
    // Count as a running local turn from before the prompt until the reply
    // settles, so the lifecycle push does not deny compute for this turn.
    EngineChannel.shared?.shortcutTurnRunning(true)
    defer { EngineChannel.shared?.shortcutTurnRunning(false) }
    do {
      try await client.login(token: endpoint.token)
      log("login ok")
      let created = try await client.rpc("session/create", ["request": ["cwd": endpoint.workspace]])
      guard let sessionId = (created as? [String: Any])?["sessionId"] as? String, !sessionId.isEmpty else {
        log("session/create returned no sessionId")
        return "dsh 没能新建会话，打开 App 看一下引擎状态。"
      }
      let preset = (created as? [String: Any])?["agentPreset"] as? String ?? "-"
      log("created session=\(sessionId.prefix(8)) preset=\(preset) cwd=workspace")
      // Wait until the session is readable before prompting into it
      // (diagnostics reads projections the same way). No model/workspace
      // selection is needed beyond cwd: the Host default preset/model apply,
      // as for an in-app new conversation with nothing picked.
      var ready = false
      for attempt in 0..<5 {
        if let projections = try? await client.rpc("session/projections", ["request": ["sessionId": sessionId]]),
          let map = projections as? [String: Any] {
          let values = map["values"] as? [String: Any] ?? [:]
          let next = (values["modelSelection"] as? [String: Any])?["next"] as? [String: Any]
          let model = [next?["provider"] as? String, next?["model"] as? String].compactMap { $0 }.joined(separator: "/")
          log("projections ready asOfSeq=\(map["asOfSeq"] ?? "?") model=\(model.isEmpty ? "host-default" : model)")
          ready = true
          break
        }
        log("projections not ready attempt=\(attempt + 1)")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
      }
      guard ready else {
        return "dsh 会话建好了但一直没就绪，打开 App 看一下引擎状态再问。"
      }
      // Activate like an in-app send does, and hold the follow for the turn.
      // Best effort: session/prompt resumes the session itself, so a failed
      // follow is logged, not fatal — delivery verification below decides.
      let follow = await client.openFollow(sessionId: sessionId)
      defer { follow?.close() }
      let requestId = UUID().uuidString.lowercased()
      try await client.prompt(sessionId: sessionId, requestId: requestId, question: question, token: endpoint.token)
      if let lifecycle = EngineChannel.shared?.shortcutLifecycle() {
        log("lifecycle after claim foreground=\(lifecycle.foreground) continued=\(lifecycle.continued)")
      }
      return await client.waitReply(sessionId: sessionId, requestId: requestId, question: question,
                                    token: endpoint.token, follow: follow, budget: budget)
    } catch let failure as Failure {
      log("failed code=\(failure.code) message=\(failure.message)")
      return "问 dsh 失败：\(failure.message)。确认引擎还在运行后重试。"
    } catch {
      log("failed error=\(error.localizedDescription)")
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
      else { throw Failure("引擎地址无效", code: "bad-origin") }
      let (_, response) = try await session.data(for: URLRequest(url: url))
      guard let http = response as? HTTPURLResponse, http.statusCode == 303,
        let header = http.value(forHTTPHeaderField: "Set-Cookie"),
        let match = header.range(of: #"dsh-auth-[A-Za-z0-9_-]+=[A-Za-z0-9_.-]+"#, options: .regularExpression)
      else { throw Failure("引擎登录失败", code: "login") }
      cookie = String(header[match])
    }

    /// One unary RPC; returns the `value` of an ok result. Failures carry
    /// the Host error code / HTTP status so callers can log and retry
    /// precisely instead of guessing.
    func rpc(_ endpoint: String, _ args: [String: Any]) async throws -> Any? {
      guard let url = URL(string: origin + "/api/" + endpoint), let cookie else {
        throw Failure("引擎未登录", code: "no-cookie")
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
      guard let http = response as? HTTPURLResponse else {
        throw Failure("引擎无响应", code: "no-response")
      }
      guard http.statusCode == 200 else {
        throw Failure("引擎返回 HTTP \(http.statusCode)", code: "http-\(http.statusCode)")
      }
      guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
        let result = envelope["result"] as? [String: Any]
      else { throw Failure("引擎响应无法解析", code: "bad-envelope") }
      if result["ok"] as? Bool == true { return result["value"] }
      let error = result["error"] as? [String: Any]
      throw Failure(error?["message"] as? String ?? "引擎拒绝了请求",
                    code: error?["code"] as? String ?? "rpc-error")
    }

    /// `session/prompt`, checking the `{accepted: true}` acknowledgement.
    /// One retry with the same requestId (idempotent on the Host, per
    /// dsh_client) after re-login, for a transport failure or a stale cookie.
    func prompt(sessionId: String, requestId: String, question: String, token: String) async throws {
      for attempt in 1...2 {
        do {
          let value = try await rpc("session/prompt", [
            "request": [
              "requestId": requestId,
              "sessionId": sessionId,
              "mode": "queue",
              "content": [["type": "text", "text": question]],
              "clientTimeZone": TimeZone.current.identifier,
            ]
          ])
          guard (value as? [String: Any])?["accepted"] as? Bool == true else {
            throw Failure("引擎没有确认接收问题", code: "not-accepted")
          }
          log("prompt accepted attempt=\(attempt) request=\(requestId.prefix(8))")
          return
        } catch let failure as Failure {
          log("prompt attempt=\(attempt) failed code=\(failure.code) message=\(failure.message)")
          if attempt == 2 { throw failure }
          try? await login(token: token)
          try? await Task.sleep(nanoseconds: 500_000_000)
        } catch {
          log("prompt attempt=\(attempt) transport error=\(error.localizedDescription)")
          if attempt == 2 { throw Failure("问题没能送到引擎（\(error.localizedDescription)）", code: "transport") }
          try? await login(token: token)
          try? await Task.sleep(nanoseconds: 500_000_000)
        }
      }
    }

    /// Opens the mux and an activating `session/follow` for the session,
    /// mirroring the auxiliary follow in session_activation.dart
    /// (activate:true, maxMessages:1) but held open for the turn like the
    /// diagnostics watch. Returns nil (logged) when it cannot be opened.
    func openFollow(sessionId: String) async -> Follow? {
      guard let cookie, var components = URLComponents(string: origin) else {
        log("follow skipped: no cookie/origin")
        return nil
      }
      components.scheme = components.scheme == "https" ? "wss" : "ws"
      components.path = "/api/remote.mux"
      guard let url = components.url else {
        log("follow skipped: bad mux url")
        return nil
      }
      var request = URLRequest(url: url)
      request.setValue(cookie, forHTTPHeaderField: "Cookie")
      let socket = session.webSocketTask(with: request)
      let follow = Follow(socket: socket, sessionId: sessionId)
      socket.resume()
      follow.startDraining()
      // $events first: its ready item opens the generation (mux.dart).
      guard await follow.sendOpen(endpoint: "$events", args: [:], streamId: follow.eventsId) else {
        log("follow failed: cannot open $events")
        follow.close()
        return nil
      }
      guard await follow.waitFor("ready", streamId: follow.eventsId, seconds: 5) else {
        log("follow failed: no $events ready (\(follow.failure ?? "timeout"))")
        follow.close()
        return nil
      }
      guard await follow.sendOpen(
        endpoint: "session/follow",
        args: ["request": [
          "address": ["kind": "session", "sessionId": sessionId],
          "activate": true,
          "maxMessages": 1,
        ]],
        streamId: follow.followId)
      else {
        log("follow failed: cannot open session/follow")
        follow.close()
        return nil
      }
      guard await follow.waitFor("snapshot", streamId: follow.followId, seconds: 5) else {
        log("follow failed: no snapshot (\(follow.failure ?? "timeout"))")
        follow.close()
        return nil
      }
      log("follow activate snapshot ok")
      return follow
    }

    /// Polls until the turn ends, verifying delivery first: the prompt must
    /// show up as a queue item with our rpcId, a user/message echo, or a
    /// turn/start. Queued-but-never-running (the reported 未发送 state) and
    /// not-delivered-at-all get one re-activation / idempotent re-prompt and
    /// then an explicit answer, never a blanket "还在处理".
    func waitReply(sessionId: String, requestId: String, question: String, token: String,
                   follow: Follow?, budget: BackgroundBudget) async -> String {
      let wait = await MainActor.run { budget.waitSeconds() }
      let deadline = Date().addingTimeInterval(wait)
      let promptedAt = Date()
      log("waiting reply budget=\(Int(wait))s follow=\(follow != nil)")
      var delivered = false
      var executing = false
      var reprompted = false
      var reactivated = false
      var turn: Int?
      var textsBySeq: [Int: String] = [:]
      var extraFollow: Follow?
      defer { extraFollow?.close() }
      var consecutiveErrors = 0
      var lastError = ""
      var pendingLogged = false
      var stateUnavailableLogged = false
      var lastStateLog = Date.distantPast
      while Date() < deadline {
        if budget.expired {
          log("wait cut by background expiry delivered=\(delivered) executing=\(executing)")
          return executing
            ? "问题已送进 dsh 并在处理，但后台时间到了。打开 App 的会话看回复。"
            : "后台时间到了，问题还没开始执行。打开 App 的会话，它会继续处理。"
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        do {
          // session/state is the delivery witness (active/running/queue);
          // if an older Host lacks it, page polling alone still works.
          var state: [String: Any]?
          do {
            state = try await rpc("session/state", ["request": ["sessionId": sessionId]]) as? [String: Any]
          } catch {
            if !stateUnavailableLogged {
              stateUnavailableLogged = true
              log("session/state unavailable: \(error.localizedDescription); page-only polling")
            }
          }
          let projections = try await rpc("session/projections", ["request": ["sessionId": sessionId]]) as? [String: Any]
          guard let asOfSeq = (projections?["asOfSeq"] as? NSNumber)?.intValue, asOfSeq >= 0 else {
            throw Failure("projections 无 asOfSeq", code: "bad-projections")
          }
          let page = try await rpc("session/page", [
            "request": [
              "address": ["kind": "session", "sessionId": sessionId],
              "throughSeq": asOfSeq,
              "maxMessages": 50,
            ]
          ]) as? [String: Any]
          let records = page?["records"] as? [[String: Any]] ?? []
          consecutiveErrors = 0

          let queue = state?["queue"] as? [[String: Any]] ?? []
          let queued = queue.contains { $0["rpcId"] as? String == requestId }
          let running = state?["running"] as? Bool ?? false
          let active = state?["active"] as? Bool ?? false
          let pending = state?["pendingInput"] as? [String] ?? []
          if !pending.isEmpty, !pendingLogged {
            pendingLogged = true
            log("pendingInput=\(pending.joined(separator: ",")) (approval/question may need the app)")
          }
          var ended: [String: Any]?
          for record in records {
            guard let event = record["event"] as? [String: Any],
              let data = event["data"] as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "user/message":
              if (data["source"] as? [String: Any])?["rpcId"] as? String == requestId, !delivered {
                delivered = true
                log("delivered: user/message echo")
              }
            case "turn/start":
              if turn == nil {
                turn = (data["turn"] as? NSNumber)?.intValue
                delivered = true
                executing = true
                log("delivered: turn/start turn=\(turn ?? -1)")
              }
            case "assistant/message":
              if let turn, (data["turn"] as? NSNumber)?.intValue == turn {
                let message = data["message"] as? [String: Any]
                let parts = message?["content"] as? [[String: Any]] ?? []
                let text = parts.filter { $0["type"] as? String == "text" }
                  .compactMap { $0["text"] as? String }.joined()
                if !text.isEmpty, let seq = (event["seq"] as? NSNumber)?.intValue {
                  textsBySeq[seq] = text
                }
              }
            case "turn/end":
              // Only our turn's end counts; a stray end with no start seen
              // is the interrupted/leftover shape, not our reply.
              if let turn, (data["turn"] as? NSNumber)?.intValue == turn {
                ended = data["reason"] as? [String: Any]
              }
            default:
              break
            }
          }
          if queued, !delivered {
            delivered = true
            log("delivered: in queue (not yet executing)")
          }
          if running, !executing {
            executing = true
            delivered = true
            log("executing: state.running")
          }
          if let ended {
            let kind = ended["kind"] as? String ?? "unknown"
            log("turn/end kind=\(kind) texts=\(textsBySeq.count)")
            let reply = textsBySeq.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty {
              return reply.count > 8000 ? String(reply.prefix(8000)) + "\n……（回复过长，已截断，完整内容在 App 会话里）" : reply
            }
            switch kind {
            case "error":
              let message = (ended["error"] as? [String: Any])?["message"] as? String
              return "dsh 这一轮出错了\(message.map { "：\($0)" } ?? "")，打开 App 的会话看详情。"
            case "interrupted":
              return "dsh 这一轮被中断了（引擎可能被系统回收），打开 App 的会话重新发送。"
            default:
              return "dsh 没有返回文本（\(kind)），打开 App 的会话看详情。"
            }
          }
          let waited = Date().timeIntervalSince(promptedAt)
          if Date().timeIntervalSince(lastStateLog) >= 10 {
            lastStateLog = Date()
            log("poll waited=\(Int(waited))s delivered=\(delivered) executing=\(executing) active=\(active) running=\(running) queued=\(queued) queue=\(queue.count) asOfSeq=\(asOfSeq)")
          }
          // Admitted but not executing: re-activate once (the follow may
          // have failed or the session gone cold), then say so plainly
          // instead of waiting out the whole budget.
          if delivered, !executing, waited > 8, !reactivated {
            reactivated = true
            log("queued but not executing after \(Int(waited))s active=\(active); re-activating follow")
            if follow == nil || follow?.isClosed == true {
              extraFollow = await openFollow(sessionId: sessionId)
              log("re-activate follow=\(extraFollow != nil)")
            }
          }
          if delivered, !executing, waited > 25 {
            log("still not executing after \(Int(waited))s active=\(active) running=\(running)")
            return "问题已投递到 dsh 会话，但引擎一直没开始执行（可能在后台被暂停）。打开 App 的会话，它会继续处理；日志里有 autodisable8 siri 记录。"
          }
          // Not delivered at all despite accepted: one idempotent re-prompt.
          if !delivered, waited > 10, !reprompted {
            reprompted = true
            log("not delivered after \(Int(waited))s; re-prompting same requestId")
            try await prompt(sessionId: sessionId, requestId: requestId, question: question, token: token)
          } else if !delivered, reprompted, waited > 22 {
            log("still not delivered after re-prompt waited=\(Int(waited))s")
            return "问题没能投递进 dsh 引擎执行（会话已建、消息未发送）。打开 App 看引擎状态后重试；日志里有 autodisable8 siri 记录。"
          }
        } catch let failure as Failure {
          consecutiveErrors += 1
          lastError = "\(failure.code) \(failure.message)"
          if consecutiveErrors == 1 || consecutiveErrors % 5 == 0 {
            log("poll error x\(consecutiveErrors) \(lastError)")
          }
          if failure.code == "http-401" { try? await login(token: token) }
          if consecutiveErrors >= 6 {
            log("poll giving up after \(consecutiveErrors) errors delivered=\(delivered) executing=\(executing)")
            return executing
              ? "问题已在 dsh 处理，但读取回复失败（\(lastError)）。打开 App 的会话看回复。"
              : "问 dsh 失败：读取会话状态连续出错（\(lastError)）。打开 App 看引擎状态后重试。"
          }
        } catch {
          consecutiveErrors += 1
          lastError = error.localizedDescription
          if consecutiveErrors == 1 || consecutiveErrors % 5 == 0 {
            log("poll transport error x\(consecutiveErrors) \(lastError)")
          }
          if consecutiveErrors >= 6 {
            return "问 dsh 失败：读取会话状态连续出错（\(lastError)）。打开 App 看引擎状态后重试。"
          }
        }
      }
      log("wait deadline delivered=\(delivered) executing=\(executing) pendingLogged=\(pendingLogged)")
      if executing {
        return pendingLogged
          ? "dsh 还在处理，可能在等你确认。打开 App 的会话看一下。"
          : "问题已发送，dsh 还在处理。稍后打开 App 的会话看回复。"
      }
      return delivered
        ? "问题已投递到 dsh 会话，但还没开始执行。打开 App 的会话，它会继续处理。"
        : "问题没能投递进 dsh 引擎执行。打开 App 看引擎状态后重试；日志里有 autodisable8 siri 记录。"
    }
  }

  /// One mux socket holding $events + the activating session/follow.
  /// Frames are drained and only the ready/snapshot milestones (and the
  /// first error) are recorded; reply text comes from session/page polling,
  /// so a dropped follow never loses the answer.
  private final class Follow: @unchecked Sendable {
    let eventsId = UUID().uuidString.lowercased()
    let followId = UUID().uuidString.lowercased()
    private let socket: URLSessionWebSocketTask
    private let sessionId: String
    private let lock = NSLock()
    private var seen: Set<String> = []
    private var failureText: String?
    private var closedFlag = false
    private var drain: Task<Void, Never>?

    init(socket: URLSessionWebSocketTask, sessionId: String) {
      self.socket = socket
      self.sessionId = sessionId
    }

    var failure: String? { lock.lock(); defer { lock.unlock() }; return failureText }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closedFlag }

    func startDraining() {
      drain = Task { [weak self] in
        while let self, !self.isClosed {
          do {
            let message = try await self.socket.receive()
            if case .string(let text) = message { self.record(text) }
          } catch {
            self.markClosed("receive: \(error.localizedDescription)")
            break
          }
        }
      }
    }

    private func record(_ text: String) {
      guard let data = text.data(using: .utf8),
        let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let streamId = frame["streamId"] as? String else { return }
      lock.lock(); defer { lock.unlock() }
      switch frame["type"] as? String {
      case "item":
        if let value = frame["value"] as? [String: Any], let kind = value["type"] as? String {
          seen.insert(streamId + ":" + kind)
        }
      case "error":
        let error = frame["error"] as? [String: Any]
        failureText = "\(error?["code"] as? String ?? "error") \(error?["message"] as? String ?? "")"
        seen.insert(streamId + ":error")
      case "end":
        seen.insert(streamId + ":end")
      default:
        break
      }
    }

    private func markClosed(_ reason: String) {
      lock.lock()
      if !closedFlag {
        closedFlag = true
        if failureText == nil { failureText = reason }
      }
      lock.unlock()
    }

    func sendOpen(endpoint: String, args: [String: Any], streamId: String) async -> Bool {
      let frame: [String: Any] = [
        "type": "open", "streamId": streamId, "endpoint": endpoint, "payload": ["args": args],
      ]
      guard let data = try? JSONSerialization.data(withJSONObject: frame),
        let text = String(data: data, encoding: .utf8) else { return false }
      do {
        try await socket.send(.string(text))
        return true
      } catch {
        markClosed("send \(endpoint): \(error.localizedDescription)")
        return false
      }
    }

    func waitFor(_ kind: String, streamId: String, seconds: TimeInterval) async -> Bool {
      let deadline = Date().addingTimeInterval(seconds)
      while Date() < deadline {
        lock.lock()
        let hit = seen.contains(streamId + ":" + kind)
        let failed = seen.contains(streamId + ":error") || closedFlag
        lock.unlock()
        if hit { return true }
        if failed { return false }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      return false
    }

    func close() {
      markClosed("closed by shortcut")
      drain?.cancel()
      socket.cancel(with: .normalClosure, reason: nil)
    }
  }

  private struct Failure: LocalizedError {
    let message: String
    let code: String
    init(_ message: String, code: String) { self.message = message; self.code = code }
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
