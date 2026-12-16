import pytest
from kit.semver import parse, compare, satisfies


def test_parse():
    assert parse("1.0.0") == (1, 0, 0, (), ())
    assert parse("10.20.30") == (10, 20, 30, (), ())
    assert parse("0.0.0") == (0, 0, 0, (), ())
    assert parse("1.2.3-alpha.1+b.2") == (1, 2, 3, ("alpha", "1"), ("b", "2"))
    assert parse("1.0.0-rc.1") == (1, 0, 0, ("rc", "1"), ())
    assert parse("1.0.0+20130313144700") == (1, 0, 0, (), ("20130313144700",))
    assert parse("1.0.0+x-y") == (1, 0, 0, (), ("x-y",))
    assert parse("1.0.0-a-b") == (1, 0, 0, ("a-b",), ())
    assert parse("1.0.0-0a.0") == (1, 0, 0, ("0a", "0"), ())
    assert parse("1.0.0+001") == (1, 0, 0, (), ("001",))
    assert parse("1.0.0-x+y") == (1, 0, 0, ("x",), ("y",))


@pytest.mark.parametrize("bad", [
    "", "1", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.03", "v1.2.3", " 1.2.3", "1.2.3 ",
    "1.2.3-", "1.2.3+", "1.2.3-a..b", "1.2.3-01", "1.2.3-a.01", "1.2.3-a_b", "1.2.3+a..b",
    "1.2.3+a+b", "-1.2.3", "1.-2.3", "a.b.c", "1.2.x", "1.2.3-a b",
])
def test_parse_rejects(bad):
    with pytest.raises(ValueError):
        parse(bad)


def test_compare_core_and_prerelease_details():
    assert compare("1.0.0", "2.0.0") == -1
    assert compare("2.0.0", "1.0.0") == 1
    assert compare("2.1.0", "2.1.0") == 0
    assert compare("2.0.0", "2.1.0") == -1
    assert compare("2.1.0", "2.1.1") == -1
    assert compare("1.10.0", "1.9.0") == 1
    assert compare("1.0.0", "0.99.99") == 1


def test_compare_prerelease_chain():
    chain = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2",
             "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0"]
    for i, a in enumerate(chain):
        for j, b in enumerate(chain):
            assert compare(a, b) == (i > j) - (i < j), (a, b)
    assert compare("1.0.0-2", "1.0.0-10") == -1
    assert compare("1.0.0-9", "1.0.0-a") == -1
    assert compare("1.0.0-a", "1.0.0-B") == 1       # ASCII order: upper case before lower case
    assert compare("1.0.0-a.b", "1.0.0-a") == 1
    assert compare("1.0.0-1.2", "1.0.0-1.10") == -1
    assert compare("1.0.0-x-1", "1.0.0-x-2") == -1
    assert compare("1.0.1-alpha", "1.0.0") == 1


def test_compare_ignores_build_and_rejects_invalid():
    assert compare("1.0.0+a", "1.0.0+b") == 0
    assert compare("1.0.0+zzz", "1.0.0") == 0
    assert compare("1.0.0-rc.1+x", "1.0.0-rc.1+y") == 0
    assert compare("1.0.0-rc.1+x", "1.0.0+x") == -1
    with pytest.raises(ValueError):
        compare("1.0", "1.0.0")
    with pytest.raises(ValueError):
        compare("1.0.0", "x")


def test_satisfies_operators_and_sets():
    assert satisfies("1.2.3", "1.2.3")
    assert not satisfies("1.2.4", "1.2.3")
    assert satisfies("1.2.3", "=1.2.3")
    assert satisfies("1.2.3+build", "=1.2.3")
    assert satisfies("1.2.4", ">1.2.3")
    assert not satisfies("1.2.3", ">1.2.3")
    assert satisfies("1.2.3", ">=1.2.3")
    assert not satisfies("1.2.2", ">=1.2.3")
    assert satisfies("1.2.2", "<1.2.3")
    assert not satisfies("1.2.3", "<1.2.3")
    assert satisfies("1.2.3", "<=1.2.3")
    assert not satisfies("1.2.4", "<=1.2.3")
    assert satisfies("1.5.0", ">=1.2.0 <2.0.0")
    assert not satisfies("2.0.0", ">=1.2.0 <2.0.0")
    assert not satisfies("1.1.9", ">=1.2.0 <2.0.0")
    assert satisfies("1.5.0", ">=1.2.0\t<2.0.0")
    assert satisfies("3.1.0", "<1.0.0 || >=3.0.0")
    assert satisfies("0.5.0", "<1.0.0||>=3.0.0")
    assert not satisfies("2.0.0", "<1.0.0 || >=3.0.0")
    assert satisfies("1.0.0", "  1.0.0  ||  2.0.0  ")
    assert satisfies("2.0.0", "1.0.0 || 2.0.0 || 3.0.0")
    assert not satisfies("2.5.0", ">=2.0.0 <2.5.0 || >2.5.0 <3.0.0")


def test_satisfies_tilde_and_caret():
    assert satisfies("1.2.3", "~1.2.3")
    assert satisfies("1.2.99", "~1.2.3")
    assert not satisfies("1.3.0", "~1.2.3")
    assert not satisfies("1.2.2", "~1.2.3")
    assert satisfies("0.2.9", "~0.2.0")
    assert not satisfies("0.3.0", "~0.2.0")
    assert satisfies("1.2.3", "^1.2.3")
    assert satisfies("1.9.9", "^1.2.3")
    assert not satisfies("2.0.0", "^1.2.3")
    assert not satisfies("1.2.2", "^1.2.3")
    assert satisfies("0.2.9", "^0.2.3")
    assert not satisfies("0.3.0", "^0.2.3")
    assert not satisfies("0.2.2", "^0.2.3")
    assert satisfies("0.0.3", "^0.0.3")
    assert not satisfies("0.0.4", "^0.0.3")
    assert satisfies("0.0.3+b", "^0.0.3")
    assert satisfies("1.5.0", "^1.0.0 || ^3.0.0")
    assert satisfies("3.5.0", "^1.0.0 || ^3.0.0")
    assert not satisfies("2.5.0", "^1.0.0 || ^3.0.0")


def test_satisfies_plain_precedence_for_prereleases():
    assert satisfies("1.2.3-beta", "<1.2.3")
    assert not satisfies("1.2.3-beta", ">=1.2.3")
    assert satisfies("1.2.3-beta.2", ">1.2.3-beta.1")
    assert satisfies("2.0.0-alpha", "^1.2.3")
    assert satisfies("1.3.0-rc.1", "^1.2.3-beta.1")
    assert not satisfies("1.2.3-alpha", "^1.2.3-beta.1")


@pytest.mark.parametrize("rng", [
    "", "   ", "||", "1.0.0 ||", "|| 1.0.0", ">= 1.0.0", ">=", "==1.0.0", "!=1.0.0", "=>1.0.0",
    "1.0", ">1.x", "~1.2", "^", "latest", "1.0.0 || ", "1.0.0 | 2.0.0",
])
def test_satisfies_rejects_bad_range(rng):
    with pytest.raises(ValueError):
        satisfies("1.0.0", rng)


@pytest.mark.parametrize("v", ["1.0", "", "v1.0.0", "1.0.0.0"])
def test_satisfies_rejects_bad_version(v):
    with pytest.raises(ValueError):
        satisfies(v, ">=1.0.0")
