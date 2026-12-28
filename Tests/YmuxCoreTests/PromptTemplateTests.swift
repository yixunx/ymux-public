import XCTest
import YmuxPrompts

/// The markers in `prompts/` (#507; prompts/README.md, "Markers").
final class PromptTemplateTests: XCTestCase {
    private func text(_ source: String, _ values: [String: PromptValue] = [:], files: [String: String] = [:]) throws -> String {
        try PromptTemplate(source).text(values) { name in try files[name].map { try PromptTemplate($0) } }
    }
    private func assertMistake(_ source: String, _ values: [String: PromptValue] = [:], line: UInt = #line) {
        XCTAssertThrowsError(try text(source, values), source, line: line) { XCTAssertTrue($0 is PromptTemplate.Mistake, "\($0)", line: line) }
    }

    func testPlainTextIsSentAsItIs() throws {
        for plain in ["One\n\n  two {{timestamp}} { % x % } \\n $0 “é” 👩‍👩‍👧\r\nlast", "", "\nstarts blank", "ends blank\n"] { XCTAssertEqual(try text(plain + "\n"), plain) }
        XCTAssertEqual(try text("no newline at the end"), "no newline at the end")
    }

    func testMarkersAloneOnALineTakeTheLine() throws {
        let source = "{%# a note\nover two lines %}\nFirst\n\n{% if a %}\nA\n\n{% endif %}\n{% if not a %}\nnot A\n{% else %}\nelse\n{% endif %}\n\nLast\n"
        XCTAssertEqual(try text(source, ["a": true]), "First\n\nA\n\nelse\n\nLast")
        XCTAssertEqual(try text(source, ["a": false]), "First\n\nnot A\n\nLast")
        // In a line they take nothing else, also where such a marker ends the line.
        XCTAssertEqual(try text("x {% if a %}yes{% else %}no{% endif %}\n{%# note %} y\nz\n", ["a": ""]), "x no\n y\nz")
        XCTAssertEqual(try text("a{% if a %} b{% endif %}\n\nc\n", ["a": "text is on"]), "a b\n\nc")
        // An optional last paragraph.
        for (on, expected) in [(true, "a\n\nb"), (false, "a")] { XCTAssertEqual(try text("a\n{% if x %}\n\nb\n{% endif %}\n", ["x": .flag(on)]), expected) }
        XCTAssertEqual(try text("{% if a %}{% if not a %}1{% else %}2{% endif %}{% else %}3{% endif %}", ["a": true]), "2")
    }

    func testIncludesAndTheirValues() throws {
        let files = ["shared/x": "{%# note %}\nIn {%= place %}, {%= who %}.\n", "shared/y": "[{% include shared/x place=\"it's (here)\" %}]\n"]
        XCTAssertEqual(try text("a\n{% include shared/y %}\nb {% include shared/x place=\"p\" who=\"me\" %} c\n", ["who": "you"], files: files), "a\n[In it's (here), you.]\nb In p, me. c")
        XCTAssertThrowsError(try text("{% include shared/none %}"))
    }

    /// The user's routing instructions or a goal's description may hold anything.
    func testWhatAPlaceholderPutsInIsNeverReadForMarkers() throws {
        let value = "{% if a %}{%= b %}{%# c %}\n{% include shared/x %} \\1 $0 %}\n"
        XCTAssertEqual(try text("<{%= user %}>\n", ["user": .text(value)]), "<\(value)>")
        XCTAssertEqual(try text("{% if user %}{%= user %}{% endif %}\n", ["user": "\n"]), "\n")
    }

    func testMistakesAreRefused() {
        for source in ["{% if a %}", "{% endif %}", "{% else %}", "{% if a %}{% else %}{% else %}{% endif %}", "{% if %}{% endif %}", "{% if a b %}{% endif %}", "{%= %}", "{%= Two words %}",
                       "{% goal_id %}", "{% include %}", "{% include x place=y %}", "{% open"] { assertMistake(source, ["a": true]) }
        assertMistake("{%= missing %}"); assertMistake("{% if missing %}{% endif %}"); assertMistake("{%= flag %}", ["flag": true])
    }
}
