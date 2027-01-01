import Foundation

/// The gateway apps and agents talk to, between them and the engine: a real Gateway on this Mac, with stand-ins for
/// the engine (`FakeEngine`) and for the app's side (`FakeHost`).
enum GatewayTests {
    static let all: [Test] = [
        Test(name: "gateway forwards a request and the engine's answer unchanged") {
            let engine = try FakeEngine(.reply(200, #"{"id":"one","choices":[]}"#))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest(json: ["model": "local", "messages": [["role": "user", "content": "hi"]]],
                                                   headers: ["X-Agent": "test"], host: "localhost:\(gateway.port)"), to: gateway.port)
            try expectEqual(reply.status, 200, "status")
            try expectEqual(reply.text, #"{"id":"one","choices":[]}"#, "body")
            let seen = try first(engine.requests)
            try expectEqual(seen.method, "POST", "method")
            try expectEqual(seen.target, "/v1/chat/completions", "path")
            try expectEqual(seen.header("Host"), "127.0.0.1:\(engine.port)", "the engine is asked as itself")
            try expectEqual(seen.header("X-Agent"), "test", "the app's own headers")
            try expectEqual(seen.header("Content-Length"), String(seen.body.count), "length")
            try expectEqual(seen.modelName, "local", "model")
        },

        Test(name: "gateway passes a streamed answer on as it comes") {
            let engine = try FakeEngine(.stream(["data: one\n\n", "data: two\n\n", "data: three\n\n", "data: [DONE]\n\n"], gap: 0.3))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest(json: ["model": "local", "stream": true]), to: gateway.port)
            try expectEqual(reply.status, 200, "status")
            try expectEqual(reply.text, "data: one\n\ndata: two\n\ndata: three\n\ndata: [DONE]\n\n", "body")
            // The first piece reaches the app long before the last is written.
            try expect(reply.arrivals.count >= 3, "pieces arrived separately: \(reply.arrivals)")
            try expect((reply.arrivals.last ?? 0) - (reply.arrivals.first ?? 0) > 0.6, "pieces spread out: \(reply.arrivals)")
            try expectEqual(gateway.sentBytes, UInt64(reply.head.utf8.count + 4 + reply.body.count), "bytes counted")
        },

        Test(name: "gateway answers GET /v1/models itself") {
            let engine = try FakeEngine(.reply(200, "{}"))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            host.models = Data(#"{"object":"list","data":[{"id":"local"}]}"#.utf8)
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest("GET", "/v1/models"), to: gateway.port)
            try expectEqual(reply.status, 200, "status")
            try expectEqual(reply.text, #"{"object":"list","data":[{"id":"local"}]}"#, "list")
            try expect(engine.requests.isEmpty, "the engine wasn't asked")
        },

        Test(name: "gateway reads a large body only from an app with the API key") {
            let engine = try FakeEngine(.reply(200, "{}"))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            host.key = "secret"
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let large = ["model": "local", "messages": [["role": "user", "content": String(repeating: "x", count: 100_000)]]] as [String: Any]
            let refused = try await send(httpRequest(json: large), to: gateway.port)
            try expectEqual(refused.status, 401, "without the key")
            try expectEqual(refused.errorType, "authentication_error", "error type")
            try expect(engine.requests.isEmpty, "nothing reached the engine")
            let bearer = try await send(httpRequest(json: large, headers: ["Authorization": "Bearer secret"]), to: gateway.port)
            try expectEqual(bearer.status, 200, "with Authorization: Bearer")
            let anthropic = try await send(httpRequest(json: large, headers: ["x-api-key": "secret"]), to: gateway.port)
            try expectEqual(anthropic.status, 200, "with x-api-key")
            try expectEqual(engine.requests.count, 2, "both reached the engine")
            try expect(engine.requests.allSatisfy { $0.body.count > 100_000 }, "with their whole bodies")
            let wrong = try await send(httpRequest(json: large, headers: ["Authorization": "Bearer nope"]), to: gateway.port)
            try expectEqual(wrong.status, 401, "with a wrong key")
        },

        Test(name: "gateway leaves a small request without the key to the engine") {
            let engine = try FakeEngine(.reply(401, #"{"error":{"type":"authentication_error"}}"#))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            host.key = "secret"
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest(json: ["model": "local"]), to: gateway.port)
            try expectEqual(reply.status, 401, "the engine's own answer")
            try expectEqual(engine.requests.count, 1, "the engine judged it")
        },

        Test(name: "gateway refuses a request naming a site that isn't this Mac") {
            let engine = try FakeEngine(.reply(200, "{}"))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest(json: ["model": "local"], host: "127.0.0.1.example.com"), to: gateway.port)
            try expectEqual(reply.status, 403, "status")
            try expect(engine.requests.isEmpty, "nothing reached the engine")
            let allowed = try await send(httpRequest(json: ["model": "local"], host: "[::1]:\(gateway.port)"), to: gateway.port)
            try expectEqual(allowed.status, 200, "this Mac's own address")
        },

        Test(name: "gateway loads the model a request names, after the request in progress") {
            let first = try FakeEngine(.stream(["data: a\n\n", "data: b\n\n", "data: c\n\n"], gap: 0.25))
            let second = try FakeEngine(.reply(200, #"{"model":"other"}"#))
            defer { first.stop(); second.stop() }
            let host = FakeHost()
            host.engineAddress = first.port
            host.loadPort = second.port
            host.loadID = "other-id"
            host.routes["other"] = .load(testModel("Other"))
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let port = gateway.port
            async let running = send(httpRequest(json: ["model": "local", "stream": true]), to: port)
            try await Task.sleep(nanoseconds: 150_000_000)
            async let switching = send(httpRequest(json: ["model": "other"]), to: port)
            try await Task.sleep(nanoseconds: 150_000_000)
            // Arrives while the switch waits: it goes to the model the switch leaves loaded.
            async let waiting = send(httpRequest(json: ["model": "local"]), to: port)
            let (a, b, c) = try await (running, switching, waiting)
            try expectEqual(a.text, "data: a\n\ndata: b\n\ndata: c\n\n", "the request in progress finished whole")
            try expectEqual(b.status, 200, "the switching request")
            try expectEqual(c.status, 200, "the waiting request")
            try expectEqual(host.loads, ["Other"], "loaded once")
            try expectEqual(first.requests.count, 1, "the first engine answered only the first request")
            try expectEqual(second.requests.count, 2, "the new one answered both others")
            try expectEqual(second.requests.compactMap(\.modelName).sorted(), ["local", "other-id"], "the switching request names the new model")
        },

        Test(name: "gateway renames the model for an engine that answers only to its own") {
            let engine = try FakeEngine(.reply(200, "{}"))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            host.routes["gpt-4o"] = .rename("served-id")
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest(json: ["model": "gpt-4o", "messages": []]), to: gateway.port)
            try expectEqual(reply.status, 200, "status; \(reply.text)")
            try expectEqual(try first(engine.requests).modelName, "served-id", "model")
        },

        Test(name: "gateway says so when no model is loaded") {
            let host = FakeHost()
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest(json: ["model": "local"]), to: gateway.port)
            try expectEqual(reply.status, 503, "status")
            try expectEqual(reply.errorType, "no_model_loaded", "error")
            try expect(reply.head.contains("Retry-After: 30"), "asks the app to try again later")
        },

        Test(name: "gateway sends a request the engine dropped to the restarted engine") {
            let crashed = try FakeEngine(.drop)
            let restarted = try FakeEngine(.reply(200, #"{"answer":"from the new engine"}"#))
            defer { crashed.stop(); restarted.stop() }
            let host = FakeHost()
            host.engineAddress = crashed.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let body = ["model": "local", "messages": [["role": "user", "content": "keep going"]]] as [String: Any]
            async let reply = send(httpRequest(json: body), to: gateway.port)
            try await Task.sleep(nanoseconds: 100_000_000)
            host.restart(to: restarted, after: 0.4)
            let answer = try await reply
            try expectEqual(answer.status, 200, "status; \(answer.text)")
            try expectEqual(answer.text, #"{"answer":"from the new engine"}"#, "the new engine's answer")
            try expectEqual(crashed.requests.count, 1, "the old engine got it once")
            try expectEqual(try first(restarted.requests).body, try first(crashed.requests).body, "the same request went again")
        },

        Test(name: "gateway waits for the restart when the engine can't be reached") {
            let restarted = try FakeEngine(.reply(200, #"{"ok":true}"#))
            defer { restarted.stop() }
            let host = FakeHost()
            host.engineAddress = try unusedPort()
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            // The engine is gone and the app hasn't noticed yet: the restart begins after the request found it gone.
            async let reply = send(httpRequest(json: ["model": "local"]), to: gateway.port)
            try await Task.sleep(nanoseconds: 100_000_000)
            host.restart(to: restarted, after: 0.3)
            try expectEqual(try await reply.status, 200, "status")
            try expectEqual(restarted.requests.count, 1, "answered by the new engine")
        },

        Test(name: "gateway holds new requests while the engine restarts") {
            let restarted = try FakeEngine(.reply(200, #"{"ok":true}"#))
            defer { restarted.stop() }
            let host = FakeHost()
            host.engineAddress = nil
            host.restart(to: restarted, after: 0.6)
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let started = Date()
            let reply = try await send(httpRequest(json: ["model": "local"]), to: gateway.port)
            try expectEqual(reply.status, 200, "answered, not told no model is loaded; \(reply.text)")
            try expect(Date().timeIntervalSince(started) >= 0.5, "it waited for the restart")
            try expectEqual(host.restartAsked, 0, "it never reached the old engine")
        },

        Test(name: "gateway doesn't send a request again once part of the answer went out") {
            let crashed = try FakeEngine(.partial("data: half"))
            let restarted = try FakeEngine(.reply(200, "{}"))
            defer { crashed.stop(); restarted.stop() }
            let host = FakeHost()
            host.engineAddress = crashed.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            async let sent = send(httpRequest(json: ["model": "local", "stream": true]), to: gateway.port)
            try await Task.sleep(nanoseconds: 50_000_000)
            host.restart(to: restarted, after: 0.2)
            let reply = try await sent
            try expectEqual(reply.text, "data: half", "the app has what was sent")
            try expect(restarted.requests.isEmpty, "the new engine wasn't asked: the app saw an answer begin")
        },

        Test(name: "gateway doesn't send again a request whose body came in chunks") {
            let crashed = try FakeEngine(.drop)
            let restarted = try FakeEngine(.reply(200, "{}"))
            defer { crashed.stop(); restarted.stop() }
            let host = FakeHost()
            host.engineAddress = crashed.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let raw = httpRequest(body: Data(), headers: ["Transfer-Encoding": "chunked"]) + Data("5\r\nhello\r\n0\r\n\r\n".utf8)
            async let sent = send(raw, to: gateway.port, timeout: 5)
            try await Task.sleep(nanoseconds: 50_000_000)
            host.restart(to: restarted, after: 0.2)
            let reply = try await sent
            try expectEqual(reply.status, 0, "no answer")
            try expect(restarted.requests.isEmpty, "its body was passed on as it came, so it can't go again")
        },

        Test(name: "gateway says the engine didn't answer when nothing restarts it") {
            let host = FakeHost()
            host.engineAddress = try unusedPort()
            host.restartGrace = 0.3
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let reply = try await send(httpRequest(json: ["model": "local"]), to: gateway.port)
            try expectEqual(reply.status, 502, "status")
            try expectEqual(reply.errorType, "engine_unavailable", "error")
        },

        Test(name: "gateway stops the engine's work when the app goes away") {
            let engine = try FakeEngine(.hang)
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            _ = try await send(httpRequest(json: ["model": "local", "stream": true]), to: gateway.port, leaveAfter: 0.3)
            try await waitFor("the engine's connection to close", seconds: 3) { engine.closedByGateway == 1 }
            try await waitFor("the request to stop counting", seconds: 3) { gateway.activeRequests == 0 }
        },

        Test(name: "gateway sets the thinking level Home chose") {
            let engine = try FakeEngine(.reply(200, "{}"))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            host.thinkingLevel = Thinking.off
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            _ = try await send(httpRequest(json: ["model": "local", "reasoning_effort": "high",
                                                   "chat_template_kwargs": ["enable_thinking": true]]), to: gateway.port)
            _ = try await send(httpRequest("POST", "/v1/messages", json: ["model": "local", "max_tokens": 10]), to: gateway.port)
            let chat = try json(try first(engine.requests).body)
            try expectEqual(chat["reasoning_effort"] as? String, "none", "chat completions effort")
            try expect((chat["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] == nil, "the app's own switch is gone")
            let messages = try json(engine.requests[1].body)
            try expectEqual((messages["thinking"] as? [String: Any])?["type"] as? String, "disabled", "messages thinking")
            // The model reads the tools in the request, so the engine gets them as the agent wrote them.
            let body = #"{"model":"local","tools":\#(JSONTextTests.tools),"reasoning_effort":"high","stream":false}"#
            _ = try await send(httpRequest(body: Data(body.utf8)), to: gateway.port)
            try expectEqual(JSONTextTests.text(engine.requests[2].body), body.replacingOccurrences(of: #""high""#, with: #""none""#), "the rest as it came")
        },
    ]
}

func first<T>(_ items: [T], file: StaticString = #fileID, line: UInt = #line) throws -> T {
    guard let item = items.first else { throw TestFailure(description: "\(file):\(line): nothing there") }
    return item
}

func json(_ data: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw TestFailure(description: "not a JSON object: \(String(decoding: data, as: UTF8.self))")
    }
    return object
}
