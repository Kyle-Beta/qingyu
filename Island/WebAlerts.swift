import Carbon
import Network
import SwiftUI

@MainActor
final class WebAlerts: ObservableObject {
  private static let port: NWEndpoint.Port = 17321
  private static let address = "127.0.0.1:\(port.rawValue)"
  static let endpoint = "http://\(address)/v1/notify"
  private static let maxHeader = 8192
  private static let maxBody = 4096
  private let defaults: UserDefaults?
  @Published var source: String
  @Published private(set) var status = "已关闭"
  @Published private(set) var listener: NWListener?
  private var clients: [ObjectIdentifier: NWConnection] = [:]
  private var lastDelivery: TimeInterval = -.infinity
  var deliver: (String, Bool, URL?) -> Void = { _, _, _ in }

  nonisolated static var chromeTarget: NSAppleEventDescriptor {
    NSAppleEventDescriptor(bundleIdentifier: "com.google.Chrome")
  }
  nonisolated static func chromeAllowed(prompt: Bool) -> Bool {
    chromePermission(prompt: prompt) == noErr
  }
  nonisolated static func chromePermission(prompt: Bool) -> OSStatus? {
    guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty
    else { return nil }
    return AEDeterminePermissionToAutomateTarget(chromeTarget.aeDesc, typeWildCard, typeWildCard, prompt)
  }

  static func page(_ raw: String?, origin: String) -> URL? {
    let value = raw ?? origin + "/"
    guard value.utf8.count <= 3072, value.hasPrefix(origin + "/"),
      !value.contains("\\"), value.rangeOfCharacter(from: .controlCharacters) == nil,
      let parts = URLComponents(string: value), parts.user == nil, parts.password == nil,
      let url = parts.url, url.absoluteString.hasPrefix(origin + "/") else { return nil }
    return url
  }

  init(defaults: UserDefaults? = .standard) {
    self.defaults = defaults
    source = defaults?.string(forKey: "webAlertOrigin") ?? ""
  }

