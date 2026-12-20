"""Snapshot current sources including new files, without staging or altering Git."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
os.chdir(root)
out = Path(sys.argv[1]).resolve()
if out == root or root in out.parents or out.exists():
    sys.exit("Choose an unused destination outside the repository")
names = subprocess.check_output(["git", "ls-files", "-z", "-co", "--exclude-standard"])
files = []
for name in sorted(set(names.split(b"\0")) - {b""}):
    p = Path(os.fsdecode(name))
    if p.is_symlink() or not p.resolve().is_relative_to(root):
        sys.exit(f"Review symbolic link: {p}")
    if not p.exists():
        continue
    if (not p.is_file() or set(p.parts) & {"build", ".build", "xcuserdata", "DerivedData"}
            or p.name.startswith(".env") or ".sqlite" in p.name.lower()
            or p.suffix.lower() in {".p8", ".p12", ".pem", ".key", ".dmg", ".mobileprovision", ".log"}
            or (p.suffix.lower() in {".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus", ".aiff"}
                and not (p.is_relative_to("Packages/FmusicKit/Tests") and "Fixtures" in p.parts))):
        sys.exit(f"Review private or generated file: {p}")
    files.append(p)
for required in ["Packages/FmusicKit/Package.resolved", "Vendor/AudioStreaming/Package.swift",
                 "fmusic.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
                 "BuildTools/test-playback.py", "LICENSE", "THIRD_PARTY_NOTICES.txt"]:
    if Path(required) not in files:
        sys.exit(f"Missing {required}")
out.mkdir(parents=True)
with (out / "SOURCE.sha256").open("w") as manifest:
    for p in files:
        target = out / p
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(p, target)
        print(hashlib.sha256(target.read_bytes()).hexdigest(), " " + str(p), file=manifest)
print(f"Copied {len(files)} files to {out}. Review before external distribution.")
