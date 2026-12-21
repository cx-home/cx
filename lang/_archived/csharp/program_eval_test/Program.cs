// code_eval_test/Program.cs — smoke tests for the v0.7.6 cxlib
// EvalCode / EvalCodeStreaming / ProgramDiagram surface.
// Mirrors lang/rust/cxlib/tests/program_eval.rs (8 tests) +
// lang/typescript/cxlib/test/program_eval.test.ts (9 tests),
// scaled down to the Tier 3 C# surface.

using System;
using System.Collections.Generic;
using CX;

int passed = 0;
int failed = 0;

void Run(string name, Action fn)
{
    try
    {
        fn();
        passed++;
        Console.WriteLine($"  ok   {name}");
    }
    catch (Exception ex)
    {
        failed++;
        Console.Error.WriteLine($"  FAIL {name}");
        Console.Error.WriteLine($"       {ex.Message}");
    }
}

void Assert(bool cond, string msg)
{
    if (!cond) throw new Exception(msg);
}

void AssertThrows(Action fn, string msg)
{
    try { fn(); }
    catch { return; }
    throw new Exception("expected throw: " + msg);
}

Run("evalCode simple find", () =>
{
    var input = "[doc [user [name Alice]] [user [name Bob]]]";
    var program = "[?find [user [name $n]] :yield $n]";
    var output = CxLib.EvalCode(input, program, "cx");
    Assert(output.Contains("Alice"), $"output should contain Alice: {output}");
    Assert(output.Contains("Bob"),   $"output should contain Bob: {output}");
});

Run("evalCode default target equals text target", () =>
{
    var input = "[doc [user [name Alice]]]";
    var program = "[?find [user [name $n]] :yield $n]";
    var out1 = CxLib.EvalCode(input, program, "");
    var out2 = CxLib.EvalCode(input, program, "text");
    Assert(out1 == out2, "default target should equal text target");
});

Run("evalCode parse error throws", () =>
{
    AssertThrows(
        () => CxLib.EvalCode("", "[?this-directive-does-not-exist]", "cx"),
        "unknown directive should fail");
});

Run("evalCodeStreaming concat equals oneshot", () =>
{
    var input = "[doc [user [name Alice]] [user [name Bob]] [user [name Carol]]]";
    var program = "[?find [user [name $n]] :yield $n]";
    var oneshot = CxLib.EvalCode(input, program, "cx");
    var chunks = new List<byte>();
    CxLib.EvalCodeStreaming(input, program, "cx", bytes => chunks.AddRange(bytes));
    var streamed = System.Text.Encoding.UTF8.GetString(chunks.ToArray());
    Assert(oneshot == streamed, $"streamed should equal oneshot:\noneshot={oneshot}\nstreamed={streamed}");
});

Run("programDiagram mermaid smoke", () =>
{
    var source = "[?find [user [name $n]] :yield $n]";
    var output = CxLib.ProgramDiagram(source, "mermaid");
    Assert(output.Contains("flowchart"), $"output should contain 'flowchart': {output}");
    Assert(output.Contains("%%cx:"),     $"diagram should embed source per gate-9 contract: {output}");
});

Run("programDiagram unsupported format throws", () =>
{
    var source = "[?find [user [name $n]] :yield $n]";
    AssertThrows(
        () => CxLib.ProgramDiagram(source, "definitely-not-a-format"),
        "unsupported diagram format should error");
});

Console.WriteLine();
Console.WriteLine($"{passed} passed, {failed} failed");
Environment.Exit(failed > 0 ? 1 : 0);
