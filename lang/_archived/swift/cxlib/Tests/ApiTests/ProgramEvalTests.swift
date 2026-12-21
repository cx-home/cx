import XCTest
import CXLib
import Foundation

/// Smoke tests for the v0.7.6 cxlib evalCode / evalCodeStreaming /
/// programDiagram surface. Mirrors what Phase 5.1/5.2 verify for the
/// Tier 1 bindings (lang/python/test_code_eval.py +
/// lang/go/cxlib/code_eval_test.go) and the Tier 2 Rust + TypeScript
/// catchups landed in 0689b735 and c68537df.
final class CodeEvalTests: XCTestCase {

    func testEvalCodeSimpleFind() throws {
        let input = "[doc [user [name Alice]] [user [name Bob]]]"
        let program = "[?find [user [name $n]] :yield $n]"
        let out = try CXLib.evalCode(input, program, "cx")
        XCTAssertTrue(out.contains("Alice"), "out should contain Alice: \(out)")
        XCTAssertTrue(out.contains("Bob"), "out should contain Bob: \(out)")
    }

    func testEvalCodeDefaultTargetEqualsText() throws {
        let input = "[doc [user [name Alice]]]"
        let program = "[?find [user [name $n]] :yield $n]"
        let out1 = try CXLib.evalCode(input, program, "")
        let out2 = try CXLib.evalCode(input, program, "text")
        XCTAssertEqual(out1, out2)
    }

    func testEvalCodeParseErrorThrows() {
        XCTAssertThrowsError(
            try CXLib.evalCode("", "[?this-directive-does-not-exist]", "cx")
        )
    }

    func testProgramDiagramMermaidSmoke() throws {
        let source = "[?find [user [name $n]] :yield $n]"
        let out = try CXLib.programDiagram(source, "mermaid")
        XCTAssertTrue(out.contains("flowchart"), "mermaid should contain 'flowchart': \(out)")
        XCTAssertTrue(out.contains("%%cx:"), "diagram should embed source per gate-9: \(out)")
    }

    func testProgramDiagramUnsupportedFormatThrows() {
        let source = "[?find [user [name $n]] :yield $n]"
        XCTAssertThrowsError(
            try CXLib.programDiagram(source, "definitely-not-a-format")
        )
    }
}
