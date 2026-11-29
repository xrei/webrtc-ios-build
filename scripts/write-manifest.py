#!/usr/bin/env python3
"""Print the manifest.json of one package from M_* variables set by build.sh."""

import datetime
import json
import os


def env(name):
    return os.environ.get(name, "")


def lines(path):
    if not path or not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as f:
        return [l.strip() for l in f if l.strip() and not l.startswith("#")]


def patches(path):
    out = []
    for row in lines(path):
        name, sha, mode = row.split("\t")
        out.append({"file": "patches/" + name, "sha256": sha, "applied": mode})
    return out


manifest = {
    "name": env("M_NAME"),
    "release": env("M_RELEASE") or None,
    "upstream": {
        "repository": env("M_REPO"),
        "branch": env("M_BRANCH"),
        "commit": env("M_COMMIT"),
        "milestone": int(env("M_MILESTONE")),
    },
    "patches": patches(env("M_PATCHES")),
    "target": {
        "os": "ios",
        "environment": env("M_ENV"),
        "cpu": env("M_CPU"),
        "deploymentTarget": env("M_DEPLOYMENT"),
    },
    "gnArgs": lines(env("M_ARGS")),
    "consumer": {
        "cxxStandard": env("M_CXX_STD") or None,
        "defines": lines(env("M_DEFINES")),
        "frameworks": lines(env("M_FRAMEWORKS")),
    },
    "library": {
        "path": "lib/libwebrtc.a",
        "sha256": env("M_LIB_SHA"),
        "bytes": int(env("M_LIB_BYTES")),
    },
    "toolchain": {
        "xcode": env("M_XCODE"),
        "sdk": env("M_SDK"),
        "macos": env("M_MACOS"),
        "clang": env("M_CLANG"),
        "buildTool": env("M_BUILD_TOOL"),
        "depotTools": env("M_DEPOT_TOOLS"),
    },
    "builder": env("M_BUILDER"),
    "builtAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}

print(json.dumps(manifest, indent=2))
