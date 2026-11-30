"""Print the release tag, asset and package fields for an Echoes release channel. Publishes nothing.

Main is built from mirthwood-echoes and published as a full release tagged vX.Y.Z.
Beta is built from dev and published as a prerelease tagged vX.Y.Z-beta.N.
unstable is the development branch and has no release channel.
"""
import argparse
import json
from pathlib import Path
import re
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
CHANNELS = {"main": "mirthwood-echoes", "beta": "dev"}


def release_plan(branch, version, beta=None):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version or "", re.ASCII):
        raise ValueError(f"Directory.Build.props needs a numeric major.minor.patch version, not {version!r}.")
    channel = next((name for name, source in CHANNELS.items() if source == branch), None)
    if channel is None:
        raise ValueError(f"{branch} has no release channel. Release Main from mirthwood-echoes or Beta from dev.")
    if (channel == "beta") != (beta is not None):
        raise ValueError("A Beta release from dev needs --beta N; a Main release takes none.")
    if beta is not None and beta < 1:
        raise ValueError("Beta numbers start at 1.")
    release = version if beta is None else f"{version}-beta.{beta}"
    return {
        "channel": channel,
        "branch": branch,
        "tag": "v" + release,
        "prerelease": channel == "beta",
        "asset": f"Mirthwood-Echoes-Server-{release}.zip",
        "manifest": {"version": version, "channel": channel, "release": release},
        "build": ["scripts/Build-Server.ps1"] + ([] if beta is None else ["-Channel", "beta", "-Beta", str(beta)]),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("branch", help="mirthwood-echoes for Main or dev for Beta")
    parser.add_argument("--beta", type=int, metavar="N", help="Beta number for a release from dev")
    args = parser.parse_args()
    version = ET.parse(ROOT / "Directory.Build.props").findtext("PropertyGroup/Version")
    try:
        print(json.dumps(release_plan(args.branch, version, args.beta), indent=2))
    except ValueError as error:
        raise SystemExit(str(error))


if __name__ == "__main__":
    main()