  static func origin(_ input: String) -> String? {
    guard let url = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
      let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
      !host.isEmpty, host.range(of: #"^[a-z0-9.-]+\z"#, options: .regularExpression) != nil,
      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
      ["", "/"].contains(url.path), (1...65535).contains(url.port ?? 1),
      scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1"].contains(host))
    else { return nil }
    let port = url.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
    return "\(scheme)://\(host)\(port)"
  }

  func resetSource() {
    stop()
    source = ""
    defaults?.removeObject(forKey: "webAlertOrigin")
  }

  func stop() {
    listener?.cancel()
    listener = nil
    for client in clients.values { client.cancel() }
    clients.removeAll()
    status = "已关闭"
    defaults?.set(false, forKey: "webAlertsEnabled")
  }

  func start() {
    guard listener == nil else { return }
    guard let origin = Self.origin(source) else {
      status = "请输入 HTTPS 来源或本机 HTTP 来源，不含路径"
      return
    }
    source = origin
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: Self.port)
    do {
      let server = try NWListener(using: parameters)
      listener = server
      status = "正在启动…"
      server.stateUpdateHandler = { [weak self, weak server] state in
        MainActor.assumeIsolated {
          guard let self, let server, self.listener === server else { return }
          switch state {
          case .ready:
            self.status = "监听中"
            self.defaults?.set(origin, forKey: "webAlertOrigin")
            self.defaults?.set(true, forKey: "webAlertsEnabled")
          case .failed(let error), .waiting(let error):
            self.stop()
            self.status = "启动失败 · \(error.localizedDescription)"
          default: break
          }
        }
      }
      server.newConnectionHandler = { [weak self, weak server] client in
        MainActor.assumeIsolated {
          guard let self, let server, self.listener === server, self.clients.count < 16 else {
            client.cancel()
            return
          }
          self.clients[ObjectIdentifier(client)] = client
          client.start(queue: .main)
          self.read(client, Data(), origin)
          DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak client] in
            if let client { self?.close(client) }
          }
        }
      }
      server.start(queue: .main)
    } catch { status = error.localizedDescription }
  }

  private func close(_ client: NWConnection) {
    clients.removeValue(forKey: ObjectIdentifier(client))
    client.cancel()
  }

  private func read(_ client: NWConnection, _ buffer: Data, _ origin: String) {
    let limit = Self.maxHeader + 4 + Self.maxBody
    client.receive(minimumIncompleteLength: 1, maximumLength: limit - buffer.count) {
      [weak self] chunk, _, ended, error in
      MainActor.assumeIsolated {
        guard let self, self.clients[ObjectIdentifier(client)] != nil else { return }
        guard let chunk, !chunk.isEmpty, error == nil else {
          self.close(client)
          return
        }
        let data = buffer + chunk
        if let code = self.handle(data, origin: origin) {
          var headers = [
            "HTTP/1.1 \(code) \(code == 204 ? "No Content" : "Error")",
            "Cache-Control: no-store", "Connection: close",
          ]
          if code != 403 {
            headers += [
              "Access-Control-Allow-Origin: \(origin)", "Access-Control-Allow-Methods: POST",
              "Access-Control-Allow-Headers: Content-Type",
              "Access-Control-Allow-Private-Network: true",
            ]
          }
          if code != 204 { headers.append("Content-Length: 0") }
          let response = headers.joined(separator: "\r\n") + "\r\n\r\n"
          client.send(
            content: Data(response.utf8),
            completion: .contentProcessed { _ in
              DispatchQueue.main.async { self.close(client) }
            })
        } else if ended || data.count >= limit {
          self.close(client)
        } else {
          self.read(client, data, origin)
        }
      }
    }
  }

  // One bounded HTTP/1.1 request per connection. nil means more bytes are needed.
  func handle(_ data: Data, origin: String) -> Int? {
    guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
      return data.count > Self.maxHeader + 3 ? 413 : nil
    }
    guard boundary.lowerBound <= Self.maxHeader,
      let head = String(data: data[..<boundary.lowerBound], encoding: .ascii)
    else { return 400 }
    let lines = head.components(separatedBy: "\r\n")
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { return 400 }
      let key = line[..<colon].lowercased()
      guard headers[key] == nil, !key.isEmpty, !key.contains(" ") else { return 400 }
      headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    guard headers["host"] == Self.address, headers["origin"] == origin else { return 403 }
    guard headers["transfer-encoding"] == nil else { return 400 }
    if lines.first == "OPTIONS /v1/notify HTTP/1.1" {
      return headers["access-control-request-method"] == "POST" ? 204 : 405
    }
    guard lines.first == "POST /v1/notify HTTP/1.1" else { return 404 }
    guard
      headers["content-type"]?.lowercased().components(separatedBy: ";").first == "application/json"
    else { return 415 }
    guard let raw = headers["content-length"], let size = Int(raw), size > 0 else { return 400 }
    guard size <= Self.maxBody else { return 413 }
    let body = data[boundary.upperBound...]
    guard body.count >= size else { return nil }
    struct Alert: Decodable {
      let message: String
      let sticky: Bool?
      let url: String?
    }
    guard body.count == size, let alert = try? JSONDecoder().decode(Alert.self, from: body) else {
      return 400
    }
    let message = alert.message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (1...120).contains(message.count),
      message.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    else { return 400 }
    guard let page = Self.page(alert.url, origin: origin) else { return 403 }
    let now = ProcessInfo.processInfo.systemUptime
    guard now - lastDelivery >= 1 else { return 429 }
    lastDelivery = now
    deliver(message, alert.sticky ?? false, page)
    return 204
  }
}

struct WebAlertSettings: View {
  @ObservedObject var alerts: WebAlerts
  @State private var copied = false
  @State private var chromeStatus = ""
  var body: some View {
    Section("本机网页提醒") {
      TextField("允许来源", text: $alerts.source, prompt: Text(verbatim: "https://example.com"))
        .disabled(alerts.listener != nil)
      Toggle(
        "启用网页提醒",
        isOn: Binding(
          get: { alerts.listener != nil },
          set: {
            if $0 { alerts.start() } else { alerts.stop() }
          }))
      Text(alerts.status).foregroundStyle(.secondary)
      Text(WebAlerts.endpoint).textSelection(.enabled).font(.system(.caption, design: .monospaced))
      Button(copied ? "已复制调用示例" : "复制网页调用示例") {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(
          """
          fetch("\(WebAlerts.endpoint)", {
            method: "POST",
            headers: {"Content-Type": "application/json"},
            body: JSON.stringify({message: "任务已完成", sticky: false, url: location.href})
          }).then(r => { if (!r.ok) throw Error("HTTP " + r.status) })
          """, forType: .string)
      }.task(id: copied) {
        guard copied else { return }
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        copied = false
      }
    }
    Section {
      Button("定位已打开的 Chrome 标签页…") {
        Task {
          let allowed = await Task.detached { WebAlerts.chromeAllowed(prompt: true) }.value
          chromeStatus = allowed
          ? "已允许定位现有标签" : "请打开 Chrome 并允许自动化，否则用默认浏览器打开"
        }
      }
      if !chromeStatus.isEmpty { Text(chromeStatus).font(.caption) }
      Text(
        "填写可信网页的 location.origin，例如 http://localhost:3000。示例会发送当前网址，点击提醒即可返回。请勿发送含密钥的网址。默认使用系统浏览器，授权后优先定位 Chrome 标签。"
      )
      .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }
}
