import pytest
from kit.bits import popcount, gray, ungray, reverse_bits


def test_popcount():
    assert popcount(0) == 0
    assert popcount(1) == 1
    assert popcount(7) == 3
    assert popcount(8) == 1
    assert popcount(255) == 8
    assert popcount(0b101010101) == 5
    assert popcount(2 ** 100) == 1
    assert popcount(2 ** 100 - 1) == 100
    assert popcount(10 ** 18) == bin(10 ** 18).count("1")


def test_gray_table():
    assert [gray(n) for n in range(8)] == [0, 1, 3, 2, 6, 7, 5, 4]
    assert [gray(n) for n in range(8, 16)] == [12, 13, 15, 14, 10, 11, 9, 8]
    assert gray(1000) == 1000 ^ 500
    assert gray(2 ** 70) == 2 ** 70 + 2 ** 69


def test_ungray_table():
    assert [ungray(g) for g in [0, 1, 3, 2, 6, 7, 5, 4]] == list(range(8))
    assert ungray(8) == 15
    assert ungray(12) == 8
    assert ungray(2 ** 70 + 2 ** 69) == 2 ** 70


def test_gray_roundtrip_and_adjacency():
    for n in range(2000):
        assert ungray(gray(n)) == n
        assert gray(ungray(n)) == n
        assert popcount(gray(n) ^ gray(n + 1)) == 1


def test_reverse_bits():
    assert reverse_bits(1, 4) == 8
    assert reverse_bits(0b0001, 4) == 0b1000
    assert reverse_bits(0b1011, 8) == 0b11010000
    assert reverse_bits(6, 3) == 3
    assert reverse_bits(0, 5) == 0
    assert reverse_bits(1, 1) == 1
    assert reverse_bits(0b110, 4) == 0b0110
    assert reverse_bits(0b1, 64) == 2 ** 63
    assert reverse_bits(0xF0, 8) == 0x0F
    assert reverse_bits(0b10, 3) == 0b010
    assert reverse_bits(0b100, 3) == 0b001


def test_reverse_bits_properties():
    for width in (1, 2, 5, 8):
        for n in range(1 << width):
            r = reverse_bits(n, width)
            assert 0 <= r < 1 << width
            assert reverse_bits(r, width) == n
            assert popcount(r) == popcount(n)


@pytest.mark.parametrize("n", [-1, -100])
def test_negative_rejected(n):
    for f in (popcount, gray, ungray):
        with pytest.raises(ValueError):
            f(n)
    with pytest.raises(ValueError):
        reverse_bits(n, 8)


@pytest.mark.parametrize("n,w", [(1, 0), (1, -3), (0, 0), (16, 4), (8, 3), (256, 8), (2 ** 10, 10)])
def test_reverse_bits_bad_arguments(n, w):
    with pytest.raises(ValueError):
        reverse_bits(n, w)
