"""Check a manifest produced by checkDebugEmieManifest with a synthetic origin.

Run with EMIE_TEST_MANIFEST, EMIE_TEST_HOST and (optionally) EMIE_TEST_PORT.
For a build without a recovery origin set EMIE_TEST_EXPECT_NO_ORIGIN=1 instead.
No device, public domain, credentials or signing key are needed.
"""

import os
import unittest
import xml.etree.ElementTree as ET


ANDROID = "{http://schemas.android.com/apk/res/android}"


@unittest.skipUnless(os.environ.get("EMIE_TEST_MANIFEST") and os.environ.get("EMIE_TEST_HOST"),
                     "No generated manifest and origin supplied")
class AndroidRecoveryManifestTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = ET.parse(os.environ["EMIE_TEST_MANIFEST"]).getroot()
        activity = next(
            item for item in root.iter("activity")
            if item.get(ANDROID + "name") == "ai.emie.app.MainActivity"
        )
        cls.filters = [item for item in activity.findall("intent-filter")
                       if item.get(ANDROID + "autoVerify") == "true"]

    def test_exactly_one_verified_browser_filter(self):
        self.assertEqual(len(self.filters), 1)
        intent = self.filters[0]
        self.assertEqual(
            {element.get(ANDROID + "name") for element in intent.findall("action")},
            {"android.intent.action.VIEW"},
        )
        self.assertEqual(
            {element.get(ANDROID + "name") for element in intent.findall("category")},
            {"android.intent.category.DEFAULT", "android.intent.category.BROWSABLE"},
        )

    def test_both_paths_are_bound_to_the_same_exact_origin(self):
        self.assertEqual(len(self.filters), 1)
        data = self.filters[0].findall("data")
        expected = {
            ANDROID + "scheme": "https",
            ANDROID + "host": os.environ["EMIE_TEST_HOST"],
        }
        if os.environ.get("EMIE_TEST_PORT"):
            expected[ANDROID + "port"] = os.environ["EMIE_TEST_PORT"]
        self.assertEqual(len(data), 2)
        self.assertEqual({element.get(ANDROID + "path") for element in data},
                         {"/reset-password", "/v1/auth/verify"})
        for element in data:
            attributes = dict(element.attrib)
            attributes.pop(ANDROID + "path")
            self.assertEqual(attributes, expected)


@unittest.skipUnless(os.environ.get("EMIE_TEST_MANIFEST") and
                     os.environ.get("EMIE_TEST_EXPECT_NO_ORIGIN") == "1",
                     "No unconfigured manifest supplied")
class AndroidNoRecoveryOriginTests(unittest.TestCase):
    def test_no_verified_filter_without_a_recovery_origin(self):
        root = ET.parse(os.environ["EMIE_TEST_MANIFEST"]).getroot()
        activity = next(
            item for item in root.iter("activity")
            if item.get(ANDROID + "name") == "ai.emie.app.MainActivity"
        )
        self.assertFalse(any(item.get(ANDROID + "autoVerify") == "true"
                             for item in activity.findall("intent-filter")))


if __name__ == "__main__":
    unittest.main()
