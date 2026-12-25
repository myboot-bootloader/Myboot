"""Unit tests for the code-index extraction (pure, no files needed)."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import code_index  # noqa: E402


def test_rust_purpose_and_public_symbols_only():
    text = ("//! esp — scan the ESP.\n//! More.\npub struct A;\nimpl A {\n"
            "    pub const fn go(&self) {}\n    fn hidden() {}\n}\n"
            "#[cfg(test)]\nmod tests {\n    pub fn helper() {}\n}\n")
    assert code_index.describe_rust(text) == ("esp — scan the ESP", ["A", "go"])


def test_python_purpose_and_public_symbols_only():
    text = '"""Stage it.\n\nDetails."""\ndef run(): pass\ndef _private(): pass\nclass C: pass\n'
    assert code_index.describe_python(text) == ("Stage it", ["run", "C"])
