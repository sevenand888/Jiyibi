// iRecorder work-session cards ("上班干了啥", build 19): payload decoding
// against the diary server's /irecorder/cards shape. Fictional data only.
import Foundation
import Testing
@testable import Bookkeeping

struct WorkCardsTests {
    @Test func decodesServerCardPayload() throws {
        let json = """
        {"ok":true,"cards":[
          {"id":"irec-2026-12-22-1","day_key":"2026-12-22","ordinal":0,
           "start_at":1797896520000,"end_at":1797907200000,
           "main_apps":["ChatGPT","Edge"],"event_count":120,"type_count":80,"paste_count":40,
           "summary":"排查 GitLab runner 流水线失败并改配置","summary_status":"done",
           "status":"pending","source_keys":["iRecorder/dev/2026/12/22/a.jsonl"],
           "created_at":1797964200000,"updated_at":1797964200000},
          {"id":"irec-2026-12-22-2","day_key":"2026-12-22","ordinal":1,
           "start_at":1797910200000,"end_at":1797924000000,
           "main_apps":[],"event_count":3,"type_count":3,"paste_count":0,
           "summary":"","summary_status":"pending_no_ai","status":"dismissed",
           "created_at":1797964200000,"updated_at":1797964200000}
        ]}
        """
        struct Resp: Decodable { var cards: [WorkSessionCardPayload] }
        let resp = try JSONDecoder().decode(Resp.self, from: Data(json.utf8))
        #expect(resp.cards.count == 2)
        #expect(resp.cards[0].dayKey == "2026-12-22")
        #expect(resp.cards[0].mainApps == ["ChatGPT", "Edge"])
        #expect(resp.cards[0].hasSummary)
        #expect(!resp.cards[0].isDismissed)
        #expect(resp.cards[1].isDismissed)
        #expect(!resp.cards[1].hasSummary)

        // Cache round-trip (UserDefaults JSON) preserves the payload.
        let encoded = try JSONEncoder().encode(resp.cards)
        let decoded = try JSONDecoder().decode([WorkSessionCardPayload].self, from: encoded)
        #expect(decoded == resp.cards)
    }
}
