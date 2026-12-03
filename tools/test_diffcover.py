"""Integration check for the GDB-backed differential line collector."""

from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest


class DifferentialCoverageTests(unittest.TestCase):
    def test_branch_locations_and_expected_process_status(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "program.c"
            program = source.with_suffix("")
            source.write_text("int main(int argc, char **argv) {\n"
                              "  if (argc == 2)\n"
                              "    return 1;\n"
                              "  return 0;\n"
                              "}\n")
            subprocess.run(["cc", "-g", "-O0", source, "-o", program], check=True)
            command = [sys.executable, Path(__file__).with_name("diffcover.py"), source,
                       "--passing", shlex.join([str(program)]),
                       "--failing", shlex.join([str(program), "fail"])]
            output = subprocess.check_output(command, text=True, stderr=subprocess.STDOUT)
            failing, passing = output.split("failing only (", 1)[1].split("passing only (", 1)
            self.assertIn(f"{source}:3\n", failing)
            self.assertNotIn(f"{source}:4\n", failing)
            self.assertIn(f"{source}:4\n", passing)
            self.assertNotIn(f"{source}:3\n", passing)
            wrong = subprocess.run(command + ["--failure-status", "2"],
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertNotEqual(wrong.returncode, 0)
            self.assertIn("unexpected exit status 1", wrong.stdout)


if __name__ == "__main__":
    unittest.main()
