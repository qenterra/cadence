import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


class HostedSwiftFormatTests(unittest.TestCase):
    def test_bad_release_archive_never_enters_hosted_path(self):
        with tempfile.TemporaryDirectory() as directory:
            temporary = Path(directory)
            curl = temporary / "curl"
            curl.write_text(
                '#!/bin/sh\n'
                'while [ "$#" -gt 0 ]; do\n'
                '  if [ "$1" = --output ]; then\n'
                '    printf "incorrect test archive bytes" > "$2"\n'
                '    exit\n'
                '  fi\n'
                '  shift\n'
                'done\n'
                'exit 64\n',
                encoding="utf-8",
            )
            curl.chmod(0o700)
            github_path = temporary / "github-path"
            github_path.write_text("existing-entry\n", encoding="utf-8")
            result = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-ci-swiftformat.sh")],
                cwd=ROOT,
                env={
                    **os.environ,
                    "RUNNER_TEMP": directory,
                    "GITHUB_PATH": str(github_path),
                    "PATH": f"{directory}:/usr/bin:/bin",
                },
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("archive checksum mismatch", result.stderr)
            self.assertEqual(github_path.read_text(encoding="utf-8"), "existing-entry\n")
            self.assertEqual({p.name for p in temporary.iterdir()}, {"curl", "github-path"})


if __name__ == "__main__":
    unittest.main()
