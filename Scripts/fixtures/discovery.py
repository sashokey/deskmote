import sys
import unittest
import warnings


class DiscoveryTests(unittest.TestCase):
    def test_strict_interpreter_settings(self) -> None:
        self.assertTrue(sys.dont_write_bytecode)
        with self.assertRaises(DeprecationWarning):
            warnings.warn("Interpreter warning check", DeprecationWarning)
