import pytest
from kit.toposort import toposort, has_cycle


def test_empty_and_single():
    assert toposort({}) == []
    assert toposort({"a": []}) == ["a"]
    assert toposort({"a": set()}) == ["a"]


def test_independent_nodes_sorted():
    assert toposort({"c": [], "a": [], "b": []}) == ["a", "b", "c"]
    assert toposort({"b": (), "a": ()}) == ["a", "b"]


def test_chain():
    assert toposort({"a": ["b"], "b": ["c"], "c": []}) == ["c", "b", "a"]
    assert toposort({"a": [], "b": ["a"], "c": ["b"]}) == ["a", "b", "c"]


def test_nodes_only_in_dependency_lists():
    assert toposort({"b": ["a"]}) == ["a", "b"]
    assert toposort({"x": ["z", "y"]}) == ["y", "z", "x"]
    assert toposort({"a": ["q"], "b": ["q"]}) == ["q", "a", "b"]


def test_lexicographically_smallest():
    # every step takes the smallest node that is ready
    assert toposort({"c": [], "b": ["c"], "a": ["b"], "d": []}) == ["c", "b", "a", "d"]
    assert toposort({"a": ["z"], "b": [], "c": []}) == ["b", "c", "z", "a"]
    assert toposort({"d": ["a"], "b": ["a"], "c": ["a"], "a": []}) == ["a", "b", "c", "d"]
    assert toposort({"a": ["c"], "b": ["c"], "c": ["d"], "d": []}) == ["d", "c", "a", "b"]
    g = {"5": ["11"], "7": ["11", "8"], "3": ["8", "10"], "11": ["2", "9", "10"], "8": ["9"],
         "2": [], "9": [], "10": []}
    assert toposort(g) == ["10", "2", "9", "11", "5", "8", "3", "7"]


def test_order_is_valid_on_a_bigger_graph():
    g = {"app": ["lib", "util", "log"], "lib": ["util", "core"], "util": ["core"], "log": ["core"],
         "core": [], "test": ["app"], "docs": []}
    out = toposort(g)
    assert out == ["core", "docs", "log", "util", "lib", "app", "test"]
    assert sorted(out) == sorted(set(g) | {d for ds in g.values() for d in ds})
    pos = {n: i for i, n in enumerate(out)}
    assert all(pos[d] < pos[n] for n, ds in g.items() for d in ds)


def test_duplicate_dependencies_harmless():
    assert toposort({"b": ["a", "a", "a"], "a": []}) == ["a", "b"]


def test_cycles_raise():
    for g in [{"a": ["a"]}, {"a": ["b"], "b": ["a"]}, {"a": ["b"], "b": ["c"], "c": ["a"]},
              {"x": [], "a": ["b"], "b": ["c"], "c": ["b"]}, {"ok": [], "s": ["s"]}]:
        with pytest.raises(ValueError):
            toposort(g)


def test_has_cycle():
    assert has_cycle({"a": ["a"]}) is True
    assert has_cycle({"a": ["b"], "b": ["c"], "c": ["a"]}) is True
    assert has_cycle({"x": [], "a": ["b"], "b": ["c"], "c": ["b"]}) is True
    assert has_cycle({}) is False
    assert has_cycle({"a": ["b"], "b": []}) is False
    assert has_cycle({"a": ["b", "c"], "b": ["c"], "c": []}) is False


def test_argument_not_modified():
    g = {"b": ["a"], "c": ["a", "b"]}
    toposort(g)
    has_cycle(g)
    assert g == {"b": ["a"], "c": ["a", "b"]}
