import pytest
from kit.wordwrap import wrap, fill


def test_basic():
    assert wrap("the quick brown fox jumps over the lazy dog", 10) == [
        "the quick", "brown fox", "jumps over", "the lazy", "dog"]
    assert wrap("the quick brown fox", 9) == ["the quick", "brown fox"]
    assert wrap("the quick brown fox", 8) == ["the", "quick", "brown", "fox"]
    assert wrap("a b c d e", 3) == ["a b", "c d", "e"]
    assert wrap("hello", 5) == ["hello"]
    assert wrap("hello world", 100) == ["hello world"]


def test_exact_fit_boundary():
    assert wrap("ab cd", 5) == ["ab cd"]
    assert wrap("ab cd", 4) == ["ab", "cd"]
    assert wrap("abc de f", 6) == ["abc de", "f"]
    assert wrap("abc de fg", 6) == ["abc de", "fg"]


def test_whitespace_is_collapsed():
    assert wrap("  hello   world  ", 20) == ["hello world"]
    assert wrap("a\nb\n\nc\td", 20) == ["a b c d"]
    assert wrap("one\ntwo\nthree", 7) == ["one two", "three"]
    assert wrap("x   y", 1) == ["x", "y"]


def test_no_words():
    assert wrap("", 5) == []
    assert wrap("   \n\t ", 5) == []
    assert fill("", 5) == ""
    assert fill(" \n ", 5) == ""


def test_long_word_split():
    assert wrap("abcdefghij", 4) == ["abcd", "efgh", "ij"]
    assert wrap("abcdefgh", 4) == ["abcd", "efgh"]
    assert wrap("abc", 1) == ["a", "b", "c"]
    assert wrap("abcde", 5) == ["abcde"]


def test_long_word_among_others():
    assert wrap("ab abcdefghij cd", 4) == ["ab", "abcd", "efgh", "ij", "cd"]
    assert wrap("abcdefghi k", 4) == ["abcd", "efgh", "i k"]
    assert wrap("abcdefghij kl", 4) == ["abcd", "efgh", "ij", "kl"]
    assert wrap("abcdefgh k", 4) == ["abcd", "efgh", "k"]
    assert wrap("x abcdefg y", 3) == ["x", "abc", "def", "g y"]


def test_width_one_and_lengths():
    assert wrap("a bb c", 1) == ["a", "b", "b", "c"]
    for text, w in [("lorem ipsum dolor sit amet consectetur adipiscing elit", 7),
                    ("a verylongwordindeed and short ones", 5), ("x" * 23 + " y z", 6)]:
        lines = wrap(text, w)
        assert all(1 <= len(line) <= w for line in lines)
        assert all(line == line.strip() and "  " not in line for line in lines)
        assert "".join(lines).replace(" ", "") == "".join(text.split())


def test_fill():
    assert fill("the quick brown fox", 9) == "the quick\nbrown fox"
    assert fill("abcdefghi k", 4) == "abcd\nefgh\ni k"
    assert fill("hi", 10) == "hi"


@pytest.mark.parametrize("w", [0, -1, -10])
def test_bad_width(w):
    with pytest.raises(ValueError):
        wrap("hello", w)
    with pytest.raises(ValueError):
        fill("hello", w)
    with pytest.raises(ValueError):
        wrap("", w)
