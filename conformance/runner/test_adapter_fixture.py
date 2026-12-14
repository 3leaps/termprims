#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Minimal protocol fixture used by the runner's own tests."""

import json
import os
import sys


request = json.loads(sys.stdin.readline())
assert "TEST_PARENT_ONLY" not in os.environ
assert set(request) == {"run_id", "request"}
assert request["request"]["ops"] == [{"op": "finish"}]
offset = request["request"]["initial_offset"]
print(json.dumps({"run_id": request["run_id"], "observations": [{"events": [], "offset": offset, "finished": True}]}))
