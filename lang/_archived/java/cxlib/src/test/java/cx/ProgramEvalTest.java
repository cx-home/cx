package cx;

import java.io.ByteArrayOutputStream;

import org.junit.jupiter.api.*;
import static org.junit.jupiter.api.Assertions.*;

/**
 * Smoke tests for the v0.7.6 cxlib evalCode / evalCodeStreaming /
 * programDiagram surface. Mirrors lang/rust/cxlib/tests/program_eval.rs
 * + lang/typescript/cxlib/test/program_eval.test.ts, scaled down to
 * the Tier 3 Java surface.
 */
public class CodeEvalTest {

    @Test
    void evalCodeSimpleFind() {
        String input = "[doc [user [name Alice]] [user [name Bob]]]";
        String program = "[?find [user [name $n]] :yield $n]";
        String out = CxLib.evalCode(input, program, "cx");
        assertTrue(out.contains("Alice"), "out should contain Alice: " + out);
        assertTrue(out.contains("Bob"),   "out should contain Bob: " + out);
    }

    @Test
    void evalCodeDefaultTargetEqualsTextTarget() {
        String input = "[doc [user [name Alice]]]";
        String program = "[?find [user [name $n]] :yield $n]";
        String out1 = CxLib.evalCode(input, program, "");
        String out2 = CxLib.evalCode(input, program, "text");
        assertEquals(out1, out2, "default target should equal text target");
    }

    @Test
    void evalCodeParseErrorThrows() {
        assertThrows(RuntimeException.class,
                () -> CxLib.evalCode("", "[?this-directive-does-not-exist]", "cx"),
                "unknown directive should fail");
    }

    @Test
    void evalCodeStreamingConcatEqualsOneshot() {
        String input = "[doc [user [name Alice]] [user [name Bob]] [user [name Carol]]]";
        String program = "[?find [user [name $n]] :yield $n]";
        String oneshot = CxLib.evalCode(input, program, "cx");
        ByteArrayOutputStream sink = new ByteArrayOutputStream();
        CxLib.evalCodeStreaming(input, program, "cx", chunk -> sink.write(chunk));
        String streamed = sink.toString(java.nio.charset.StandardCharsets.UTF_8);
        assertEquals(oneshot, streamed, "streamed should equal oneshot");
    }

    @Test
    void programDiagramMermaidSmoke() {
        String source = "[?find [user [name $n]] :yield $n]";
        String out = CxLib.programDiagram(source, "mermaid");
        assertTrue(out.contains("flowchart"), "output should contain 'flowchart': " + out);
        assertTrue(out.contains("%%cx:"),     "diagram should embed source per gate-9 contract: " + out);
    }

    @Test
    void programDiagramUnsupportedFormatThrows() {
        String source = "[?find [user [name $n]] :yield $n]";
        assertThrows(RuntimeException.class,
                () -> CxLib.programDiagram(source, "definitely-not-a-format"),
                "unsupported diagram format should error");
    }
}
