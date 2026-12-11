"""Self-checks for add_app_keys.py: it must refuse what the catalog guards would refuse later."""
import json
import os
import subprocess
import sys

import pytest

import add_app_keys as tool

TOOLS = os.path.dirname(os.path.abspath(__file__))


def sample():
    return {"sourceLanguage": "en", "version": "1.0",
            "strings": {"Apple": {"comment": "a"}, "Cherry": {"comment": "c"}}}


def entry(key="Banana", **over):
    base = {"key": key, "comment": "A fruit.", "de": "Banane", "es": "Plátano",
            "fr": "Banane", "it": "Banana", "nl": "Banaan"}
    base.update(over)
    return base


def test_inserts_an_english_as_key_entry_in_catalog_order():
    catalog = tool.add(sample(), [entry()])
    assert list(catalog["strings"]) == ["Apple", "Banana", "Cherry"]
    assert catalog["strings"]["Banana"] == {
        "comment": "A fruit.",
        "localizations": {
            "de": {"stringUnit": {"state": "translated", "value": "Banane"}},
            "es": {"stringUnit": {"state": "translated", "value": "Plátano"}},
            "fr": {"stringUnit": {"state": "translated", "value": "Banane"}},
            "it": {"stringUnit": {"state": "translated", "value": "Banana"}},
            "nl": {"stringUnit": {"state": "translated", "value": "Banaan"}},
        },
    }


def test_a_stable_id_entry_gets_the_english_unit_and_extraction_state():
    catalog = tool.add(sample(), [entry("a11y.fruit", en="Fruit")])
    assert "a11y.fruit" in catalog["strings"]
    built = catalog["strings"]["a11y.fruit"]
    assert list(built) == ["comment", "extractionState", "localizations"]
    assert built["extractionState"] == "extracted_with_value"
    assert list(built["localizations"]) == ["en", "de", "es", "fr", "it", "nl"]
    assert built["localizations"]["en"] == {"stringUnit": {"state": "new", "value": "Fruit"}}


@pytest.mark.parametrize("bad, fragment", [
    ({"key": "Apple"}, "already in the catalog"),
    ({"comment": " "}, "empty translator comment"),
    ({"nl": ""}, "no nl translation"),
    ({"de": "Banane %@"}, "specifiers"),
])
def test_refuses_an_entry_that_would_break_the_catalog(bad, fragment):
    with pytest.raises(ValueError, match=fragment):
        tool.add(sample(), [entry(**bad)])


def test_two_entries_with_one_key_are_refused():
    with pytest.raises(ValueError, match="listed twice"):
        tool.add(sample(), [entry(), entry()])


def test_positional_specifiers_count_the_same_as_plain_ones():
    catalog = tool.add(sample(), [entry(
        "%lld episodes", comment="A count.", de="%1$lld Folgen", es="%1$lld episodios",
        fr="%1$lld épisodes", it="%1$lld episodi", nl="%1$lld afleveringen")])
    assert "%lld episodes" in catalog["strings"]


def test_a_dropped_specifier_is_refused():
    with pytest.raises(ValueError, match="specifiers"):
        tool.add(sample(), [entry("%lld episodes", comment="A count.", de="Folgen", es="%lld episodios",
                                  fr="%lld épisodes", it="%lld episodi", nl="%lld afleveringen")])


def test_unsigned_and_width_precision_specifiers_are_parsed():
    assert tool.specifiers("%u / %08u / %.2f / %1$08u / %2$.2f") == ["%f", "%f", "%u", "%u", "%u"]


@pytest.mark.parametrize("key, translation", [
    ("%s files", "Dateien"),
    ("Files", "Dateien %s"),
    ("%1$q token", "Token"),
    ("%*d files", "Dateien"),
    ("%+q files", "Dateien"),
])
def test_unknown_conversion_syntax_fails_closed(key, translation):
    with pytest.raises(ValueError, match="unsupported conversion"):
        tool.add(sample(), [entry(key, de=translation, es=translation, fr=translation,
                                  it=translation, nl=translation)])


def test_escaped_and_prose_percent_signs_are_not_specifiers():
    assert tool.specifiers("100%% of files; 100% done; Battery at 100%") == []
    catalog = tool.add(sample(), [entry("100% complete", de="100% fertig", es="100% listo",
                                        fr="100% terminé", it="100% completato", nl="100% klaar")])
    assert "100% complete" in catalog["strings"]


def test_positional_width_and_precision_specifiers_match_by_conversion():
    catalog = tool.add(sample(), [entry(
        "%u episodes at %f", comment="A count and value.", de="%1$08u Folgen bei %2$.2f",
        es="%1$08u episodios a %2$.2f", fr="%1$08u épisodes à %2$.2f",
        it="%1$08u episodi a %2$.2f", nl="%1$08u afleveringen bij %2$.2f")])
    assert "%u episodes at %f" in catalog["strings"]


@pytest.mark.parametrize(("key", "translation"), [
    ("%u files", "%d Dateien"),
    ("%lld files", "%ld Dateien"),
])
def test_conversion_and_integer_length_mismatches_are_refused(key, translation):
    with pytest.raises(ValueError, match="specifiers"):
        tool.add(sample(), [entry(key, de=translation, es=translation, fr=translation,
                                  it=translation, nl=translation)])


def test_the_repo_catalog_round_trips_byte_for_byte():
    path = os.path.join(tool.ROOT, "YourPods", "YourPods", "Localizable.xcstrings")
    raw = open(path, encoding="utf-8").read()
    assert tool.dump(tool.add(json.loads(raw), [])) == raw


def test_the_command_line_inserts_and_reports(tmp_path):
    path = tmp_path / "Localizable.xcstrings"
    path.write_text(tool.dump(sample()), encoding="utf-8")
    result = subprocess.run([sys.executable, os.path.join(TOOLS, "add_app_keys.py"), str(path)],
                            input=json.dumps([entry()]), capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert "added 1 keys" in result.stdout
    assert "Banana" in json.loads(path.read_text(encoding="utf-8"))["strings"]
