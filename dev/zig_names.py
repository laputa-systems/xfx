"""Expose the pinned FX shard inventory without reimplementing its parser."""

import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path.cwd()))
from scripts.unit_test_shards import test_names

print(json.dumps(test_names(), sort_keys=True))
