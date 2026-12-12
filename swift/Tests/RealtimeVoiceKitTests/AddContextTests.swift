// AddContextTests: context added without asking for a reply, with images. Same tests as Kotlin
// `AddContextTest` and the addContext tests in web `controller.test.ts`.

import Foundation
import Testing
@testable import RealtimeVoiceKit

struct AddContextTests {

    private final class Tokens: EphemeralTokenProvider {
        func ephemeralToken() async throws -> String { "ek_test" }
    }

    private final class Sent {
        var events: [[String: Any]] = []
        var types: [String] { events.map { $0["type"] as? String ?? "?" } }
        var contexts: [String] {
            events.compactMap { event in
                guard event["type"] as? String == "conversation.item.create",
                      let item = event["item"] as? [String: Any], item["type"] as? String == "message",
                      let content = item["content"] as? [[String: Any]] else { return nil }
                return content.first?["text"] as? String
            }
        }
    }

    private func controller() -> (VoiceController, Sent) {
        let controller = VoiceController(config: VoiceConfig(instructions: "agent", toolTimeoutMs: 0), tokenProvider: Tokens())
        let sent = Sent()
        controller.outgoingEventSinkForTesting = { sent.events.append($0) }
        return (controller, sent)
    }

    @Test func itAddsOneUserMessageAndAsksForNoReply() throws {
        let (controller, sent) = controller()
        controller.markConnectionReadyForTesting()
        controller.addContext("Gate 4 is closed for repairs.")
        #expect(sent.events.count == 1)
        let event = try #require(sent.events.first)
        #expect(event["type"] as? String == "conversation.item.create")
        let item = try #require(event["item"] as? [String: Any])
        #expect(item["type"] as? String == "message")
        #expect(item["role"] as? String == "user")
        let content = try #require(item["content"] as? [[String: Any]])
        #expect(content.count == 1)
        #expect(content.first?["type"] as? String == "input_text")
        #expect(content.first?["text"] as? String == "Gate 4 is closed for repairs.")
    }

    @Test func itAttachesImagesAfterTheTextInOrder() throws {
        let (controller, sent) = controller()
        controller.markConnectionReadyForTesting()
        controller.addContext("Photo 2 is on screen.", images: ["data:image/jpeg;base64,AAA", "data:image/jpeg;base64,BBB"])
        #expect(sent.types == ["conversation.item.create"])
        let item = try #require(sent.events.first?["item"] as? [String: Any])
        let content = try #require(item["content"] as? [[String: Any]])
        #expect(content.map { $0["type"] as? String } == ["input_text", "input_image", "input_image"])
        #expect(content[0]["text"] as? String == "Photo 2 is on screen.")
        #expect(content[1]["image_url"] as? String == "data:image/jpeg;base64,AAA")
        #expect(content[2]["image_url"] as? String == "data:image/jpeg;base64,BBB")
    }

    @Test func imagesWaitWithTheirTextBeforeReady() throws {
        let (controller, sent) = controller()
        controller.addContext("A", images: ["data:image/jpeg;base64,AAA"])
        #expect(sent.events.isEmpty)
        controller.markConnectionReadyForTesting()
        #expect(sent.contexts == ["A"])
        let item = try #require(sent.events.first?["item"] as? [String: Any])
        let content = try #require(item["content"] as? [[String: Any]])
        #expect(content.last?["image_url"] as? String == "data:image/jpeg;base64,AAA")
    }

    @Test func itGoesAtOnceWhileAResponseRuns() {
        let (controller, sent) = controller()
        controller.markConnectionReadyForTesting()
        controller.injectIncomingEventForTesting(["type": "response.created", "response": ["id": "r1"]])
        controller.addContext("NOTE")
        #expect(sent.types == ["conversation.item.create"])
        #expect(sent.contexts == ["NOTE"])
    }

    @Test func itGoesAtOnceWhileAToolCallIsUnanswered() {
        let (controller, sent) = controller()
        controller.markConnectionReadyForTesting()
        controller.injectIncomingEventForTesting(["type": "response.created", "response": ["id": "r1"]])
        controller.injectIncomingEventForTesting(["type": "response.function_call_arguments.done",
                                                  "call_id": "c1", "name": "lookup", "arguments": "{}"])
        controller.injectIncomingEventForTesting(["type": "response.done", "response": ["id": "r1"]])
        controller.addContext("NOTE")
        #expect(sent.types == ["conversation.item.create"])
        #expect(sent.contexts == ["NOTE"])
    }

    @Test func beforeReadyItWaitsThenGoesInOrderAheadOfAnnouncements() {
        let (controller, sent) = controller()
        controller.addContext("A")
        controller.instruct("ALERT")
        controller.addContext("B")
        #expect(sent.events.isEmpty)
        controller.reconnectForTesting()   // the channel becomes ready
        #expect(sent.contexts == ["A", "B"])
        #expect(sent.types == ["conversation.item.create", "conversation.item.create", "response.create"])
    }

    @Test func aReconnectKeepsContextStillWaiting() {
        let (controller, sent) = controller()
        controller.markConnectionReadyForTesting()
        controller.markChannelClosedForTesting()
        controller.addContext("NOTE")
        #expect(sent.events.isEmpty)
        controller.reconnectForTesting()
        #expect(sent.contexts == ["NOTE"])
        #expect(!sent.types.contains("response.create"))
    }

    @Test func aShutdownDropsContextStillWaiting() {
        let (controller, sent) = controller()
        controller.addContext("NOTE")
        controller.shutdown()
        controller.markConnectionReadyForTesting()
        #expect(sent.events.isEmpty)
    }
}
