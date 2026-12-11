#!/usr/bin/env python3
"""Exercise the debug CLI as a subprocess without touching real Wi-Fi or preferences."""

import json
import os
import subprocess
import sys

binary = sys.argv[1]


def run(args, mode="offline"):
    env = os.environ.copy()
    env["HOTSPOTGUARD_CLI_TEST_MODE"] = mode
    return subprocess.run([binary, *args], env=env, text=True, capture_output=True, check=False)


def expect_json(args, code, expected, mode="offline"):
    result = run(args, mode)
    assert result.returncode == code, (args, result)
    assert json.loads(result.stdout) == expected, (args, result.stdout)
    assert result.stderr == "", (args, result.stderr)


offline = {"state": "disconnected", "currentSSID": None, "lastLatency": None}
online = {"state": "connected", "currentSSID": None, "lastLatency": 5}
portal = {"state": "captivePortal", "currentSSID": None, "lastLatency": 5}
expect_json(["status", "--json"], 0, online, "online")
expect_json(["status", "--json"], 1, offline)
expect_json(["status", "--json"], 1, portal, "portal")
expect_json(["networks", "list", "--json"], 0, [])
expect_json(["check", "--json"], 0, online, "online")
expect_json(["check", "--json"], 1, offline)
expect_json(["reconnect", "--json"], 1, offline)
for args in (["bad"], ["networks", "invalid"], ["check", "--json", "--json"], ["help", "--json"]):
    result = run(args)
    assert result.returncode == 2 and not result.stdout and result.stderr, (args, result)
assert run(["help"]).returncode == 0
print("CLI integration tests passed")
