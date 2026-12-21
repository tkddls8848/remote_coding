"""Compare frozen source data with a staged destination without copying payloads."""
import argparse
import json
import subprocess

REMOTE = r'''
import hashlib,json,os
from pathlib import Path
root=Path(ROOT_PATH)
paths=[root/'.env', root/'requirements.lock.txt', *(root/'storage').rglob('*')]
result={}
for p in paths:
    if p.is_symlink():
        result[str(p.relative_to(root))]=['symlink',os.readlink(p)]
    elif p.is_file():
        h=hashlib.sha256()
        with p.open('rb') as f:
            while b:=f.read(1024*1024): h.update(b)
        result[str(p.relative_to(root))]=[p.stat().st_size,h.hexdigest()]
print(json.dumps(result))
'''


def manifest(host, root):
    result = subprocess.run(["ssh", "-o", "BatchMode=yes", host, "python3", "-"],
                            input="ROOT_PATH=" + repr(root) + "\n" + REMOTE,
                            capture_output=True, text=True, encoding="utf-8", check=True)
    return json.loads(result.stdout)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True)
    parser.add_argument("--destination", required=True)
    args = parser.parse_args()
    source = manifest(args.source, "/srv/stock-chatbot")
    destination = manifest(args.destination, "/srv/stock-chatbot/.migration-final")
    if source != destination:
        missing = len(source.keys() - destination.keys())
        extra = len(destination.keys() - source.keys())
        changed = sum(source[k] != destination[k] for k in source.keys() & destination.keys())
        raise SystemExit(f"Mismatch: missing={missing}, extra={extra}, changed={changed}")
    print(f"Verified identical: {len(source)} files, including app env and dependency lock")


if __name__ == "__main__":
    main()
