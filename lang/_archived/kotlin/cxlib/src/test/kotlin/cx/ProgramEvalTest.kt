package cx

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.*
import org.junit.jupiter.api.assertThrows

/**
 * Smoke tests for the v0.7.6 cxlib evalCode / evalCodeStreaming /
 * programDiagram surface. Mirrors what Phase 5.1/5.2 verify for the
 * Tier 1 bindings (lang/python/test_code_eval.py +
 * lang/go/cxlib/code_eval_test.go) and the Tier 2
 * lang/rust/cxlib/tests/program_eval.rs landed in 0689b735.
 */
class CodeEvalTest {

    @Test
    fun evalCodeSimpleFind() {
        val input = "[doc [user [name Alice]] [user [name Bob]]]"
        val program = "[?find [user [name \$n]] :yield \$n]"
        val out = CxLib.evalCode(input, program, "cx")
        assertTrue(out.contains("Alice"), "out should contain Alice: $out")
        assertTrue(out.contains("Bob"), "out should contain Bob: $out")
    }

    @Test
    fun evalCodeDefaultTargetEqualsText() {
        val input = "[doc [user [name Alice]]]"
        val program = "[?find [user [name \$n]] :yield \$n]"
        val out1 = CxLib.evalCode(input, program, "")
        val out2 = CxLib.evalCode(input, program, "text")
        assertEquals(out1, out2)
    }

    @Test
    fun evalCodeParseErrorThrows() {
        assertThrows<RuntimeException> {
            CxLib.evalCode("", "[?this-directive-does-not-exist]", "cx")
        }
    }

    @Test
    fun programDiagramMermaidSmoke() {
        val source = "[?find [user [name \$n]] :yield \$n]"
        val out = CxLib.programDiagram(source, "mermaid")
        assertTrue(out.contains("flowchart"), "mermaid should contain 'flowchart': $out")
        assertTrue(out.contains("%%cx:"), "diagram should embed source per gate-9: $out")
    }

    @Test
    fun programDiagramUnsupportedFormatThrows() {
        val source = "[?find [user [name \$n]] :yield \$n]"
        assertThrows<RuntimeException> {
            CxLib.programDiagram(source, "definitely-not-a-format")
        }
    }
}
