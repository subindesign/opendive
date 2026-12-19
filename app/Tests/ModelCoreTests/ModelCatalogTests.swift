import XCTest

@testable import ModelCore

final class ModelCatalogTests: XCTestCase {
    func testSplitKeepsColonsInTheModel() {
        let parts = ModelCatalog.split("ollama-cloud:deepseek-v4.1-flash:1214")
        XCTAssertEqual(parts?.vendor, "ollama-cloud")
        XCTAssertEqual(parts?.model, "deepseek-v4.1-flash:1214")
    }

    func testSplitNeedsBothHalves() {
        XCTAssertNil(ModelCatalog.split("ollama-cloud"))
        XCTAssertNil(ModelCatalog.split("ollama-cloud:"))
        XCTAssertNil(ModelCatalog.split(":gpt-6"))
        XCTAssertNil(ModelCatalog.split("  "))
    }

    func testSpecPutsTheColonBack() {
        XCTAssertEqual(
            ModelCatalog.spec(vendor: "openai", model: "gpt-6-luna"), "openai:gpt-6-luna")
    }

    func testPickerChoiceReadsAVendorOnlySpecAsItsDefaultModel() {
        let chatgpt = ModelCatalog.pickerChoice("chatgpt:")
        XCTAssertEqual(chatgpt?.vendor, "chatgpt")
        XCTAssertEqual(chatgpt?.model, "default")
        let spec = ModelCatalog.pickerChoice("openai:gpt-6-luna")
        XCTAssertEqual(spec?.vendor, "openai")
        XCTAssertEqual(spec?.model, "gpt-6-luna")
        XCTAssertNil(ModelCatalog.pickerChoice("ollama-cloud"))
        XCTAssertNil(ModelCatalog.pickerChoice(":only"))
        XCTAssertNil(ModelCatalog.pickerChoice(":"))
        XCTAssertNil(ModelCatalog.pickerChoice("  "))
    }

    func testParseVendorsReadsTheKeyState() throws {
        let json = """
            {"vendors": [
              {"vendor": "ollama-cloud", "url": "https://ollama.com/v1", "key": "set",
               "key_env": "OLLAMA_API_KEY", "native": false, "label": "ollama-cloud"},
              {"vendor": "ollama", "url": "http://127.0.0.1:11434/v1", "key": "none",
               "key_env": null, "native": false, "label": "ollama"}
            ]}
            """
        let vendors = ModelCatalog.parseVendors(Data(json.utf8))
        XCTAssertEqual(vendors.map(\.vendor), ["ollama-cloud", "ollama"])
        XCTAssertEqual(vendors[0].keyEnv, "OLLAMA_API_KEY")
        XCTAssertEqual(vendors[0].title, "ollama-cloud · key set")
        XCTAssertEqual(vendors[1].keyNote, nil)
        XCTAssertEqual(vendors[1].title, "ollama")
    }

    func testParseModelsReturnsTheList() {
        let json = #"{"vendor": "ollama-cloud", "models": ["minimax-m3.1-flash", "glm-5.3-flash"]}"#
        let parsed = ModelCatalog.parseModels(Data(json.utf8))
        XCTAssertEqual(parsed.models, ["minimax-m3.1-flash", "glm-5.3-flash"])
        XCTAssertNil(parsed.error)
    }

    func testParseModelsCarriesTheError() {
        let json = #"{"vendor": "ollama-cloud", "models": [], "error": "OLLAMA_API_KEY is not set"}"#
        let parsed = ModelCatalog.parseModels(Data(json.utf8))
        XCTAssertEqual(parsed.models, [])
        XCTAssertEqual(parsed.error, "OLLAMA_API_KEY is not set")
    }

    func testUnreadableJsonIsAnError() {
        let parsed = ModelCatalog.parseModels(Data("not json".utf8))
        XCTAssertEqual(parsed.models, [])
        XCTAssertNotNil(parsed.error)
        XCTAssertTrue(ModelCatalog.parseVendors(Data("nope".utf8)).isEmpty)
    }
}
