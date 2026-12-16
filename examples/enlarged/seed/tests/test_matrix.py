from fractions import Fraction as F

import pytest
from kit.matrix import det, inverse


def mul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(len(b))) for j in range(len(b[0]))] for i in range(len(a))]


def identity(n):
    return [[F(int(i == j)) for j in range(n)] for i in range(n)]


def test_det_small():
    assert det([[7]]) == 7
    assert det([[1, 2], [3, 4]]) == -2
    assert det([[2, 0], [0, 3]]) == 6
    assert det([[0, 1], [1, 0]]) == -1
    assert det([[F(1, 2), F(1, 3)], [F(1, 4), F(1, 5)]]) == F(1, 10) - F(1, 12)
    assert det([[F(1, 2)]]) == F(1, 2)
    assert isinstance(det([[1, 2], [3, 4]]), F)


def test_det_3x3_and_more():
    assert det([[2, 0, 1], [1, 3, 2], [1, 1, 2]]) == 6
    assert det([[6, 1, 1], [4, -2, 5], [2, 8, 7]]) == -306
    assert det([[1, 0, 0], [0, 1, 0], [0, 0, 1]]) == 1
    assert det([[1, 2, 3, 4], [5, 6, 7, 8], [2, 6, 4, 8], [3, 1, 1, 2]]) == 72
    assert det([[2, 0, 0, 0], [0, 3, 0, 0], [0, 0, 5, 0], [0, 0, 0, 7]]) == 210
    assert det([[1, 2, 3], [4, 5, 6], [7, 8, 10]]) == -3


def test_det_needs_pivoting():
    assert det([[0, 2, 1], [1, 0, 0], [0, 0, 3]]) == -6
    assert det([[0, 0, 1], [0, 1, 0], [1, 0, 0]]) == -1
    assert det([[0, 1, 2], [3, 4, 5], [6, 7, 9]]) == -3


def test_det_singular_is_zero():
    assert det([[1, 2], [2, 4]]) == 0
    assert det([[1, 2, 3], [4, 5, 6], [7, 8, 9]]) == 0
    assert det([[0, 0], [0, 0]]) == 0
    assert det([[0]]) == 0


def test_inverse_2x2():
    assert inverse([[1, 2], [3, 4]]) == [[-2, 1], [F(3, 2), F(-1, 2)]]
    assert inverse([[2, 0], [0, 4]]) == [[F(1, 2), 0], [0, F(1, 4)]]
    assert inverse([[0, 1], [1, 0]]) == [[0, 1], [1, 0]]
    assert inverse([[5]]) == [[F(1, 5)]]


def test_inverse_3x3():
    m = [[2, -1, 0], [-1, 2, -1], [0, -1, 2]]
    assert inverse(m) == [[F(3, 4), F(1, 2), F(1, 4)], [F(1, 2), 1, F(1, 2)], [F(1, 4), F(1, 2), F(3, 4)]]
    m = [[0, 2, 1], [1, 0, 0], [0, 0, 3]]
    assert inverse(m) == [[0, 1, 0], [F(1, 2), 0, F(-1, 6)], [0, 0, F(1, 3)]]


def test_inverse_times_matrix_is_identity():
    for m in ([[1, 2], [3, 4]], [[4, 7, 2], [3, 6, 1], [2, 5, 3]],
              [[0, 1, 2, 3], [1, 0, 1, 2], [2, 1, 0, 1], [3, 2, 1, 5]],
              [[F(1, 2), F(1, 3)], [F(1, 5), F(7, 3)]]):
        n = len(m)
        inv = inverse(m)
        assert mul(m, inv) == identity(n)
        assert mul(inv, m) == identity(n)
        assert all(isinstance(x, F) for row in inv for x in row)
        assert det(m) * det(inv) == 1


@pytest.mark.parametrize("m", [[], [[]], [[1, 2]], [[1], [2]], [[1, 2, 3], [4, 5, 6]], [[1, 2], [3]], [[1, 2], [3, 4, 5]]])
def test_not_square_rejected(m):
    with pytest.raises(ValueError):
        det(m)
    with pytest.raises(ValueError):
        inverse(m)


@pytest.mark.parametrize("m", [[[0]], [[1, 2], [2, 4]], [[1, 2, 3], [4, 5, 6], [7, 8, 9]], [[0, 0], [0, 0]], [[1, 1], [1, 1]]])
def test_singular_inverse_rejected(m):
    with pytest.raises(ValueError):
        inverse(m)


def test_arguments_not_modified():
    m = [[0, 2, 1], [1, 0, 0], [0, 0, 3]]
    copy = [row[:] for row in m]
    det(m)
    inverse(m)
    assert m == copy
