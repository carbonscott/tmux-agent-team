import pytest
from kit.luhn import check_digit, is_valid, isbn_valid, isbn_convert


def test_check_digit():
    assert check_digit("7992739871") == 3
    assert check_digit("1") == 8
    assert check_digit("0") == 0
    assert check_digit("000") == 0
    assert check_digit("411111111111111") == 1
    assert check_digit("453957876362148") == 6
    assert check_digit("123456781234567") == 0


@pytest.mark.parametrize("bad", ["", "12a4", "12 34", "-123", "１２３", "1.5"])
def test_check_digit_rejects(bad):
    with pytest.raises(ValueError):
        check_digit(bad)


def test_is_valid():
    for s in ["79927398713", "4111111111111111", "4539578763621486", "18", "00", "0000", "1234567812345670"]:
        assert is_valid(s), s
    for s in ["79927398710", "79927398712", "4111111111111112", "19", "17", "1234567812345678"]:
        assert not is_valid(s), s


@pytest.mark.parametrize("s", ["", "0", "7", "7992 7398 713", "79927398713 ", "abc", "7992739871x", "-18", "１８"])
def test_is_valid_not_digits(s):
    assert is_valid(s) is False


def test_check_digit_agrees_with_is_valid():
    for payload in ["1", "12", "999", "123456", "0000001", "98765432109876"]:
        assert is_valid(payload + str(check_digit(payload)))
        wrong = (check_digit(payload) + 1) % 10
        assert not is_valid(payload + str(wrong))


def test_isbn_valid():
    assert isbn_valid("0306406152")
    assert isbn_valid("080442957X")
    assert isbn_valid("0000000000")
    assert isbn_valid("1861972717")
    assert not isbn_valid("0306406153")
    assert not isbn_valid("0306406151")
    assert not isbn_valid("080442957x")
    assert not isbn_valid("08044295X7")
    assert not isbn_valid("0-306-40615-2")
    assert isbn_valid("9780306406157")
    assert isbn_valid("9791090636071")
    assert isbn_valid("9780804429573")
    assert not isbn_valid("9780306406158")
    assert not isbn_valid("978030640615X")
    assert not isbn_valid("978-0-306-40615-7")


@pytest.mark.parametrize("s", ["", "030640615", "03064061522", "978030640615", "97803064061577", " 0306406152", "030640615 "])
def test_isbn_valid_wrong_shape(s):
    assert isbn_valid(s) is False


def test_isbn_convert():
    assert isbn_convert("0306406152") == "9780306406157"
    assert isbn_convert("080442957X") == "9780804429573"
    assert isbn_convert("9780306406157") == "0306406152"
    assert isbn_convert("9780804429573") == "080442957X"
    assert isbn_convert("0000000000") == "9780000000002"
    for s in ["0306406152", "080442957X", "1861972717", "0000000000"]:
        assert isbn_valid(isbn_convert(s))
        assert isbn_convert(isbn_convert(s)) == s


@pytest.mark.parametrize("bad", ["0306406153", "9780306406158", "9791090636071", "", "12345", "080442957x"])
def test_isbn_convert_rejects(bad):
    with pytest.raises(ValueError):
        isbn_convert(bad)
