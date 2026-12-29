#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Test how scripts/packalerts.py reads a limit query in an alert annotation (render_annotation).

A synthetic alert is rendered, then changed in each way the generator must refuse.
No docker, no network, no files.
"""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from packalerts import render_annotation, render_annotations  # noqa: E402

SERIES = "obenhub.postgresql.connection_saturation.limit"
EXPR = f'x > on() group_left() ({SERIES}{{severity="warning"}} or on() vector(0.85))'
AGE = "obenhub.backup_age.limit"
AGE_EXPR = f"x > on() group_left() ({AGE} or on() vector(93600))"
GOOD = (
    f'Above {{{{ with query `{SERIES}{{severity=\\"warning\\"}}` }}}}'
    "{{ . | first | value | humanizePercentage }}{{ else }}85%{{ end }} of the limit."
)
GOOD_AGE = (
    f'Older than {{{{ with query \\"{AGE}\\" }}}}'
    "{{ . | first | value | humanizeDuration }}{{ else }}1d 2h 0m 0s{{ end }}."
)


def render(text, expr=EXPR):
    tier = {"name": "A", "line": 1, "expr": expr, "annotations": {}}
    return render_annotation("rules.yml", [tier], "description", text)


class AnnotationLimits(unittest.TestCase):
    def refused(self, message, old, new, good=GOOD, expr=EXPR):
        self.assertIn(old, good)
        with self.assertRaises(SystemExit) as caught:
            render(good.replace(old, new), expr)
        self.assertIn(message, str(caught.exception))

    def test_rendered(self):
        self.assertEqual(render(GOOD), f"Above 85% (unless the lab sets {SERIES} with severity warning) of the limit.")
        self.assertEqual(render(GOOD_AGE, AGE_EXPR), f"Older than 1d 2h 0m 0s (unless the lab sets {AGE}).")

    def test_number_alone_in_parentheses(self):
        self.assertEqual(
            render(GOOD.replace("Above {{", "Above ({{").replace("{{ end }}", "{{ end }})")),
            f"Above (85% unless the lab sets {SERIES} with severity warning) of the limit.",
        )

    def test_wrong_series(self):
        self.refused("does not read", "connection_saturation", "wraparound_ratio")

    def test_wrong_selector(self):
        self.refused("does not read", "warning", "info")

    def test_wrong_default(self):
        self.refused("does not state", "85%", "80%")
        self.refused("does not state", "1d 2h", "1d 3h", GOOD_AGE, AGE_EXPR)

    def test_wrong_default_style(self):
        self.refused("does not state", "85%", "0.85")
        self.refused("does not state", "1d 2h 0m 0s", "26h 0m 0s", GOOD_AGE, AGE_EXPR)

    def test_every_tier_is_checked(self):
        both = f'{EXPR} or y > on() group_left() ({SERIES}{{severity="critical"}} or on() vector(0.95))'
        good = {"name": "A", "line": 1, "expr": both, "annotations": {"description": GOOD}}
        for key in ("description", "summary"):
            bad = good | {"annotations": {"description": GOOD, key: GOOD.replace("85%", "80%")}}
            render_annotations("rules.yml", [good, bad], good)
            with self.assertRaises(SystemExit):
                render_annotations("rules.yml", [good, bad], bad)

    def test_other_query_form(self):
        self.refused("outside the form", "humanizePercentage", "humanize")

    def test_lookup(self):
        value = (
            '{{ with query (printf `up{a=%q}` (index $labels "a")) }}{{ . | first | value | printf "%.10g" }} there'
            "{{ else }}unknown{{ end }}."
        )
        label = (
            '{{ with query (printf `topk(1, up{a=%q})` (index $labels \\"a.b\\")) }}In '
            '{{ . | first | label \\"c.d\\" }}.{{ else }}Unknown.{{ end }}'
        )
        self.assertEqual(
            render(value), "<the value, looked up when the alert is sent> there [or, when nothing is found: unknown]."
        )
        self.assertEqual(
            render(label), "In <c.d, looked up when the alert is sent>. [or, when nothing is found: Unknown.]"
        )
        self.assertEqual(
            render(label.replace("Unknown.", "")),
            "In <c.d, looked up when the alert is sent>. [or, when nothing is found: no text]",
        )
        self.refused("outside the form", "%.10g", "%f", value)
        self.refused("outside the form", '(index $labels "a")', '"a"', value)
        self.refused("limit form", "up{a=%q}", SERIES + "{a=%q}", value)


if __name__ == "__main__":
    unittest.main()
