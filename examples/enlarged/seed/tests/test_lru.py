import pytest
from kit.lru import LRUCache


def test_put_get_len():
    c = LRUCache(3)
    assert len(c) == 0
    c.put("a", 1)
    c.put("b", 2)
    assert len(c) == 2
    assert c.get("a") == 1
    assert c.get("b") == 2


def test_missing_key():
    c = LRUCache(2)
    assert c.get("x") is None
    assert c.get("x", 42) == 42
    c.put("a", 1)
    assert c.get("x", "d") == "d"
    assert len(c) == 1
    assert c.keys() == ["a"]
    c.put("b", 2)
    c.get("zzz")
    assert c.keys() == ["a", "b"]
    assert len(c) == 2


def test_eviction_order():
    c = LRUCache(2)
    c.put("a", 1)
    c.put("b", 2)
    c.put("c", 3)
    assert len(c) == 2
    assert c.get("a") is None
    assert c.get("b") == 2
    assert c.get("c") == 3
    c.put("d", 4)
    assert "b" not in c and "c" in c and "d" in c


def test_get_refreshes():
    c = LRUCache(2)
    c.put("a", 1)
    c.put("b", 2)
    assert c.get("a") == 1
    c.put("c", 3)
    assert "a" in c and "b" not in c and "c" in c
    assert c.keys() == ["a", "c"]


def test_put_existing_replaces_and_refreshes():
    c = LRUCache(2)
    c.put("a", 1)
    c.put("b", 2)
    c.put("a", 10)
    assert len(c) == 2
    assert c.keys() == ["b", "a"]
    assert c.get("a") == 10
    c.put("c", 3)
    assert c.keys() == ["a", "c"]
    assert c.get("b") is None


def test_contains_does_not_refresh():
    c = LRUCache(2)
    c.put("a", 1)
    c.put("b", 2)
    assert "a" in c
    assert "z" not in c
    c.put("c", 3)
    assert "a" not in c
    assert c.keys() == ["b", "c"]


def test_keys_order_tracking():
    c = LRUCache(4)
    for k in "abcd":
        c.put(k, ord(k))
    assert c.keys() == ["a", "b", "c", "d"]
    c.get("b")
    assert c.keys() == ["a", "c", "d", "b"]
    c.put("a", 0)
    assert c.keys() == ["c", "d", "b", "a"]
    c.put("e", 5)
    assert c.keys() == ["d", "b", "a", "e"]
    assert len(c) == 4


def test_capacity_one_and_value_types():
    c = LRUCache(1)
    c.put(1, "x")
    c.put((2, 3), None)
    assert len(c) == 1
    assert 1 not in c
    assert (2, 3) in c
    assert c.get((2, 3), "dflt") is None
    c.put(1, [1, 2])
    assert c.get(1) == [1, 2]
    assert c.keys() == [1]


def test_long_run():
    c = LRUCache(5)
    for i in range(100):
        c.put(i, i * i)
    assert len(c) == 5
    assert c.keys() == [95, 96, 97, 98, 99]
    assert c.get(95) == 95 * 95
    assert c.keys() == [96, 97, 98, 99, 95]


@pytest.mark.parametrize("cap", [0, -1, -100])
def test_bad_capacity(cap):
    with pytest.raises(ValueError):
        LRUCache(cap)
