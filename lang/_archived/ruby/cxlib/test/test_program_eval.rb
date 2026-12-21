require 'minitest/autorun'
require_relative '../lib/cxlib'

# Smoke tests for the v0.7.6 cxlib eval_code / eval_code_streaming /
# program_diagram surface. Mirrors what Phase 5.1/5.2 verify for the
# Tier 1 bindings (lang/python/test_code_eval.py +
# lang/go/cxlib/code_eval_test.go) and the Tier 2 Rust + TypeScript
# catchups landed in 0689b735 and c68537df.
class CodeEvalTest < Minitest::Test
  def test_eval_code_simple_find
    input = '[doc [user [name Alice]] [user [name Bob]]]'
    program = '[?find [user [name $n]] :yield $n]'
    out = CXLib.eval_code(input, program, 'cx')
    assert_includes out, 'Alice'
    assert_includes out, 'Bob'
  end

  def test_eval_code_default_target_equals_text
    input = '[doc [user [name Alice]]]'
    program = '[?find [user [name $n]] :yield $n]'
    assert_equal CXLib.eval_code(input, program, ''),
                 CXLib.eval_code(input, program, 'text')
  end

  def test_eval_code_parse_error_raises
    assert_raises(RuntimeError) do
      CXLib.eval_code('', '[?this-directive-does-not-exist]', 'cx')
    end
  end

  def test_program_diagram_mermaid_smoke
    out = CXLib.program_diagram('[?find [user [name $n]] :yield $n]', 'mermaid')
    assert_includes out, 'flowchart'
    assert_includes out, '%%cx:'
  end

  def test_program_diagram_unsupported_format_raises
    assert_raises(RuntimeError) do
      CXLib.program_diagram('[?find [user [name $n]] :yield $n]',
                            'definitely-not-a-format')
    end
  end
end
