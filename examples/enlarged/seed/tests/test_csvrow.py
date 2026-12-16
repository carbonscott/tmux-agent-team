import pytest
from kit.csvrow import parse_row, format_row


def test_parse_plain():
    assert parse_row("a,b,c") == ["a", "b", "c"]
    assert parse_row("abc") == ["abc"]
    assert parse_row("hello world,x y") == ["hello world", "x y"]


def test_parse_empty_fields():
    assert parse_row("") == [""]
    assert parse_row(",") == ["", ""]
    assert parse_row("a,,b") == ["a", "", "b"]
    assert parse_row("a,") == ["a", ""]
    assert parse_row(",a") == ["", "a"]
    assert parse_row(",,") == ["", "", ""]


def test_parse_whitespace_kept():
    assert parse_row(" a , b ") == [" a ", " b "]
    assert parse_row('" a ", b') == [" a ", " b"]
    assert parse_row("\ta") == ["\ta"]


def test_parse_quoted():
    assert parse_row('"a,b",c') == ["a,b", "c"]
    assert parse_row('a,"b,c"') == ["a", "b,c"]
    assert parse_row('"a"') == ["a"]
    assert parse_row('""') == [""]
    assert parse_row('"",""') == ["", ""]
    assert parse_row('"a",') == ["a", ""]
    assert parse_row(',"a"') == ["", "a"]
    assert parse_row('"a","b"') == ["a", "b"]
    assert parse_row('" "') == [" "]
    assert parse_row('",,"') == [",,"]


def test_parse_doubled_quotes():
    assert parse_row('"say ""hi"""') == ['say "hi"']
    assert parse_row('""""') == ['"']
    assert parse_row('"a""b",c') == ['a"b', "c"]
    assert parse_row('"""a"""') == ['"a"']
    assert parse_row('"x"",""y"') == ['x","y']
    assert parse_row('"a"""') == ['a"']


@pytest.mark.parametrize("bad", [
    '"abc', '"', '"a""', '"a,b', 'a,"b', '"a"b', '"a" ', '"a" ,b', '""x', 'a"b', 'a,b"', '"a""b"c',
    'a, "b"', 'a"',
])
def test_parse_rejects_malformed(bad):
    with pytest.raises(ValueError):
        parse_row(bad)


@pytest.mark.parametrize("bad", ["a\nb", "a\r", "\n", '"a\nb"', 'a,"b\r\nc"'])
def test_parse_rejects_line_breaks(bad):
    with pytest.raises(ValueError):
        parse_row(bad)


def test_format():
    assert format_row(["a", "b", "c"]) == "a,b,c"
    assert format_row(["a"]) == "a"
    assert format_row([""]) == ""
    assert format_row(["a", "", "b"]) == "a,,b"
    assert format_row(["a,b", "c"]) == '"a,b",c'
    assert format_row(['say "hi"']) == '"say ""hi"""'
    assert format_row(['"']) == '""""'
    assert format_row([" a ", "b c"]) == " a ,b c"
    assert format_row(["", ""]) == ","
    assert format_row(["x", ",", "y"]) == 'x,",",y'
    assert format_row(('t', 'u')) == "t,u"


@pytest.mark.parametrize("bad", [[], ["a\nb"], ["a", "b\r"], ["\n"]])
def test_format_rejects(bad):
    with pytest.raises(ValueError):
        format_row(bad)


@pytest.mark.parametrize("fields", [
    [""], ["", ""], ["a"], ["a", "b"], ["a,b", 'c"d', ""], ['"'], ['""'], [",", ",,", '","'],
    [" lead", "trail ", "  "], ["ü", "✓,✓"], ['"a"', '"b",'], ["\t", "x\ty"],
])
def test_roundtrip(fields):
    assert parse_row(format_row(fields)) == fields
