import Foundation

@main @MainActor
struct WebAlertTests {
  nonisolated static let source = "http://localhost:3000"
  static let body = #"{"message":"任务完成","sticky":true}"#
  static func main() async throws {
    for origin in [
      "https://foo.invalid/a", "http://foo.invalid", "https://user@foo.invalid",
      "https://foo.invalid?t=1", "https://foo.invalid:65536", "*", "null", "file:///",
    ] {
      precondition(WebAlerts.origin(origin) == nil, origin)
    }
    precondition(WebAlerts.origin(" https://Example.COM:443/ ") == "https://example.com")
    precondition(WebAlerts.origin(source) == source)
    let web = WebAlerts(defaults: nil)
    var messages = [String]()
    var destination: URL?
    web.deliver = { message, sticky, page in
      messages.append(sticky ? message : "flash: " + message)
      destination = page
    }

    func check(
      _ body: String, host: String = "127.0.0.1:17321", path: String = "/v1/notify",
      origin: String = source, type: String = "application/json", extra: String = "",
      size: Int? = nil
    ) -> Int? {
      let header =
        "POST \(path) HTTP/1.1\r\nHost: \(host)\r\nOrigin: \(origin)\r\n"
        + "Content-Type: \(type)\r\nContent-Length: \(size ?? body.utf8.count)\r\n\(extra)\r\n"
      return web.handle(Data((header + body).utf8), origin: source)
    }
    precondition(check(body, origin: "https://other.invalid") == 403)
    precondition(check(body, host: "example.com:17321") == 403)
    precondition(check(body, path: "/") == 404)
    precondition(check(body, type: "text/plain") == 415)
    precondition(check(body, extra: "Origin: \(source)\r\n") == 400)
    precondition(check(body, extra: "Transfer-Encoding: chunked\r\n") == 400)
    precondition(check(body, size: 4097) == 413)
    precondition(check(body, size: 256) == nil)
    precondition(check(#"{"message":"  "}"#) == 400)
    precondition(check(#"{"message":"line\nline"}"#) == 400)
    precondition(check(#"{"message":"ok","sticky":1}"#) == 400)
    for bad in ["https://other.invalid/", "http://localhost:3000.other.invalid/",
                "http://localhost:3000@other.invalid/", "file:///tmp/x", "javascript:alert(1)",
                "//other.invalid/x", "http://localhost:3001/"] {
      precondition(check(#"{"message":"ok","url":"\#(bad)"}"#) == 403)
    }
    precondition(WebAlerts.page(nil, origin: source)?.absoluteString == source + "/")
    let sample = source + "/reports/view?item=6#summary"
    precondition(WebAlerts.page(sample, origin: source)?.absoluteString == sample)
    precondition(messages.isEmpty)
    let notice = #"{"message":"  正常  ","url":"\#(sample)"}"#
    precondition(check(notice, type: "application/json; charset=utf-8") == 204)
    precondition(check(body) == 429)
    precondition(messages == ["flash: 正常"] && destination?.absoluteString == sample)
    print("Web alert request checks passed")
    if CommandLine.arguments.contains("--http") { try await http() }
  }

  private static func http() async throws {
    let web = WebAlerts(defaults: nil)
    web.source = source
    var received = ""
    web.deliver = { message, sticky, _ in received = sticky ? message : "" }
    web.start()
    defer { web.stop() }
    for _ in 0..<50 where web.status == "正在启动…" {
      try await Task.sleep(for: .milliseconds(50))
    }
    guard web.status == "监听中" else {
      print(web.status)
      exit(1)
    }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    func check(_ expected: Int, _ origin: String?, _ body: String?) async throws {
      var request = URLRequest(url: URL(string: WebAlerts.endpoint)!, timeoutInterval: 4)
      request.httpMethod = body == nil ? "OPTIONS" : "POST"
      request.setValue(origin, forHTTPHeaderField: "Origin")
      if body == nil {
        request.setValue("POST", forHTTPHeaderField: "Access-Control-Request-Method")
        request.setValue("content-type", forHTTPHeaderField: "Access-Control-Request-Headers")
        request.setValue("true", forHTTPHeaderField: "Access-Control-Request-Private-Network")
      } else {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.map { Data($0.utf8) }
      }
      let (_, response) = try await session.data(for: request)
      let http = response as! HTTPURLResponse
      precondition(http.statusCode == expected, "Unexpected HTTP \(http.statusCode)")
      precondition(
        http.value(forHTTPHeaderField: "Access-Control-Allow-Origin")
          == (expected == 403 ? nil : source))
      if expected == 204 && body == nil {
        precondition(http.value(forHTTPHeaderField: "Access-Control-Allow-Methods") == "POST")
        precondition(
          http.value(forHTTPHeaderField: "Access-Control-Allow-Headers") == "Content-Type")
        precondition(
          http.value(forHTTPHeaderField: "Access-Control-Allow-Private-Network") == "true")
      }
    }
    try await check(204, source, nil)
    try await check(403, "https://other.invalid", nil)
    try await check(403, "https://other.invalid", body)
    try await check(403, nil, body)
    try await check(400, source, "{}")
    precondition(received.isEmpty)
    try await check(204, source, body)
    try await check(429, source, body)
    precondition(received == "任务完成")
    try await Task.sleep(for: .milliseconds(1100))
    try await check(204, source, #"{"message":"恢复"}"#)
    precondition(received.isEmpty)
    print("Web alert loopback HTTP checks passed")
  }
}
