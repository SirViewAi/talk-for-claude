import Foundation
import Testing

@testable import JarvisCore

@Suite struct JSONTests {
    @Test func keepsKeyOrderAndNumberText() throws {
        let text = #"{"z":1,"a":[1.50,-2e3,true,null],"m":{"y":"x","b":{}}}"#
        #expect(try JSON(parsing: text).text == text)
    }

    @Test func roundTripsAwkwardStrings() throws {
        let value: JSON = ["s": .string("tırnak \" ters \\ satır\n sekme\t kontrol\u{01} 🎙️ ğüşıöç")]
        #expect(try JSON(parsing: value.serialized()) == value)
        #expect(try JSON(parsing: #""\ud83d\ude00\u0131\/""#) == .string("😀ı/"))
    }

    @Test(arguments: ["", "{", "[1,]", #"{"a" 1}"#, "01x", "tru", #""\ud83d\u0041""#, "1 2", "\"a\nb\""])
    func rejectsInvalid(_ text: String) {
        #expect(throws: JSONError.self) { try JSON(parsing: text) }
    }

    @Test func agreesWithFoundation() throws {
        let value: JSON = ["a": [1, "é\u{2028}", ["k": false]], "big": .string(String(repeating: "QUJD", count: 50_000))]
        let decoded = try #require(try JSONSerialization.jsonObject(with: value.serialized()) as? [String: Any])
        #expect((decoded["big"] as? String)?.count == 200_000)
        #expect((decoded["a"] as? [Any])?[1] as? String == "é\u{2028}")
    }
}
